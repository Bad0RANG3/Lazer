import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/audio/android_usb_audio.dart';
import 'package:lazer_nextgen/audio/audio_engine.dart';
import 'package:lazer_nextgen/audio/hifi_controller_io.dart';
import 'package:lazer_nextgen/audio/native/lazer_audio_library_io.dart';
import 'package:lazer_nextgen/audio/native/lazer_audio_abi.dart';
import 'package:lazer_nextgen/audio/native/lazer_audio_engine.dart';
import 'package:lazer_nextgen/audio/native/lazer_audio_worker.dart';
import 'package:lazer_nextgen/audio/native/audio_stream_cache.dart';
import 'package:lazer_nextgen/state/hifi_settings.dart';

class _CatalogApi extends LazerAudioApi {
  _CatalogApi(this.usbSupported, [this.worker])
    : super(DynamicLibrary.process());
  final bool usbSupported;
  final _DeviceWorker? worker;
  @override
  bool get supportsAndroidUsb => usbSupported;

  @override
  String Function(Pointer<Void>) get lastError =>
      (_) => 'USB test refusal';

  @override
  int Function(Pointer<Void>, double) get setVolume => (_, gain) {
    final device = worker!;
    device.events.add('live_volume');
    device.volumes.add(gain);
    return device.volumeStatus;
  };

  // A real DLL may already have been loaded by the desktop catalog test.
  // The fixture's sentinel engine address must never reach its log reader.
  @override
  int Function(Pointer<Void>, Pointer<Int32>, Pointer<Uint8>, int)?
  get readLog => null;

  @override
  int Function(Pointer<Void>, Pointer<LazerAudioStreamInfo>) get streamInfo =>
      (_, _) => lazerAudioErrorState;

  @override
  int Function(Pointer<Void>, Pointer<LazerAudioSnapshot>) get snapshot =>
      (_, _) => lazerAudioErrorState;
}

class _UnusedBridge implements LazerAudioBridgeApi {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('This test must not open a reader');
}

class _DeviceWorker implements LazerAudioWorker {
  _DeviceWorker(this.events);
  final List<String> events;
  final devices = <List<Object?>>[];
  final volumes = <double>[];
  final closed = Completer<void>();
  int deviceStatus = lazerAudioOk;
  int volumeStatus = lazerAudioOk;
  Completer<int>? pendingPause;

  @override
  Future<Object?> call(int op, List<Object?> params) async {
    events.add(LazerWorkerOp.describe(op));
    if (op == LazerWorkerOp.setDevice) {
      devices.add(List<Object?>.of(params));
      return deviceStatus;
    }
    if (op == LazerWorkerOp.setVolume) {
      volumes.add(params.last as double);
      return volumeStatus;
    }
    if (op == LazerWorkerOp.pause && pendingPause != null) {
      return pendingPause!.future;
    }
    return lazerAudioOk;
  }

  @override
  Future<void> close() async => closed.complete();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('test/hifi-usb-catalog');
  const nativeChannel = MethodChannel('dev.naominet.lazer/usb_audio');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late AndroidUsbAudio usb;
  late HifiController hifi;
  const id = 'android-usb:/dev/bus/usb/001/002';
  const reconnected = 'android-usb:/dev/bus/usb/001/017';
  const model = 'android-usb:model:1:2';
  Future<void> send(MethodChannel target, String method, Object? value) async {
    await messenger.handlePlatformMessage(
      target.name,
      target.codec.encodeMethodCall(MethodCall(method, value)),
      (_) {},
    );
    await pumpEventQueue();
  }

  Map<String, Object> device(String token) => {
    'id': token,
    'name': 'USB DAC',
    'vendorId': 1,
    'productId': 2,
    'hasPermission': false,
  };

  setUp(() {
    usb = AndroidUsbAudio(channel: channel);
    hifi = HifiController(
      const HifiSettings(outputToken: id, outputName: 'USB DAC'),
      engine: null,
      persist: (_) async {},
      catalogApi: _CatalogApi(true),
      androidUsb: usb,
    );
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    channel.setMethodCallHandler(null);
    messenger.setMockMethodCallHandler(nativeChannel, null);
    debugDefaultTargetPlatformOverride = null;
  });

  test(
    'USB catalog preserves requested route without opening permission',
    () async {
      final calls = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        return [device(id)];
      });
      await hifi.refreshDevices();
      expect(calls, ['listDevices']);
      expect(hifi.supportsDevices, isTrue);
      expect(hifi.supportsExclusiveMode, isTrue);
      expect(hifi.selectedDevice?.token, id);
      expect(hifi.selectedDevice?.identityIsEphemeral, isTrue);
      expect(hifi.normalizeSettings(hifi.settings).outputToken, model);
      expect(hifi.defaultDevice, isNull);
      expect(hifi.status.catalogKind, 'android-usb-uac2');
      hifi.dispose();
    },
  );

  test(
    'disconnected saved route is retained and never becomes system default',
    () async {
      messenger.setMockMethodCallHandler(channel, (_) async => []);
      await hifi.refreshDevices();
      expect(hifi.settings.outputToken, id);
      expect(hifi.selectedDevice, isNull);
      expect(hifi.defaultDevice, isNull);
      hifi.dispose();
    },
  );

  test('restoring a legacy path waits for the latest startup scan', () async {
    final first = Completer<Object?>();
    final latest = Completer<Object?>();
    var calls = 0;
    messenger.setMockMethodCallHandler(
      channel,
      (_) => ++calls == 1 ? first.future : latest.future,
    );
    hifi.attach();
    final restoring = hifi.update(hifi.settings, forceApply: true);
    final refresh = hifi.refreshDevices();
    first.complete([]);
    latest.complete([device(id)]);
    await Future.wait([refresh, restoring]);
    expect(hifi.settings.outputToken, model);
    expect(hifi.selectedDevice?.token, id);
    hifi.dispose();
  });

  test(
    'startup, attach, detach and replug refresh without asking permission',
    () async {
      hifi.dispose();
      hifi = HifiController(
        const HifiSettings(outputToken: model),
        engine: null,
        persist: (_) async {},
        catalogApi: _CatalogApi(true),
        androidUsb: usb,
      );
      var current = [device(id)];
      final calls = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        return current;
      });
      hifi.attach();
      hifi.attach();
      await pumpEventQueue();
      expect(hifi.selectedDevice?.token, id);
      expect(hifi.selectedDevice?.identityKey, model);
      current = [];
      await send(channel, 'detached', id);
      expect(hifi.devices, isEmpty);
      expect(hifi.settings.outputToken, model);
      current = [device(reconnected)];
      await send(channel, 'attached', reconnected);
      expect(hifi.selectedDevice?.token, reconnected);
      current = [device(id), device(reconnected)];
      await send(channel, 'devicesChanged', null);
      expect(hifi.selectedDevice, isNull);
      expect(hifi.devices.map((device) => device.identityKey), [
        id,
        reconnected,
      ]);
      hifi.dispose();
      await send(channel, 'attached', id);
      expect(calls, List.filled(4, 'listDevices'));
    },
  );

  test(
    'a saved model opens a fresh path and rejects ambiguous matches',
    () async {
      var current = [device(reconnected)];
      final opens = <Object?>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'listDevices') return current;
        opens.add(call.arguments);
        return 'android-usb-fd:23';
      });
      expect(await usb.resolveDeviceId(model), 'android-usb-fd:23');
      current = [device(id), device(reconnected)];
      await expectLater(usb.resolveDeviceId(model), throwsStateError);
      current = [];
      await expectLater(usb.resolveDeviceId(model), throwsStateError);
      expect(opens, [
        {'id': reconnected},
      ]);
      hifi.dispose();
    },
  );

  test('old native library cannot advertise USB exclusive capability', () {
    hifi.dispose();
    hifi = HifiController(
      const HifiSettings(outputToken: id),
      engine: null,
      persist: (_) async {},
      catalogApi: _CatalogApi(false),
      androidUsb: usb,
    );
    expect(hifi.supportsAndroidUsb, isFalse);
    expect(hifi.supportsExclusiveMode, isFalse);
    hifi.dispose();
  });

  test(
    'latest enumeration wins when two refreshes finish out of order',
    () async {
      final first = Completer<Object?>();
      final second = Completer<Object?>();
      var calls = 0;
      messenger.setMockMethodCallHandler(
        channel,
        (_) => ++calls == 1 ? first.future : second.future,
      );
      final older = hifi.refreshDevices();
      final newer = hifi.refreshDevices();
      second.complete([device('android-usb:new')]);
      await newer;
      first.complete([device('android-usb:old')]);
      await older;
      expect(hifi.devices.single.token, 'android-usb:new');
      expect(hifi.busy, isFalse);
      hifi.dispose();
    },
  );

  test('desktop refresh does not notify after controller disposal', () async {
    hifi.dispose();
    hifi = HifiController(
      const HifiSettings(),
      engine: null,
      persist: (_) async {},
      catalogApi: _CatalogApi(false),
    );
    var notifications = 0;
    hifi.addListener(() => ++notifications);
    final pending = hifi.refreshDevices();
    hifi.dispose();
    await pending;
    expect(notifications, 1);
  });

  test(
    'late enumeration after disposal does not notify or replace state',
    () async {
      final reply = Completer<Object?>();
      messenger.setMockMethodCallHandler(channel, (_) => reply.future);
      final pending = hifi.refreshDevices();
      hifi.dispose();
      reply.complete([device(id)]);
      await pending;
      expect(hifi.devices, isEmpty);
    },
  );

  test('USB capability remains optional for older imported libraries', () {
    expect(
      requiredEngineSymbols,
      isNot(contains('lazer_audio_android_usb_backend_version')),
    );
    expect(LazerAudioApi(DynamicLibrary.process()).supportsAndroidUsb, isFalse);
  });

  Future<(NativeAudioEngine, _DeviceWorker)> nativeEngine({
    bool supported = true,
    required List<String> events,
  }) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final directory = await Directory.systemTemp.createTemp('hifi-usb');
    addTearDown(() => directory.delete(recursive: true));
    final worker = _DeviceWorker(events);
    final native = NativeAudioEngine.forTesting(
      api: _CatalogApi(supported, worker),
      bridge: _UnusedBridge(),
      worker: worker,
      cache: AudioStreamCache(() async => directory),
    );
    addTearDown(() async {
      native.dispose();
      await worker.closed.future;
    });
    return (native, worker);
  }

  test('a DAC plugged in after startup works on the first play', () async {
    final events = <String>[];
    final (native, worker) = await nativeEngine(events: events);
    hifi.dispose();
    hifi = HifiController(
      const HifiSettings(outputToken: model),
      engine: native,
      persist: (_) async {},
      catalogApi: _CatalogApi(true),
      androidUsb: usb,
    );
    addTearDown(hifi.dispose);
    var current = <Map<String, Object>>[];
    messenger.setMockMethodCallHandler(channel, (_) async => current);
    messenger.setMockMethodCallHandler(nativeChannel, (call) async {
      if (call.method == 'listDevices') return current;
      if (call.method == 'openDevice') {
        expect(call.arguments, {'id': reconnected});
        return 'android-usb-fd:42';
      }
      return 0.0;
    });
    hifi.attach();
    await hifi.update(hifi.settings, forceApply: true);
    expect(hifi.lastApplyError, isNull);
    expect(events, ['set_dsp']);
    current = [device(reconnected)];
    await send(channel, 'attached', reconnected);
    expect(hifi.selectedDevice?.token, reconnected);
    expect(worker.devices, isEmpty);
    await native.setUrl('first.wav');
    await native.play();
    expect(worker.devices.single.last, 'android-usb-fd:42');
    expect(worker.volumes.last, 0);
    expect(events.last, 'play');
  });

  test(
    'native USB selection sends only live descriptors and surfaces refusal',
    () async {
      final events = <String>[];
      final (native, worker) = await nativeEngine(events: events);
      messenger.setMockMethodCallHandler(nativeChannel, (call) async {
        events.add('usb:${call.method}');
        return call.method == 'openDevice' ? 'android-usb-fd:42' : null;
      });
      await native.setDeviceSettings(
        const LazerDeviceSettings(deviceToken: id),
      );
      expect(worker.devices.single.last, 'android-usb-fd:42');
      worker.deviceStatus = lazerAudioErrorUnsupported;
      await expectLater(
        native.setDeviceSettings(const LazerDeviceSettings(deviceToken: id)),
        throwsStateError,
      );
      native.dispose();
      await worker.closed.future;
      expect(
        events.indexOf('destroy'),
        lessThan(events.indexOf('usb:closeAll')),
      );
    },
  );

  test('an engine without USB support never requests permission', () async {
    final events = <String>[];
    final (native, worker) = await nativeEngine(
      supported: false,
      events: events,
    );
    messenger.setMockMethodCallHandler(nativeChannel, (call) async {
      events.add('usb:${call.method}');
      return 'android-usb-fd:42';
    });
    await expectLater(
      native.setDeviceSettings(const LazerDeviceSettings(deviceToken: id)),
      throwsUnsupportedError,
    );
    expect(worker.devices, isEmpty);
    expect(events, isEmpty);
  });

  test(
    'USB applies media mute before play and tracks the live route',
    () async {
      final events = <String>[];
      final (native, worker) = await nativeEngine(events: events);
      var gain = 0.0;
      messenger.setMockMethodCallHandler(nativeChannel, (call) async {
        events.add('usb:${call.method}');
        return switch (call.method) {
          'openDevice' => 'android-usb-fd:42',
          'mediaGain' || 'watchMediaVolume' => gain,
          _ => null,
        };
      });
      await native.setVolume(0.6);
      await native.setDeviceSettings(
        const LazerDeviceSettings(deviceToken: id),
      );
      await native.setUrl('first.wav');
      expect(worker.volumes.last, 0);
      await native.play();
      expect(worker.volumes.last, 0);
      expect(
        events,
        containsAllInOrder(['usb:watchMediaVolume', 'live_volume', 'play']),
      );
      await send(nativeChannel, 'mediaGain', 0.5);
      expect(events.last, 'live_volume');
      expect(worker.volumes.last, closeTo(0.3, 1e-9));
      expect(native.appliedVolume, 0.6);
      await native.setVolume(0.2);
      expect(worker.volumes.last, closeTo(0.1, 1e-9));
      await native.pause();
      await send(nativeChannel, 'mediaGain', 1.0);
      expect(worker.volumes.last, closeTo(0.1, 1e-9));
      gain = 0.25;
      await native.play();
      expect(worker.volumes.last, closeTo(0.05, 1e-9));
      await native.setDeviceSettings(const LazerDeviceSettings());
      await send(nativeChannel, 'mediaGain', 0.0);
      expect(worker.volumes.last, 0);
      await native.setUrl('second.wav');
      expect(worker.volumes.last, 0.2);
      await send(nativeChannel, 'mediaGain', 0.0);
      expect(worker.volumes.last, 0.2);
      expect(
        events.where((event) => event == 'usb:stopMediaVolume'),
        hasLength(2),
      );
      hifi.dispose();
    },
  );

  test('a delayed volume read cannot undo a more recent mute', () async {
    final events = <String>[];
    final (native, worker) = await nativeEngine(events: events);
    final watching = Completer<void>();
    final initial = Completer<double>();
    messenger.setMockMethodCallHandler(nativeChannel, (call) async {
      if (call.method == 'openDevice') return 'android-usb-fd:42';
      if (call.method == 'watchMediaVolume') {
        watching.complete();
        return initial.future;
      }
      return 1.0;
    });
    await native.setDeviceSettings(const LazerDeviceSettings(deviceToken: id));
    await native.setUrl('first.wav');
    final starting = native.play();
    await watching.future;
    await send(nativeChannel, 'mediaGain', 0.0);
    initial.complete(1.0);
    await starting;
    expect(worker.volumes.last, 0);
    expect(events.last, 'play');
    hifi.dispose();
  });

  test('a delayed USB volume read cannot affect a new source', () async {
    final events = <String>[];
    final (native, worker) = await nativeEngine(events: events);
    final watching = Completer<void>();
    final initial = Completer<double>();
    messenger.setMockMethodCallHandler(nativeChannel, (call) async {
      if (call.method == 'openDevice') return 'android-usb-fd:42';
      if (call.method == 'watchMediaVolume') {
        watching.complete();
        return initial.future;
      }
      return 0.25;
    });
    await native.setDeviceSettings(const LazerDeviceSettings(deviceToken: id));
    await native.setUrl('first.wav');
    final starting = native.play();
    await watching.future;
    await native.setUrl('second.wav');
    initial.complete(1.0);
    await starting;
    expect(worker.volumes.last, 0.25);
    expect(events, isNot(contains('play')));
    hifi.dispose();
  });

  test('strict USB rejects attenuation before opening the source', () async {
    final events = <String>[];
    final (native, _) = await nativeEngine(events: events);
    messenger.setMockMethodCallHandler(nativeChannel, (call) async {
      if (call.method == 'openDevice') return 'android-usb-fd:42';
      return 0.25;
    });
    await native.setDeviceSettings(
      const LazerDeviceSettings(deviceToken: id, bitPerfect: true),
    );
    await expectLater(
      native.setUrl('strict.wav'),
      throwsA(
        isA<AudioOutputRefused>().having(
          (error) => error.kind,
          'kind',
          AudioFailureKind.volume,
        ),
      ),
    );
    expect(events, isNot(contains('open_file')));
    expect(native.active, isFalse);
    hifi.dispose();
  });

  test('detaching the resolved path ends the selected model session', () async {
    final events = <String>[];
    final (native, _) = await nativeEngine(events: events);
    messenger.setMockMethodCallHandler(nativeChannel, (call) async {
      events.add('usb:${call.method}');
      return switch (call.method) {
        'listDevices' => [device(reconnected)],
        'openDevice' => 'android-usb-fd:42',
        'mediaGain' || 'watchMediaVolume' => 0.25,
        _ => null,
      };
    });
    await native.setDeviceSettings(
      const LazerDeviceSettings(deviceToken: model),
    );
    await native.setUrl('first.wav');
    await native.play();
    await send(nativeChannel, 'detached', id);
    expect(events, isNot(contains('usb:stopMediaVolume')));
    final failure = native.failures.first;
    await send(nativeChannel, 'detached', reconnected);
    expect((await failure).message, contains('disconnected'));
    expect(events.last, 'usb:stopMediaVolume');
    hifi.dispose();
  });

  test('USB pauses if a strict stream refuses a lower media volume', () async {
    final events = <String>[];
    final (native, worker) = await nativeEngine(events: events);
    messenger.setMockMethodCallHandler(nativeChannel, (call) async {
      if (call.method == 'openDevice') return 'android-usb-fd:42';
      return 1.0;
    });
    await native.setDeviceSettings(
      const LazerDeviceSettings(deviceToken: id, bitPerfect: true),
    );
    await native.setUrl('strict.wav');
    await native.play();
    worker.volumeStatus = lazerAudioErrorUnsupported;
    final failure = native.failures.first;
    await send(nativeChannel, 'mediaGain', 0.0);
    expect(events.last, 'pause');
    expect((await failure).message, contains('attenuation'));
    hifi.dispose();
  });

  test('late pause after volume refusal cannot stop a newer play', () async {
    final events = <String>[];
    final (native, worker) = await nativeEngine(events: events);
    messenger.setMockMethodCallHandler(nativeChannel, (call) async {
      if (call.method == 'openDevice') return 'android-usb-fd:42';
      return 1.0;
    });
    await native.setDeviceSettings(
      const LazerDeviceSettings(deviceToken: id, bitPerfect: true),
    );
    await native.setUrl('strict.wav');
    await native.play();
    worker.pendingPause = Completer<int>();
    worker.volumeStatus = lazerAudioErrorUnsupported;
    await send(nativeChannel, 'mediaGain', 0.0);
    expect(events.last, 'pause');
    worker.volumeStatus = lazerAudioOk;
    await native.play();
    worker.pendingPause!.complete(lazerAudioOk);
    await pumpEventQueue();
    expect(native.active, isTrue);
    await send(nativeChannel, 'mediaGain', 1.0);
    expect(events.last, 'live_volume');
    hifi.dispose();
  });

  test(
    'permission arriving after native destruction releases its connection',
    () async {
      final events = <String>[];
      final (native, worker) = await nativeEngine(events: events);
      final opened = Completer<void>();
      final permission = Completer<String?>();
      messenger.setMockMethodCallHandler(nativeChannel, (call) async {
        events.add('usb:${call.method}');
        if (call.method == 'openDevice') {
          opened.complete();
          return permission.future;
        }
        return null;
      });
      final pending = native.setDeviceSettings(
        const LazerDeviceSettings(deviceToken: id),
      );
      final rejected = expectLater(pending, throwsStateError);
      await opened.future;
      native.dispose();
      await worker.closed.future;
      permission.complete('android-usb-fd:42');
      await rejected;
      expect(worker.devices, isEmpty);
      expect(
        events,
        containsAllInOrder([
          'usb:openDevice',
          'stop',
          'destroy',
          'usb:closeDevice',
        ]),
      );
    },
  );
}
