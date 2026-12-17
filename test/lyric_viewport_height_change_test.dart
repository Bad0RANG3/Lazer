import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lazer_nextgen/data/models.dart';
import 'package:lazer_nextgen/lyrics/lyric_document.dart';
import 'package:lazer_nextgen/lyrics/spring.dart';
import 'package:lazer_nextgen/lyrics/viewport.dart';
import 'package:lazer_nextgen/state/app_state.dart';
import 'package:lazer_nextgen/theme/apple_design.dart';

List<LyricLine> _document() => [
  for (var index = 0; index < 40; index++)
    LyricLine(Duration(seconds: index * 4), 'Line $index'),
];

class _PlaybackState extends AppState {
  _PlaybackState() {
    lyrics = _document();
  }

  final lane = ChangeNotifier();
  String trackId = 'height-shift';

  @override
  Listenable get all => lane;

  @override
  Track get current => Track(
    id: trackId,
    title: 'Fixture',
    artist: 'Artist',
    album: 'Album',
    duration: const Duration(minutes: 4),
    coverSeed: 1,
  );

  @override
  bool get playing => false;

  @override
  Duration get position => Duration.zero;

  @override
  Duration get precisePosition => Duration.zero;

  @override
  void dispose() {
    lane.dispose();
    super.dispose();
  }
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('shifting a spring translates settled and moving trajectories', () {
    final moving = LyricSpring(10)
      ..setTarget(110)
      ..update(0.06);
    final reference = LyricSpring(10)
      ..setTarget(110)
      ..update(0.06);
    final valueBefore = moving.value;
    final targetBefore = moving.target;

    moving.shiftBy(28);
    expect(moving.value, closeTo(valueBefore + 28, 1e-9));
    expect(moving.target, closeTo(targetBefore + 28, 1e-9));
    moving.update(0.04);
    reference.update(0.04);
    expect(moving.value, closeTo(reference.value + 28, 1e-9));

    final settled = LyricSpring(42)..shiftBy(-12);
    expect(settled.value, 30);
    expect(settled.target, 30);
    expect(settled.arrived, isTrue);
    final restarted = LyricSpring(30)..setTarget(60);
    settled
      ..setTarget(60)
      ..update(0.1);
    restarted.update(0.1);
    expect(settled.value, closeTo(restarted.value, 1e-9));
    expect(settled.value, greaterThan(30));
  });

  testWidgets(
    'height-only changes move lyric rows without restarting springs',
    (tester) async {
      tester.view.physicalSize = const Size(800, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final state = _PlaybackState();
      addTearDown(state.dispose);
      var height = 420.0;
      late StateSetter setHost;

      await tester.pumpWidget(
        MaterialApp(
          showSemanticsDebugger: false,
          theme: buildAppleTheme(),
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                setHost = setState;
                return Align(
                  alignment: Alignment.topLeft,
                  child: SizedBox(
                    width: 390,
                    height: height,
                    child: LyricViewport(state: state),
                  ),
                );
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.binding.hasScheduledFrame, isFalse);
      final beforeExpand = tester.getTopLeft(find.text('Line 0'));

      height += 80;
      setHost(() {});
      await tester.pump();
      final afterExpand = tester.getTopLeft(find.text('Line 0'));
      expect(afterExpand.dy - beforeExpand.dy, closeTo(80 * 0.35, 0.01));
      expect(
        tester.binding.hasScheduledFrame,
        isFalse,
        reason: 'A height-only reveal must not leave a position ticker running',
      );

      height -= 120;
      setHost(() {});
      await tester.pump();
      final afterShrink = tester.getTopLeft(find.text('Line 0'));
      expect(afterShrink.dy - afterExpand.dy, closeTo(-120 * 0.35, 0.01));
      expect(tester.binding.hasScheduledFrame, isFalse);

      // A continuous reveal is the common path when the controls fade away.
      // Every layout tick is just a translation of the current trajectory.
      for (var tick = 1; tick <= 12; tick++) {
        height += 6;
        setHost(() {});
        await tester.pump(const Duration(milliseconds: 16));
        final row = tester.getTopLeft(find.text('Line 0'));
        expect(row.dy - afterShrink.dy, closeTo(tick * 6 * 0.35, 0.01));
        expect(tester.binding.hasScheduledFrame, isFalse);
      }
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
