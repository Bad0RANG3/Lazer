import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/state/app_state.dart';
import 'package:lazer_nextgen/state/playback_queue_store.dart';
import 'package:lazer_nextgen/ui/plugin_canvas_ticker.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('stage FPS defaults to 500 and persists within its range', () async {
    final state = AppState(
      queueStore: PlaybackQueueStore(
        read: () async => null,
        write: (_) async {},
      ),
      artworkSeedLoader: (_) async => null,
    );
    addTearDown(state.dispose);

    await state.bootstrap();
    expect(state.pluginCanvasFps, kPluginCanvasFpsDefault);

    await state.setPluginCanvasFps(0);
    expect(state.pluginCanvasFps, kPluginCanvasFpsMin);

    await state.setPluginCanvasFps(800);
    expect(state.pluginCanvasFps, kPluginCanvasFpsMax);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getDouble(kPluginCanvasFpsPreferenceKey), kPluginCanvasFpsMax);
  });

  test('stage FPS restores the persisted value', () async {
    SharedPreferences.setMockInitialValues({
      kPluginCanvasFpsPreferenceKey: 144,
    });
    final state = AppState(
      queueStore: PlaybackQueueStore(
        read: () async => null,
        write: (_) async {},
      ),
      artworkSeedLoader: (_) async => null,
    );
    addTearDown(state.dispose);

    await state.bootstrap();
    expect(state.pluginCanvasFps, 144);
  });

  test('a 100 Hz display keeps cadence at 100 and 60 FPS caps', () {
    for (final cap in [100, 60]) {
      final scheduler = PluginCanvasFrameScheduler();
      var count = 0;
      for (var tick = 0; tick < 100; tick++) {
        final time = Duration(
          microseconds: tick * 10000 - (tick.isOdd ? 90 : 0),
        );
        if (scheduler.shouldDispatch(time, cap.toDouble())) count++;
      }
      expect(count, cap);
    }
  });

  test('frame scheduling uses elapsed time and drops overdue frames', () {
    final scheduler = PluginCanvasFrameScheduler();

    expect(scheduler.shouldDispatch(Duration.zero, 60), isTrue);
    expect(
      scheduler.shouldDispatch(const Duration(milliseconds: 16), 60),
      isFalse,
    );
    expect(
      scheduler.shouldDispatch(const Duration(milliseconds: 17), 60),
      isTrue,
    );

    expect(scheduler.shouldDispatch(const Duration(seconds: 1), 60), isTrue);
    expect(
      scheduler.shouldDispatch(const Duration(milliseconds: 1016), 60),
      isFalse,
    );
    expect(
      scheduler.shouldDispatch(const Duration(milliseconds: 1017), 60),
      isTrue,
    );

    expect(
      scheduler.shouldDispatch(const Duration(milliseconds: 1017), 500),
      isTrue,
    );
  });
}
