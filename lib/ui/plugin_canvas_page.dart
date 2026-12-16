import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../audio/audio_engine.dart';
import '../l10n/app_localizations.dart';
import '../widgets/window_chrome.dart';
import 'plugin_canvas_fonts.dart';
import 'plugin_canvas_pixels.dart';
import 'plugin_canvas_refresh.dart';
import 'plugin_canvas_scene.dart';
import 'plugin_canvas_sprites.dart';
import 'plugin_canvas_ticker.dart';
import '../plugins/plugin_extensions.dart';
import '../plugins/plugin_manager.dart';
import '../plugins/plugin_page_navigation.dart';
import '../plugins/plugin_runtime.dart';
import '../state/app_state.dart';
import 'plugin_canvas_worker.dart'
    if (dart.library.js_interop) 'plugin_canvas_worker_web.dart';

@visibleForTesting
class PluginCanvasEventCancelled implements Exception {
  const PluginCanvasEventCancelled();

  @override
  String toString() => 'Plugin canvas event cancelled';
}

@visibleForTesting
class PluginCanvasEventEpoch {
  int _value = 0;
  Completer<void>? _invalidation = Completer<void>();
  bool _closed = false;

  int get value => _value;
  Future<void> get invalidation =>
      _invalidation?.future ?? Future<void>.value();

  bool isCurrent(int epoch) => !_closed && epoch == _value;

  void invalidate() {
    if (_closed) return;
    _value++;
    final previous = _invalidation;
    _invalidation = Completer<void>();
    if (previous != null && !previous.isCompleted) previous.complete();
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _value++;
    final previous = _invalidation;
    _invalidation = null;
    if (previous != null && !previous.isCompleted) previous.complete();
  }

  Future<T> wait<T>(int epoch, Future<T> operation) {
    if (!isCurrent(epoch)) {
      return Future<T>.error(const PluginCanvasEventCancelled());
    }
    final cancelled = _invalidation!.future.then<T>(
      (_) => throw const PluginCanvasEventCancelled(),
    );
    return Future.any<T>([operation, cancelled]);
  }
}

@visibleForTesting
class PluginCanvasActionQueue {
  final Queue<String> _actions = Queue<String>();

  int get length => _actions.length;
  bool get isEmpty => _actions.isEmpty;

  void add(String action) => _actions.addLast(action);

  String? take() => _actions.isEmpty ? null : _actions.removeFirst();

  void clear() => _actions.clear();
}

@visibleForTesting
class PluginCanvasWasmCallQueue {
  final Queue<_PluginCanvasQueuedCall> _pending =
      Queue<_PluginCanvasQueuedCall>();
  _PluginCanvasQueuedCall? _active;
  bool _busy = false;
  bool _closed = false;

  Future<T> run<T>(Future<T> Function() operation) {
    if (_closed) {
      return Future<T>.error(StateError('Plugin canvas calls are closed'));
    }
    final completer = Completer<T>();
    _pending.add(_PluginCanvasWasmCall<T>(operation, completer, _finish));
    _drain();
    return completer.future;
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _active?.cancel();
    _active = null;
    for (final call in _pending) {
      call.cancel();
    }
    _pending.clear();
    _busy = false;
  }

  void _drain() {
    if (_busy || _closed || _pending.isEmpty) return;
    _busy = true;
    final call = _pending.removeFirst();
    _active = call;
    call.start();
  }

  void _finish(_PluginCanvasQueuedCall call) {
    if (identical(_active, call)) _active = null;
    _busy = false;
    _drain();
  }
}

abstract interface class _PluginCanvasQueuedCall {
  void start();
  void cancel();
}

class _PluginCanvasWasmCall<T> implements _PluginCanvasQueuedCall {
  _PluginCanvasWasmCall(this.operation, this.completer, this.finished);

  final Future<T> Function() operation;
  final Completer<T> completer;
  final void Function(_PluginCanvasQueuedCall call) finished;
  bool _settled = false;

  @override
  void start() {
    Future<T>.sync(operation).then(
      (value) {
        if (!_settled) {
          _settled = true;
          completer.complete(value);
        }
        finished(this);
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!_settled) {
          _settled = true;
          completer.completeError(error, stackTrace);
        }
        finished(this);
      },
    );
  }

  @override
  void cancel() {
    if (_settled) return;
    _settled = true;
    completer.completeError(StateError('Plugin canvas calls are closed'));
  }
}

/// A foreground surface for a plugin-owned view. Only bounded data crosses the
/// worker boundary. The plugin defines its controls, coordinates and behavior.
class PluginCanvasPage extends StatefulWidget {
  const PluginCanvasPage({
    super.key,
    required this.state,
    required this.plugin,
    required this.page,
  });
  final AppState state;
  final InstalledPlugin plugin;
  final LuaPluginPage page;
  @override
  State<PluginCanvasPage> createState() => _PluginCanvasState();
}

class _PluginCanvasState extends State<PluginCanvasPage>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final worker = PluginCanvasWorker(
    widget.state.pluginManager,
    widget.plugin,
  );
  late final PluginRuntime? runtime = widget.plugin.runtime;
  late final Widget workerView = worker.view;
  late final Ticker ticker;
  final frameScheduler = PluginCanvasFrameScheduler();
  final refresh = PluginCanvasRefresh();
  bool _visible = false;
  final clock = Stopwatch()..start();
  final input = <List<Object>>[];
  final focus = FocusNode();
  final eventEpoch = PluginCanvasEventEpoch();
  final wasmCalls = PluginCanvasWasmCallQueue();
  final actionQueue = PluginCanvasActionQueue();
  AppState get player => widget.state;
  Future<void> eventTail = Future<void>.value();
  int pendingEvents = 0;
  bool busy = false;
  bool _frameScheduled = false;
  Duration? _positionAnchor;
  Duration _positionAnchorClock = Duration.zero;
  Duration? _lastObservedPosition;
  Duration _lastObservationClock = Duration.zero;
  int renderedEpoch = -1;
  String? trackId, pickedText, error;
  Map view = const {};
  final images = <String, Uint8List>{};
  double? canvasRasterScale;
  PluginCanvasTextures? textures;
  Future<void>? loadingTextures;
  Map<String, String> fontFamilies = const {};
  int _requestGeneration = 0;
  bool get mobile =>
      defaultTargetPlatform == TargetPlatform.android ||
      defaultTargetPlatform == TargetPlatform.iOS;
  bool current(int epoch) =>
      mounted &&
      eventEpoch.isCurrent(epoch) &&
      widget.plugin.enabled &&
      runtime != null &&
      identical(widget.plugin.runtime, runtime) &&
      widget.state.pluginManager.plugins.contains(widget.plugin);
  @override
  void initState() {
    super.initState();
    ticker = createTicker((elapsed) {
      if (view['animate'] == true &&
          frameScheduler.shouldDispatch(elapsed, player.pluginCanvasFps)) {
        _queueFrame();
      }
    });
    WidgetsBinding.instance.addObserver(this);
    player.addListener(_trackChanged);
    if (mobile && !kIsWeb && widget.page.landscape) {
      unawaited(
        SystemChrome.setPreferredOrientations([
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ]),
      );
    }
    trackId = player.current?.id;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_event('open'));
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _visible =
        TickerMode.valuesOf(context).enabled &&
        ModalRoute.isCurrentOf(context) != false;
    _updateRefresh();
  }

  void _updateRefresh() {
    refresh.update(
      active: _visible && ticker.isActive,
      fps: player.pluginCanvasFps,
    );
  }

  void _trackChanged() {
    _updateRefresh();
    if (trackId == player.current?.id) return;
    trackId = player.current?.id;
    _resetPositionClock();
    pickedText = null;
    actionQueue.clear();
    frameScheduler.reset();
    eventEpoch.invalidate();
    input.clear();
    unawaited(_event('track'));
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused && !busy && view['animate'] == true) {
      unawaited(_event('background'));
    }
  }

  @override
  void dispose() {
    actionQueue.clear();
    eventEpoch.close();
    wasmCalls.close();
    refresh.dispose();
    ticker.dispose();
    focus.dispose();
    player.removeListener(_trackChanged);
    WidgetsBinding.instance.removeObserver(this);
    worker.close();
    textures?.dispose();
    if (mobile && !kIsWeb && widget.page.landscape) {
      unawaited(SystemChrome.setPreferredOrientations([]));
    }
    super.dispose();
  }

  Future<void> _loadTextures() async {
    final files = await player.pluginManager.readPageTextures(widget.plugin);
    if (!mounted) return;
    final loaded = PluginCanvasTextures();
    await loaded.load(files);
    if (mounted) {
      textures = loaded;
    } else {
      loaded.dispose();
    }
  }

  static const _maxPrediction = Duration(milliseconds: 300);

  void _resetPositionClock() {
    _positionAnchor = null;
    _lastObservedPosition = null;
  }

  Duration _framePosition() {
    final observed = player.precisePosition;
    if (!player.playing || !player.audioReady || player.seekInFlight) {
      _resetPositionClock();
      return observed;
    }
    final now = clock.elapsed;
    final previous = _lastObservedPosition;
    if (observed != previous) {
      _lastObservedPosition = observed;
      _lastObservationClock = now;
      final anchor = _positionAnchor;
      if (anchor == null ||
          previous == null ||
          observed < previous ||
          (observed - anchor - (now - _positionAnchorClock)).abs() >
              const Duration(milliseconds: 80)) {
        _positionAnchor = observed;
        _positionAnchorClock = now;
      }
    }
    // Hold the prediction when the decoder stalls. Reanchoring to the same
    // stale sample on every timeout would repeatedly rewind the chart.
    final limit = _lastObservationClock + _maxPrediction;
    final projected =
        _positionAnchor! + ((now > limit ? limit : now) - _positionAnchorClock);
    final duration = player.current?.duration;
    if (duration == null || duration <= Duration.zero) return projected;
    return Duration(
      microseconds: projected.inMicroseconds.clamp(0, duration.inMicroseconds),
    );
  }

  Future<void> _event(String event, {String? action}) {
    final epoch = eventEpoch.value;
    if (!current(epoch)) return Future<void>.value();
    if (event == 'frame') {
      _queueFrame();
      return Future<void>.value();
    }
    pendingEvents++;
    busy = true;
    final scheduled = eventTail.then(
      (_) => _runEvent(event, action: action, epoch: epoch),
    );
    eventTail = scheduled.then<void>((_) {}, onError: (_, _) {});
    return scheduled.whenComplete(() {
      pendingEvents--;
      if (pendingEvents == 0) busy = false;
    });
  }

  void _queueFrame() {
    final epoch = eventEpoch.value;
    if (_frameScheduled || !current(epoch) || view['animate'] != true) return;
    // One pending tick is enough. Read audio and input when the worker is
    // ready, so a slow frame cannot build up a backlog of stale positions.
    _frameScheduled = true;
    final scheduled = eventTail.then<void>((_) async {
      _frameScheduled = false;
      if (current(epoch) &&
          error == null &&
          view['animate'] == true &&
          pendingEvents == 0) {
        await _runEvent('frame', epoch: epoch);
      }
    });
    eventTail = scheduled.then<void>((_) {}, onError: (_, _) {});
  }

  Future<void> _runEvent(
    String event, {
    String? action,
    required int epoch,
  }) async {
    if (!current(epoch)) return;
    final track = player.current;
    final inputs = List.of(input);
    input.clear();
    Map<String, dynamic> data = {
      'event': event,
      'action': ?action,
      'inputs': inputs,
      if (event == 'open' || event == 'track')
        'track': track == null
            ? null
            : {
                'title': track.title,
                'artist': track.artist,
                'hasArtwork': track.coverUrl?.isNotEmpty == true,
                'duration': track.duration.inMilliseconds,
                'seed': track.coverSeed,
              },
    };
    try {
      if (event == 'open' || event == 'track') {
        fontFamilies = await eventEpoch.wait(
          epoch,
          PluginCanvasFonts.load(player.pluginManager, widget.plugin),
        );
        if (!current(epoch)) return;
        if (widget.plugin.manifest.textures.isNotEmpty) {
          await eventEpoch.wait(
            epoch,
            loadingTextures ??= _loadTextures().catchError((Object error) {
              loadingTextures = null;
              throw error;
            }),
          );
        }
        if (!current(epoch)) return;
      }
      for (int step = 0; step < 24; step++) {
        final position = _framePosition();
        final elapsed = clock.elapsed;
        final result = await _invoke('page_event', {
          ...data,
          'page': widget.page.id,
          'gpuBatchVersion': 1,
          if (PluginCanvasPixels.useGpuFastPath) 'packedSpriteVersion': 1,
          'position': position.inMilliseconds,
          'positionUs': position.inMicroseconds,
          'time': elapsed.inMilliseconds,
          'timeUs': elapsed.inMicroseconds,
          'rasterScale': ?canvasRasterScale,
          if (images.isEmpty) 'includeAssets': true,
          if (event == 'action' && player.audioEngine is AnalysisSampleSource)
            'canSampleAudio': true,
          'playing': player.playing,
          'buffering': player.buffering,
        }, epoch);
        if (!current(epoch)) return;
        if (result is! Map || result['error'] != null) {
          throw FormatException(
            result is Map ? result['error'].toString() : 'Invalid plugin view',
          );
        }
        if (result['view'] case final Map next) {
          await PluginCanvasPixels.prepare(next['layers']);
          if (!current(epoch)) return;
          await (textures ??= PluginCanvasTextures()).prepareGlyphs(
            next['layers'],
          );
          if (!current(epoch)) return;
          final supplied = next.remove('assets');
          if (supplied is Map && images.isEmpty) {
            final decoded = <String, Uint8List>{};
            for (final entry in supplied.entries.take(16)) {
              if (entry.key is String && entry.value is String) {
                decoded[entry.key as String] = base64Decode(
                  entry.value as String,
                );
              }
            }
            images.addAll(decoded);
          }
          setState(() {
            view = next;
            renderedEpoch = epoch;
            error = null;
          });
          if (next['animate'] == true && !ticker.isActive) {
            focus.requestFocus();
            frameScheduler.reset();
            ticker.start();
            _updateRefresh();
          } else if (next['animate'] != true && ticker.isActive) {
            ticker.stop();
            _updateRefresh();
          }
        } else if (renderedEpoch != epoch) {
          renderedEpoch = epoch;
        }
        final request = result['request'];
        if (request == null) return;
        if (request is! Map) {
          throw const FormatException('Invalid page request');
        }
        final requestGeneration = _requestGeneration;
        data = {'event': 'reply', 'tag': request['tag']};
        try {
          data['value'] = await _request(
            request,
            epoch,
            fromAction: action != null,
          );
        } catch (e) {
          data['error'] = e.toString();
        }
        if (requestGeneration != _requestGeneration || !current(epoch)) {
          return;
        }
      }
      throw const FormatException('Too many page requests');
    } on PluginCanvasEventCancelled {
      return;
    } catch (e) {
      if (current(epoch)) {
        ticker.stop();
        _updateRefresh();
        setState(() => error = e.toString());
      }
    } finally {
      if (event != 'frame' && current(epoch)) {
        _drainAction();
      }
    }
  }

  Future<Object?> _invoke(
    String operation,
    Map<String, dynamic> args,
    int epoch,
  ) {
    final call = wasmCalls.run(() {
      if (!current(epoch)) {
        throw const PluginCanvasEventCancelled();
      }
      return worker.invoke(operation, args);
    });
    // This path runs once per animation tick. Racing every short-lived call
    // against the epoch invalidation future retains a listener until the
    // track changes, which grows during a long stage. The serialized worker
    // call remains bounded by its own timeout and callers check [current]
    // immediately after it completes. Explicitly cancellable host waits keep
    // their cancellation race in [_request].
    return call;
  }

  Future<void> _chunk(String kind, Object data, int epoch) async {
    if (!current(epoch)) return;
    final reply = await _invoke('page_chunk', {
      'page': widget.page.id,
      'kind': kind,
      'data': data,
    }, epoch);
    if (reply is Map && reply['error'] != null) {
      throw FormatException(reply['error'].toString());
    }
  }

  Future<bool> _text(String? text, int epoch) async {
    if (text == null) return false;
    if (utf8.encode(text).length > 512 * 1024) {
      throw const FormatException('Text exceeds 512 KiB');
    }
    for (var i = 0; i < text.length && current(epoch);) {
      var end = math.min(i + 12000, text.length);
      if (end < text.length && (text.codeUnitAt(end - 1) & 0xfc00) == 0xd800) {
        end--;
      }
      await _chunk('text', text.substring(i, end), epoch);
      i = end;
    }
    return true;
  }

  Future<Object?> _request(Map r, int epoch, {required bool fromAction}) async {
    switch (r['op']) {
      case 'page_push':
      case 'page_pop':
        if (!current(epoch) || ModalRoute.isCurrentOf(context) != true) {
          return false;
        }
        return eventEpoch.wait(
          epoch,
          dispatchPluginPageNavigation(
            widget.state.pluginManager.pageNavigation,
            widget.plugin.manifest,
            r['op'] as String,
            id: r['id'],
          ),
        );
      case 'playback':
        if (r['playing'] == false) {
          player.pause();
          _resetPositionClock();
        }
        if (r['seek'] case final int pos) {
          _resetPositionClock();
          await eventEpoch.wait(
            epoch,
            player.seekTo(Duration(milliseconds: math.max(0, pos))),
          );
        }
        if (current(epoch) && r['playing'] == true) {
          player.play();
          _resetPositionClock();
        }
        return null;
      case 'lyrics':
        await eventEpoch.wait(epoch, player.ensureCurrentLyrics());
        if (!current(epoch)) return null;
        var batch = <Map<String, Object>>[], bytes = 0;
        for (final line in player.lyrics) {
          final row = {
            'text': line.text,
            'time': line.time.inMilliseconds,
            'words': [
              for (final w in line.words)
                [w.start.inMilliseconds, w.duration.inMilliseconds, w.text],
            ],
          };
          final n = utf8.encode(jsonEncode(row)).length;
          if (n > 190000) throw const FormatException('Lyric line too large');
          if (bytes + n > 24000 && batch.isNotEmpty) {
            await _chunk('lyrics', batch, epoch);
            if (!current(epoch)) return null;
            batch = [];
            bytes = 0;
          }
          batch.add(row);
          bytes += n;
        }
        if (batch.isNotEmpty) await _chunk('lyrics', batch, epoch);
        return null;
      case 'audioLevels':
        return _audioLevels(
          epoch,
          r['duration'],
          optional: r['optional'] == true,
        );
      case 'pickText':
        pickedText = null;
        final raw = r['extensions'] ?? [r['extension']];
        final validExtension = RegExp(r'^[a-z0-9]{1,10}$');
        if (!fromAction ||
            raw is! List ||
            raw.isEmpty ||
            !raw.every((v) => v is String && validExtension.hasMatch(v))) {
          throw const FormatException('Invalid file selection');
        }
        final extensions = raw.cast<String>().toSet().toList();
        final file = await eventEpoch.wait(
          epoch,
          openFile(
            acceptedTypeGroups: [
              XTypeGroup(
                label: extensions.join(', ').toUpperCase(),
                extensions: extensions,
                mimeTypes: [
                  'text/plain',
                  'application/octet-stream',
                  if (extensions.contains('json')) 'application/json',
                ],
                uniformTypeIdentifiers: ['public.data'],
              ),
            ],
          ),
        );
        if (file == null || !current(epoch)) return false;
        if (await eventEpoch.wait(epoch, file.length()) > 512 * 1024) {
          throw const FormatException('File exceeds 512 KiB');
        }
        final text = utf8.decode(
          await eventEpoch.wait(epoch, file.readAsBytes()),
        );
        if (!current(epoch)) return false;
        pickedText = text;
        return _text(text, epoch);
      case 'read':
      case 'write':
      case 'remove':
        if (!widget.plugin.manifest.storage) {
          throw const FormatException('Storage permission required');
        }
        final namespace = r['namespace'] ?? 'page';
        if (namespace is! String ||
            !RegExp(r'^[a-zA-Z0-9_-]{1,32}$').hasMatch(namespace)) {
          throw const FormatException('Invalid namespace');
        }
        final key = r['perTrack'] == true && trackId != null
            ? sha256.convert(utf8.encode(trackId!)).toString()
            : r['key'];
        if (key is! String || !RegExp(r'^[a-zA-Z0-9_-]{1,64}$').hasMatch(key)) {
          throw const FormatException('Invalid storage key');
        }
        final path = [namespace, widget.plugin.manifest.id, key].join('.');
        final prefs = await eventEpoch.wait(
          epoch,
          SharedPreferences.getInstance(),
        );
        if (!current(epoch)) return null;
        if (r['op'] == 'remove') {
          return eventEpoch.wait(epoch, prefs.remove(path));
        }
        if (r['op'] == 'read') {
          final value = prefs.get(path);
          if (r['streamText'] == true) return _text(value as String?, epoch);
          if (value != null && jsonEncode(value).length > 8192) {
            throw const FormatException('Value too large');
          }
          return value;
        }
        if (r['pickedText'] == true && pickedText != null) {
          return eventEpoch.wait(epoch, prefs.setString(path, pickedText!));
        }
        final value = r['value'];
        if (value is List &&
            value.length <= 32 &&
            value.every((v) => v is String && v.length <= 256)) {
          return eventEpoch.wait(
            epoch,
            prefs.setStringList(path, value.cast<String>()),
          );
        }
        if (value is String && value.length <= 8192) {
          return eventEpoch.wait(epoch, prefs.setString(path, value));
        }
        throw const FormatException('Invalid storage value');
      default:
        throw const FormatException('Unknown page request');
    }
  }

  /// Windowed levels from the current output. Raw audio stays in the player.
  Future<List<List<num>>> _audioLevels(
    int epoch,
    Object? duration, {
    required bool optional,
  }) async {
    final engine = player.audioEngine;
    if (engine is! AnalysisSampleSource) {
      throw const FormatException('Audio analysis unavailable');
    }
    final tap = engine as AnalysisSampleSource;
    final target = duration is int ? duration.clamp(100, 10000) : 1000;
    final buffer = Float32List(2048);
    final samples = <List<num>>[];
    final start = clock.elapsedMilliseconds;
    final end = player.current?.duration.inMilliseconds ?? 0;
    var lastSample = start;
    int last = -1;
    while (current(epoch) &&
        clock.elapsedMilliseconds - start < target + 5500) {
      final ms = player.precisePosition.inMilliseconds;
      // Optional beat analysis can fall back to the loaded lyrics. Stop if
      // the output stalls, playback pauses or this track is about to end.
      if (optional &&
          (!player.playing ||
              clock.elapsedMilliseconds - lastSample >= 1500 ||
              (end > 0 && ms >= end - 250))) {
        break;
      }
      if (player.playing && ms != last) {
        final n = tap.readAnalysisSamples(buffer),
            rate = tap.analysisSampleRate;
        if (n > 0 && rate > 0) {
          final alpha = 1 - math.exp(-2 * math.pi * 190 / rate);
          double bass = 0, energy = 0, flux = 0, prev = 0;
          for (int i = 0; i < n; i++) {
            final x = buffer[i];
            bass += alpha * (x - bass);
            energy += bass * bass;
            flux += (x - prev).abs();
            prev = x;
          }
          final stamp = (ms - 500 * n / rate).round().clamp(0, 86400000);
          if (samples.isNotEmpty &&
              (stamp < samples.last.first ||
                  stamp - samples.last.first > 900)) {
            samples.clear();
          }
          samples.add([stamp, math.sqrt(energy / n), flux / n]);
          lastSample = clock.elapsedMilliseconds;
          last = ms;
          if (stamp - samples.first.first >= target) break;
        }
      }
      await eventEpoch.wait(
        epoch,
        Future<void>.delayed(const Duration(milliseconds: 20)),
      );
    }
    if (!current(epoch)) {
      throw const PluginCanvasEventCancelled();
    }
    return samples;
  }

  void _input(List<Object> event) {
    if (view['animate'] != true) return;
    if (input.length >= 192) {
      if (event.first == 'move') return;
      input.removeAt(0);
    }
    input.add([...event, _framePosition().inMilliseconds]);
  }

  void _action(String id) {
    final epoch = eventEpoch.value;
    if (!current(epoch) || renderedEpoch != epoch) return;
    if (id == 'import' || id == 'lobby') {
      _requestGeneration++;
    }
    actionQueue.add(id);
    _drainAction();
  }

  void _drainAction() {
    if (!current(eventEpoch.value)) return;
    final action = actionQueue.take();
    if (action != null) {
      unawaited(_event('action', action: action));
    }
  }

  @override
  Widget build(BuildContext context) {
    final chrome = WindowChromeScope.maybeLayoutOf(context);
    final inline = chrome?.inline == true && chrome?.reveal != null;
    final extent = view['size'];
    final w = extent is List && extent.length == 2 ? extent.first : null;
    final h = extent is List && extent.length == 2 ? extent.last : null;
    final size = Size(
      w is num ? w.clamp(1, 8192).toDouble() : 1000,
      h is num ? h.clamp(1, 8192).toDouble() : 500,
    );
    final actions = view['actions'];
    final hud = view['overlay'] == 'hud';
    final body = LayoutBuilder(
      builder: (context, box) {
        final fit = applyBoxFit(BoxFit.contain, size, box.biggest).destination;
        final topMargin = (box.maxHeight - fit.height) / 2;
        final sideMargin = (box.maxWidth - fit.width) / 2;
        final chromeHeight = inline
            ? kInlineChromeInset
            : kMinInteractiveDimension;
        // Wide phones can put Close entirely in the side letterbox. A tall
        // window already has room above the stage for its own controls.
        final inset =
            topMargin >= chromeHeight ||
                !inline && sideMargin >= kMinInteractiveDimension
            ? 0.0
            : chromeHeight;
        final rasterScale =
            MediaQuery.devicePixelRatioOf(context) *
            math.min(
              box.maxWidth / size.width,
              (box.maxHeight - inset) / size.height,
            );
        canvasRasterScale = rasterScale > 0 && rasterScale.isFinite
            ? rasterScale
            : null;
        void pointer(String kind, PointerEvent e) => _input([
          kind,
          e.pointer,
          e.localPosition.dx * size.width / box.maxWidth,
          e.localPosition.dy * size.height / box.maxHeight,
        ]);
        final controls = Wrap(
          alignment: WrapAlignment.center,
          children: [
            if (actions is List)
              for (final a in actions.whereType<Map>().take(24))
                if (a['id'] is String && a['label'] is String)
                  TextButton(
                    onPressed: a['enabled'] == false
                        ? null
                        : () => _action(a['id'] as String),
                    child: Text(a['label'] as String),
                  ),
          ],
        );
        return Stack(
          fit: StackFit.expand,
          children: [
            Positioned(
              left: 0,
              top: 0,
              width: 1,
              height: 1,
              child: IgnorePointer(child: workerView),
            ),
            ColoredBox(
              color: Color(
                view['background'] is int ? view['background'] : 0xff10151b,
              ),
            ),
            if (view['layers'] is List && error == null)
              Padding(
                padding: EdgeInsets.only(top: inset),
                child: FittedBox(
                  fit: BoxFit.contain,
                  child: RepaintBoundary(
                    key: const ValueKey('plugin-scene-boundary'),
                    child: SizedBox.fromSize(
                      key: const ValueKey('plugin-canvas'),
                      size: size,
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          Listener(
                            behavior: HitTestBehavior.opaque,
                            onPointerDown: (e) => _input([
                              'down',
                              e.pointer,
                              e.localPosition.dx,
                              e.localPosition.dy,
                            ]),
                            onPointerMove: (e) => _input([
                              'move',
                              e.pointer,
                              e.localPosition.dx,
                              e.localPosition.dy,
                            ]),
                            onPointerUp: (e) => _input([
                              'up',
                              e.pointer,
                              e.localPosition.dx,
                              e.localPosition.dy,
                            ]),
                            onPointerCancel: (e) => _input([
                              'cancel',
                              e.pointer,
                              e.localPosition.dx,
                              e.localPosition.dy,
                            ]),
                          ),
                          PluginCanvasScene(
                            layers: view['layers'] as List,
                            rasterScale: rasterScale,
                            vertexGrid: PluginCanvasScene.gridFor(
                              view['subpixelBits'],
                              rasterScale,
                            ),
                            assets: images,
                            textures: textures?.images ?? const {},
                            spriteTextures:
                                textures?.spriteTextures ?? const {},
                            fontFamilies: fontFamilies,
                            coverUrl: player.current?.coverUrl,
                            onAction: _action,
                            mesh: CustomPaint(
                              painter: _CanvasPainter(
                                size,
                                view['polygons'],
                                skip: view['meshFrom'],
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              )
            else ...[
              Listener(
                behavior: HitTestBehavior.opaque,
                onPointerDown: (e) => pointer('down', e),
                onPointerMove: (e) => pointer('move', e),
                onPointerUp: (e) => pointer('up', e),
                onPointerCancel: (e) => pointer('cancel', e),
                child: CustomPaint(
                  key: const ValueKey('plugin-canvas'),
                  painter: _CanvasPainter(size, view['polygons']),
                ),
              ),
              if (!hud || error != null)
                const ColoredBox(color: Color(0x99000000)),
              if (!hud || error != null)
                Center(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 48,
                      vertical: 16,
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          view['heading']?.toString() ?? widget.page.title,
                          style: Theme.of(context).textTheme.headlineSmall,
                          textAlign: TextAlign.center,
                        ),
                        if (view['text'] != null || error != null)
                          Text(
                            error ?? view['text'].toString(),
                            textAlign: TextAlign.center,
                          ),
                        controls,
                      ],
                    ),
                  ),
                )
              else ...[
                Align(
                  alignment: Alignment.topCenter,
                  child: SafeArea(child: controls),
                ),
                Center(
                  child: IgnorePointer(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          view['heading']?.toString() ?? '',
                          style: Theme.of(context).textTheme.headlineMedium,
                        ),
                        Text(
                          view['text']?.toString() ?? '',
                          textAlign: TextAlign.center,
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ],
            Positioned(
              top: 0,
              right: 0,
              child: inline
                  ? WindowChromeActions(
                      playerDriven: false,
                      leading: TextButton.icon(
                        onPressed: () => Navigator.of(context).maybePop(),
                        icon: const Icon(Icons.logout_rounded, size: 16),
                        label: Text(context.tr('退出')),
                      ),
                      children: const [],
                    )
                  : CloseButton(
                      onPressed: () => Navigator.of(context).maybePop(),
                    ),
            ),
          ],
        );
      },
    );
    return Theme(
      data: ThemeData.dark(useMaterial3: true),
      child: Scaffold(
        body: SafeArea(
          child: Focus(
            focusNode: focus,
            onKeyEvent: (_, e) {
              final key = e.logicalKey.keyLabel.toLowerCase();
              final keys = view['keys'];
              if (view['animate'] != true ||
                  e is KeyRepeatEvent ||
                  keys is! List ||
                  !keys.contains(key)) {
                return KeyEventResult.ignored;
              }
              _input([e is KeyUpEvent ? 'keyup' : 'keydown', key]);
              return KeyEventResult.handled;
            },
            child: LayoutBuilder(
              builder: (_, b) => RotatedBox(
                quarterTurns:
                    widget.page.landscape && mobile && b.maxHeight > b.maxWidth
                    ? 1
                    : 0,
                child: body,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _CanvasPainter extends CustomPainter {
  const _CanvasPainter(this.coordinates, this.polygons, {this.skip});
  final Object? skip;
  final Size coordinates;
  final Object? polygons;
  @override
  void paint(Canvas canvas, Size size) {
    final shapes = polygons;
    if (shapes is! List) return;
    canvas.save();
    canvas.scale(
      size.width / coordinates.width,
      size.height / coordinates.height,
    );
    final paint = Paint();
    for (final p
        in shapes
            .skip(skip is int ? (skip as int).clamp(0, shapes.length) : 0)
            .take(4096)) {
      if (p is! List ||
          p.length < 7 ||
          p.length > 65 ||
          p.length.isEven ||
          p.first is! int ||
          !p.skip(1).every((v) => v is num && v.isFinite)) {
        continue;
      }
      final path = Path()..moveTo(p[1].toDouble(), p[2].toDouble());
      for (int i = 3; i < p.length; i += 2) {
        path.lineTo(p[i].toDouble(), p[i + 1].toDouble());
      }
      canvas.drawPath(path..close(), paint..color = Color(p.first as int));
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_CanvasPainter old) =>
      skip != old.skip ||
      polygons != old.polygons ||
      coordinates != old.coordinates;
}
