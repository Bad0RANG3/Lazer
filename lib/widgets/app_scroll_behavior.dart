import 'dart:math' as math;
import 'dart:async';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/scheduler.dart';
import '../scrolling/scroll_motion.dart';

/// Shared momentum and acceleration for touch flings and mouse wheels.
class AppScrollBehavior extends MaterialScrollBehavior {
  const AppScrollBehavior({
    this.retention = ScrollMotion.defaultRetention,
    this.acceleration = ScrollMotion.defaultAcceleration,
  });
  final double retention;
  final double acceleration;
  @override
  bool shouldNotify(covariant AppScrollBehavior oldDelegate) =>
      oldDelegate.retention != retention ||
      oldDelegate.acceleration != acceleration;
  @override
  Widget buildScrollbar(
    BuildContext context,
    Widget child,
    ScrollableDetails details,
  ) => child;
  @override
  Widget buildOverscrollIndicator(
    BuildContext context,
    Widget child,
    ScrollableDetails details,
  ) => _WheelMomentum(
    details: details,
    retention: retention,
    acceleration: acceleration,
    smoothDiscreteWheel:
        getPlatform(context) == TargetPlatform.windows ||
        getPlatform(context) == TargetPlatform.linux,
    child: child,
  );
  @override
  ScrollPhysics getScrollPhysics(BuildContext context) {
    final platform = getPlatform(context);
    if ((platform == TargetPlatform.iOS || platform == TargetPlatform.macOS) &&
        ScrollMotion.isNative(
          retention: retention,
          acceleration: acceleration,
        )) {
      return const BouncingScrollPhysics(
        parent: AlwaysScrollableScrollPhysics(),
      );
    }
    return InertiaScrollPhysics(
      retention: retention,
      acceleration: acceleration,
    );
  }
}

class InertiaScrollPhysics extends ClampingScrollPhysics {
  const InertiaScrollPhysics({
    required this.retention,
    this.acceleration = ScrollMotion.defaultAcceleration,
    super.parent,
  });
  final double retention;
  final double acceleration;
  @override
  InertiaScrollPhysics applyTo(ScrollPhysics? ancestor) => InertiaScrollPhysics(
    retention: retention,
    acceleration: acceleration,
    parent: buildParent(ancestor),
  );
  @override
  double carriedMomentum(double existingVelocity) =>
      ScrollMotion.carriedVelocity(
        existingVelocity,
        retention: retention,
        acceleration: acceleration,
      );
  @override
  Simulation? createBallisticSimulation(
    ScrollMetrics position,
    double velocity,
  ) {
    final tolerance = toleranceFor(position);
    if (position.outOfRange) {
      return super.createBallisticSimulation(position, velocity);
    }
    if (velocity.abs() < tolerance.velocity ||
        (velocity < 0 && position.pixels <= position.minScrollExtent) ||
        (velocity > 0 && position.pixels >= position.maxScrollExtent)) {
      return null;
    }
    // At the defaults the settings must reproduce Flutter's stock scrolling,
    // so hand the fling to the framework's own clamping simulation instead of
    // approximating it with a tuned friction curve.
    if (ScrollMotion.isNative(
      retention: retention,
      acceleration: acceleration,
    )) {
      return ClampingScrollSimulation(
        position: position.pixels,
        velocity: velocity,
        tolerance: tolerance,
      );
    }
    return FrictionSimulation(
      math.pow(retention, 60).toDouble(),
      position.pixels,
      velocity,
      tolerance: tolerance,
    );
  }
}

/// The active scroll behavior with mouse dragging enabled.
///
/// Material accepts touch-like pointers on Android and iOS, so a phone-sized
/// emulator, a tablet with a mouse or a head unit can tap a card but cannot
/// drag a horizontal shelf. The shelf has no competing mouse gesture, and the
/// rest of the behavior (wheel momentum, physics) stays as configured.
ScrollBehavior shelfScrollBehavior(BuildContext context) {
  final ScrollBehavior behavior = ScrollConfiguration.of(context);
  return behavior.copyWith(
    dragDevices: <PointerDeviceKind>{
      ...behavior.dragDevices,
      PointerDeviceKind.mouse,
    },
  );
}

class _WheelMomentum extends StatefulWidget {
  const _WheelMomentum({
    required this.details,
    required this.retention,
    required this.acceleration,
    required this.smoothDiscreteWheel,
    required this.child,
  });
  final ScrollableDetails details;
  final double retention;
  final double acceleration;
  final bool smoothDiscreteWheel;
  final Widget child;
  @override
  State<_WheelMomentum> createState() => _WheelMomentumState();
}

class _WheelMomentumState extends State<_WheelMomentum>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  Ticker? _ticker;
  ScrollPositionWithSingleContext? _trackingPosition;
  _WheelMomentumActivity? _activity;
  double _velocity = 0;
  Duration _last = Duration.zero;
  bool _visible = true;
  bool _lifecycleVisible = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _ticker ??= createTicker(_tick);
    _visible = TickerMode.valuesOf(context).enabled;
    if (!_visible) _stop();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _lifecycleVisible = state == AppLifecycleState.resumed;
    if (!_lifecycleVisible) _stop();
  }

  ScrollPositionWithSingleContext? get _position {
    final controller = widget.details.controller;
    if (controller == null || controller.positions.length != 1) return null;
    final position = controller.position;
    return position is ScrollPositionWithSingleContext ? position : null;
  }

  void _stop() {
    _ticker?.stop();
    _velocity = 0;
    _last = Duration.zero;
    final position = _position ?? _trackingPosition;
    final activity = _activity;
    _trackingPosition = null;
    _activity = null;
    // setPixels is only legal while a scrolling activity owns the position.
    // End that activity once, rather than emitting a start/end pair for every
    // animated frame as jumpTo does.
    if (position != null &&
        activity != null &&
        activity.isAlive &&
        identical(activity.delegate, position)) {
      position.goIdle();
    }
  }

  void _tick(Duration elapsed) {
    final dt = (elapsed - _last).inMicroseconds / 1e6;
    _last = elapsed;
    final position = _position;
    final activity = _activity;
    if (position == null ||
        activity == null ||
        !activity.isAlive ||
        !identical(activity.delegate, position) ||
        _velocity.abs() < 5) {
      _stop();
      return;
    }
    _trackingPosition = position;
    if (dt <= 0 || dt > 0.1) return;
    final native = ScrollMotion.isNative(
      retention: widget.retention,
      acceleration: widget.acceleration,
    );
    final double decay = -math.log(native ? .95 : widget.retention) * 60;
    final double factor = math.exp(-decay * dt);
    final next = (position.pixels + _velocity * (1 - factor) / decay).clamp(
      position.minScrollExtent,
      position.maxScrollExtent,
    );
    if (next == position.pixels) {
      _stop();
      return;
    }
    position.setPixels(next);
    _velocity *= factor;
    activity.velocity = _velocity;
    if (_velocity.abs() < 5) _stop();
  }

  void _wheel(PointerSignalEvent event) {
    if (event is! PointerScrollEvent || !_visible || !_lifecycleVisible) return;
    // Stock Flutter applies a wheel step synchronously with no momentum. The
    // default settings must feel exactly like that, so leave the signal alone
    // until the inertia sliders are actually moved.
    if (ScrollMotion.isNative(
          retention: widget.retention,
          acceleration: widget.acceleration,
        ) &&
        !widget.smoothDiscreteWheel) {
      return;
    }
    final position = _position;
    if (position == null ||
        !position.physics.shouldAcceptUserOffset(position)) {
      return;
    }
    final horizontal =
        axisDirectionToAxis(widget.details.direction) == Axis.horizontal;
    var delta = horizontal ? event.scrollDelta.dx : event.scrollDelta.dy;
    // High-resolution trackpad deltas already carry operating-system momentum.
    if (widget.smoothDiscreteWheel && delta.abs() < 18) return;
    if (widget.details.direction == AxisDirection.up ||
        widget.details.direction == AxisDirection.left) {
      delta = -delta;
    }
    final bounded = (position.pixels + delta).clamp(
      position.minScrollExtent,
      position.maxScrollExtent,
    );
    if (delta == 0 || bounded == position.pixels) return;
    final before = position.pixels;
    // Scrollable claims the signal before its chrome receives it. Replace
    // that synchronous step before the next painted frame, only if this
    // viewport actually consumed it (nested scroll views remain independent).
    scheduleMicrotask(() {
      if (!mounted ||
          !_visible ||
          !_lifecycleVisible ||
          _position != position ||
          position.pixels == before) {
        return;
      }
      final consumed = position.pixels - before;
      _velocity = ScrollMotion.addWheelImpulse(
        _velocity,
        consumed,
        acceleration: widget.acceleration,
      );
      final activity = _activity;
      if (activity == null ||
          !activity.isAlive ||
          !identical(activity.delegate, position)) {
        final nextActivity = _WheelMomentumActivity(position)
          ..velocity = _velocity;
        _activity = nextActivity;
        position.beginActivity(nextActivity);
      } else {
        activity.velocity = _velocity;
      }
      // The synchronous step only probed what this viewport would consume.
      // Put it back inside our own activity, without jumpTo's intermediate
      // idle and end notification.
      position.setPixels(before);
      _trackingPosition = position;
      final ticker = _ticker;
      if (ticker != null && !ticker.isActive) {
        _last = Duration.zero;
        ticker.start();
      }
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _trackingPosition = null;
    _activity = null;
    _ticker?.stop();
    _ticker?.dispose();
    _ticker = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Listener(
    onPointerSignal: _wheel,
    onPointerDown: (_) => _stop(),
    child: widget.child,
  );
}

/// A real scroll activity keeps the viewport in its scrolling state for the
/// whole momentum glide. Driving it through [ScrollPosition.setPixels] sends
/// one update per presented frame; a jump per tick instead idles the viewport
/// and dispatches a complete start/update/end cycle at display refresh rate.
class _WheelMomentumActivity extends ScrollActivity {
  _WheelMomentumActivity(super.delegate);

  bool isAlive = true;
  @override
  double velocity = 0;

  @override
  void dispose() {
    isAlive = false;
    super.dispose();
  }

  @override
  bool get isScrolling => true;

  @override
  bool get shouldIgnorePointer => false;
}
