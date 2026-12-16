const double kPluginCanvasFpsMin = 1;
const double kPluginCanvasFpsMax = 500;
const double kPluginCanvasFpsDefault = kPluginCanvasFpsMax;

double normalizePluginCanvasFps(double fps) {
  if (!fps.isFinite) return kPluginCanvasFpsDefault;
  return fps.clamp(kPluginCanvasFpsMin, kPluginCanvasFpsMax).roundToDouble();
}

class PluginCanvasFrameScheduler {
  double? _fps;
  Duration? _nextFrame;

  bool shouldDispatch(Duration elapsed, double fps) {
    final double nextFps = normalizePluginCanvasFps(fps);
    if (_fps != nextFps) {
      _fps = nextFps;
      _nextFrame = elapsed;
    }

    final due = _nextFrame ?? elapsed;
    // A small variation in vsync timestamps should not skip a whole refresh
    // when the selected cap matches the display rate.
    if ((due - elapsed).inMicroseconds > 250) return false;
    final interval = Duration(
      microseconds: (Duration.microsecondsPerSecond / nextFps).round(),
    );
    // Keep fractional refresh intervals across ticks, but discard a backlog.
    _nextFrame = (elapsed - due >= interval ? elapsed : due) + interval;
    return true;
  }

  void reset() {
    _fps = null;
    _nextFrame = null;
  }
}
