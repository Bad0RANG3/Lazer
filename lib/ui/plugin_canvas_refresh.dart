import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'plugin_canvas_ticker.dart';

/// One controller per canvas page. Only the visible, animating page owns the
/// Android window's refresh request, including during route transitions.
class PluginCanvasRefresh {
  static const _channel = OptionalMethodChannel('dev.naominet.lazer/system_ui');
  static PluginCanvasRefresh? _owner;
  static AppLifecycleListener? _lifecycle;
  static double _requestedFps = 0;

  bool _disposed = false;

  void update({required bool active, required double fps}) {
    if (_disposed ||
        kIsWeb ||
        defaultTargetPlatform != TargetPlatform.android) {
      return;
    }
    if (!active && _owner != this) return;

    final cap = active ? normalizePluginCanvasFps(fps) : 0.0;
    if (cap <= 60) {
      _release();
      return;
    }
    _owner = this;
    if (cap == _requestedFps) return;
    _requestedFps = cap;
    // AudioService can keep the Dart engine alive across Activity recreation.
    // Replay the active request when a new window resumes.
    _lifecycle ??= AppLifecycleListener(onResume: _apply);
    unawaited(_apply());
  }

  static void _release() {
    if (_owner == null) return;
    _owner = null;
    _requestedFps = 0;
    _lifecycle?.dispose();
    _lifecycle = null;
    unawaited(_apply());
  }

  static Future<void> _apply() async {
    try {
      await _channel.invokeMethod<void>('setPluginCanvasRefreshRate', {
        'fps': _requestedFps,
      });
    } on PlatformException {
      // The canvas can continue at the system-selected refresh rate.
    }
  }

  void dispose() {
    _disposed = true;
    if (_owner == this) _release();
  }
}
