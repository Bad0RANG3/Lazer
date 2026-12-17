import 'dart:async';

import 'package:flutter/services.dart';

/// A USB candidate, not proof of an opened direct-output session. The native
/// backend verifies its descriptors, clock and exclusive interface claims.
class AndroidUsbAudioDevice {
  const AndroidUsbAudioDevice({
    required this.id,
    required this.name,
    required this.vendorId,
    required this.productId,
    required this.hasPermission,
  });

  final String id;
  final String name;
  final int vendorId;
  final int productId;
  final bool hasPermission;

  // Android assigns a new bus address on reconnect. This identifies a model,
  // so it can only select a device when exactly one matching DAC is present.
  String get modelId => 'android-usb:model:$vendorId:$productId';

  factory AndroidUsbAudioDevice.fromMap(Map<Object?, Object?> map) =>
      AndroidUsbAudioDevice(
        id: map['id'] as String,
        name: map['name'] as String,
        vendorId: map['vendorId'] as int,
        productId: map['productId'] as int,
        hasPermission: map['hasPermission'] as bool? ?? false,
      );
}

/// Owns the Android permission/connection bridge. Persistent device settings use
/// a model or a legacy device path. Ephemeral FD tokens must never be saved. Resolve
/// immediately before passing settings to the native engine. PCM never crosses
/// this channel: the native render thread writes directly through libusb.
class AndroidUsbAudio {
  AndroidUsbAudio({MethodChannel? channel})
    : _channel =
          channel ?? const MethodChannel('dev.naominet.lazer/usb_audio') {
    _channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'detached':
          if (call.arguments is String) _detached.add(call.arguments as String);
          _deviceChanges.add(null);
        case 'attached':
        case 'devicesChanged':
          _deviceChanges.add(null);
        case 'mediaGain':
          _mediaGain.add(_safeGain(call.arguments));
      }
    });
  }

  static final instance = AndroidUsbAudio();
  static bool isUsbDeviceId(String? id) =>
      id?.startsWith('android-usb:') ?? false;

  final MethodChannel _channel;
  final _detached = StreamController<String>.broadcast();
  final _deviceChanges = StreamController<void>.broadcast();
  final _mediaGain = StreamController<double>.broadcast();
  Stream<String> get detachedDevices => _detached.stream;
  Stream<void> get deviceChanges => _deviceChanges.stream;
  Stream<double> get mediaGainChanges => _mediaGain.stream;

  static double _safeGain(Object? gain) =>
      gain is num && gain.isFinite ? gain.clamp(0, 1).toDouble() : 0;

  Future<double> mediaGain() async =>
      _safeGain(await _channel.invokeMethod<Object?>('mediaGain'));

  Future<double> watchMediaVolume() async =>
      _safeGain(await _channel.invokeMethod<Object?>('watchMediaVolume'));

  Future<void> stopMediaVolume() =>
      _channel.invokeMethod<void>('stopMediaVolume');

  Future<List<AndroidUsbAudioDevice>> listDevices() async {
    final devices = await _channel.invokeListMethod<Object?>('listDevices');
    return [
      for (final device in devices ?? const <Object?>[])
        AndroidUsbAudioDevice.fromMap(device as Map<Object?, Object?>),
    ];
  }

  Future<String> _devicePath(String deviceId) async {
    if (!deviceId.startsWith('android-usb:model:')) return deviceId;
    final candidates = await listDevices();
    final matches = candidates.where((device) => device.modelId == deviceId);
    if (matches.length != 1) {
      throw StateError(
        'Select a connected USB DAC with an unambiguous identity',
      );
    }
    return matches.single.id;
  }

  Future<String> resolveDeviceId(String deviceId) async =>
      (await openDevice(deviceId)).token;

  Future<({String path, String token})> openDevice(String deviceId) async {
    if (deviceId.startsWith('android-usb-fd:')) {
      throw StateError(
        'USB connection tokens cannot be reused as device settings',
      );
    }
    if (!isUsbDeviceId(deviceId)) return (path: deviceId, token: deviceId);
    final path = await _devicePath(deviceId);
    final token = await _channel.invokeMethod<String>('openDevice', {
      'id': path,
    });
    if (token == null || !RegExp(r'^android-usb-fd:[0-9]+$').hasMatch(token)) {
      throw StateError('Android USB did not return a live connection');
    }
    return (path: path, token: token);
  }

  /// Call after the native engine has closed the device. A subsequent resolve
  /// opens a fresh connection, requesting permission only when Android requires it.
  Future<void> releaseDevice(String deviceId) =>
      _channel.invokeMethod<void>('closeDevice', {'id': deviceId});

  Future<void> closeConnections() => _channel.invokeMethod<void>('closeAll');
}
