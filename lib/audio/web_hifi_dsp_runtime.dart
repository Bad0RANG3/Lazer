import 'dart:async';
import 'dart:js_interop';

import 'package:web/web.dart' as web;

import 'web_hifi_dsp_bootstrap.dart';
import 'web_hifi_dsp_config.dart';

/// Owns the browser AudioWorklet graph that runs the Web HiFi DSP.
///
/// just_audio_web keeps its `<audio>` element detached from the document.
/// [installWebHifiDspElementCapture] records it before this class is asked to
/// connect anything, and this runtime feeds that element through the wasm
/// AudioWorklet and back to the normal audio output.
class WebHifiDspRuntime {
  WebHifiDspRuntime({this.onStateChanged});

  static const String processorName = 'lazer-hifi-processor-v1';

  final void Function()? onStateChanged;

  web.AudioContext? _context;
  final List<web.AudioWorkletNode> _nodes = <web.AudioWorkletNode>[];
  final Set<web.HTMLMediaElement> _connected =
      Set<web.HTMLMediaElement>.identity();
  WebHifiDspConfig? _config;
  Future<void>? _starting;
  JSFunction? _gestureListener;
  Timer? _connectTimer;
  bool _disposed = false;
  JSArrayBuffer? _wasmBytes;

  String? _error;
  int _readyNodes = 0;
  int _metricMessages = 0;
  double _lastReductionDb = 0.0;

  bool get hasNodes => _nodes.isNotEmpty;
  bool get ready => _readyNodes > 0;
  bool get initializing => _starting != null;
  String? get error => _error;
  int get nodeCount => _nodes.length;
  int get metricMessages => _metricMessages;
  double get lastReductionDb => _lastReductionDb;

  void _notify() => onStateChanged?.call();

  /// Arms the resume path. Browsers only let an AudioContext leave the
  /// suspended state after a user gesture, and the first gesture may happen
  /// after the settings page loaded.
  void armGestureResume() {
    if (_gestureListener != null) return;
    _gestureListener = ((web.Event _) {
      unawaited(_resumeAudioContext());
    }).toJS;
    for (final String type in <String>[
      'pointerdown',
      'keydown',
      'touchstart',
    ]) {
      web.window.addEventListener(type, _gestureListener);
    }
  }

  Future<void> setConfig(WebHifiDspConfig config) async {
    _config = config;
    await _ensureStarted();
    if (_nodes.isNotEmpty) _broadcastConfig();
    _notify();
  }

  Future<void> _ensureStarted() {
    return _starting ??= _start().whenComplete(() => _starting = null);
  }

  Future<void> _start() async {
    try {
      final web.AudioContext context = web.AudioContext();
      _context = context;
      armGestureResume();
      final String moduleUrl = Uri.base
          .resolve('lazer_hifi_worklet.js')
          .toString();
      await context.audioWorklet.addModule(moduleUrl).toDart;
      _wasmBytes ??= await _fetchWasmBytes();
      _connectElements(context);
      if (_nodes.isEmpty) {
        _scheduleConnectPolling();
      } else {
        _error = null;
      }
      unawaited(_resumeAudioContext());
    } catch (error) {
      _error = 'Web Audio DSP 初始化失败：$error';
    }
    _notify();
  }

  /// AudioWorkletGlobalScope has no fetch(), so download the wasm on the
  /// window thread and hand the bytes over in the node's init message.
  Future<JSArrayBuffer> _fetchWasmBytes() async {
    final String wasmUrl = Uri.base.resolve('lazer_hifi_dsp.wasm').toString();
    final web.Response response = await web.window.fetch(wasmUrl.toJS).toDart;
    if (!response.ok) {
      throw StateError('Unable to load $wasmUrl (HTTP ${response.status})');
    }
    return response.arrayBuffer().toDart;
  }

  /// just_audio_web creates its `<audio>` element lazily on the first load,
  /// after the settings page has already attached. Poll the captured list
  /// until a player exists instead of treating that normal state as failure.
  void _scheduleConnectPolling() {
    if (_connectTimer != null || _disposed) return;
    _connectTimer = Timer.periodic(const Duration(milliseconds: 500), (_) {
      final web.AudioContext? context = _context;
      if (context == null || _disposed) return;
      _connectElements(context);
      if (_nodes.isNotEmpty) {
        _connectTimer?.cancel();
        _connectTimer = null;
        _error = null;
        unawaited(_resumeAudioContext());
        _notify();
      }
    });
  }

  void _connectElements(web.AudioContext context) {
    for (final web.HTMLMediaElement element in webHifiCapturedAudioElements()) {
      if (_connected.contains(element)) continue;
      try {
        final web.MediaElementAudioSourceNode source = context
            .createMediaElementSource(element);
        final web.AudioWorkletNode node = web.AudioWorkletNode(
          context,
          processorName,
          web.AudioWorkletNodeOptions(
            numberOfInputs: 1,
            numberOfOutputs: 1,
            outputChannelCount: <JSNumber>[2.toJS].toJS,
          ),
        );
        _listen(node);
        source.connect(node);
        node.connect(context.destination);
        _nodes.add(node);
        _connected.add(element);
        _initializeNode(node);
      } catch (error) {
        _error = 'Web Audio DSP 无法接入音频元素：$error';
      }
    }
  }

  void _listen(web.AudioWorkletNode node) {
    node.port.onmessage = ((web.MessageEvent event) {
      final Object? data = event.data.dartify();
      if (data is! Map) return;
      final Object? type = data['type'];
      if (type == 'ready') {
        _readyNodes += 1;
        _error = null;
        _notify();
      } else if (type == 'error') {
        _error = 'Web Audio DSP 加载失败：${data['message'] ?? '未知错误'}';
        _notify();
      } else if (type == 'metrics') {
        _metricMessages += 1;
        final Object? reduction = data['reductionDb'];
        if (reduction is num) _lastReductionDb = reduction.toDouble();
      }
    }).toJS;
  }

  void _initializeNode(web.AudioWorkletNode node) {
    node.port.postMessage(
      <String, Object?>{
        'type': 'init',
        'wasmBytes': _wasmBytes,
        'config': _config?.toJson(),
      }.jsify(),
    );
  }

  void _broadcastConfig() {
    final WebHifiDspConfig? config = _config;
    if (config == null) return;
    final JSAny? message = <String, Object?>{
      'type': 'config',
      'config': config.toJson(),
    }.jsify();
    for (final web.AudioWorkletNode node in _nodes) {
      node.port.postMessage(message);
    }
  }

  Future<void> _resumeAudioContext() async {
    final web.AudioContext? context = _context;
    if (context == null) return;
    try {
      await context.resume().toDart;
    } catch (_) {
      // The next user gesture retries; no state change is needed for a
      // NotAllowedError from an early best-effort resume.
    }
  }

  void dispose() {
    _disposed = true;
    _connectTimer?.cancel();
    _connectTimer = null;
    if (_gestureListener != null) {
      for (final String type in <String>[
        'pointerdown',
        'keydown',
        'touchstart',
      ]) {
        web.window.removeEventListener(type, _gestureListener);
      }
      _gestureListener = null;
    }
  }
}
