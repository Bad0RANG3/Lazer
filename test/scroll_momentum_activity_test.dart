import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/widgets/app_scroll_behavior.dart';

void main() {
  testWidgets(
    'wheel momentum keeps one scroll activity across sub-frame ticks',
    (tester) async {
      final controller = ScrollController();
      addTearDown(controller.dispose);
      final notifications = <ScrollNotification>[];
      await tester.pumpWidget(
        MaterialApp(
          showSemanticsDebugger: false,
          theme: ThemeData(platform: TargetPlatform.windows),
          scrollBehavior: const AppScrollBehavior(),
          home: NotificationListener<ScrollNotification>(
            onNotification: (notification) {
              notifications.add(notification);
              return false;
            },
            child: ListView.builder(
              controller: controller,
              itemExtent: 50,
              itemCount: 200,
              itemBuilder: (_, index) => Text('Row $index'),
            ),
          ),
        ),
      );
      await tester.sendEventToBinding(
        const PointerScrollEvent(
          position: Offset(200, 200),
          scrollDelta: Offset(0, 120),
        ),
      );
      await tester.pump();
      // Scrollable's synchronous probe is followed by one rollback inside our
      // activity: two updates, never an extra idle/end cycle from jumpTo.
      expect(notifications.whereType<ScrollStartNotification>(), hasLength(2));
      expect(notifications.whereType<ScrollUpdateNotification>(), hasLength(2));
      expect(notifications.whereType<ScrollEndNotification>(), hasLength(1));
      notifications.clear();
      final distances = <double>[];
      var previous = controller.offset;
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(microseconds: 4000));
        distances.add(controller.offset - previous);
        previous = controller.offset;
      }
      // Four milliseconds is 250 Hz, faster than any common desktop display.
      // Each requested frame moves the viewport, without a 60/120 Hz gate.
      expect(distances, hasLength(30));
      expect(distances.every((distance) => distance > 0), isTrue);
      expect(distances.last, lessThan(distances.first));
      // Momentum is one gesture: start and end are not replayed on every frame.
      expect(notifications.whereType<ScrollStartNotification>(), isEmpty);
      expect(
        notifications.whereType<ScrollUpdateNotification>(),
        hasLength(30),
      );
      expect(notifications.whereType<ScrollEndNotification>(), isEmpty);

      var frames = 0;
      while (notifications.whereType<ScrollEndNotification>().isEmpty &&
          frames < 30) {
        await tester.pump(const Duration(milliseconds: 100));
        frames++;
      }
      expect(notifications.whereType<ScrollEndNotification>(), hasLength(1));
      expect(notifications.whereType<ScrollStartNotification>(), isEmpty);
      expect(controller.position.isScrollingNotifier.value, isFalse);
      final resting = controller.offset;
      await tester.pump(const Duration(milliseconds: 100));
      expect(controller.offset, resting);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('a wheel impulse while coasting keeps a single activity', (
    tester,
  ) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    final notifications = <ScrollNotification>[];
    await tester.pumpWidget(
      MaterialApp(
        showSemanticsDebugger: false,
        theme: ThemeData(platform: TargetPlatform.windows),
        scrollBehavior: const AppScrollBehavior(),
        home: NotificationListener<ScrollNotification>(
          onNotification: (notification) {
            notifications.add(notification);
            return false;
          },
          child: ListView.builder(
            controller: controller,
            itemExtent: 50,
            itemCount: 200,
            itemBuilder: (_, index) => Text('Row $index'),
          ),
        ),
      ),
    );
    const event = PointerScrollEvent(
      position: Offset(200, 200),
      scrollDelta: Offset(0, 120),
    );
    await tester.sendEventToBinding(event);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    final before = controller.offset;
    await tester.sendEventToBinding(event);
    await tester.pump();
    notifications.clear();
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 16));
    expect(controller.offset, greaterThan(before));
    expect(notifications.whereType<ScrollStartNotification>(), isEmpty);
    expect(notifications.whereType<ScrollEndNotification>(), isEmpty);
    expect(notifications.whereType<ScrollUpdateNotification>(), hasLength(2));

    var frames = 0;
    while (notifications.whereType<ScrollEndNotification>().isEmpty &&
        frames < 30) {
      await tester.pump(const Duration(milliseconds: 100));
      frames++;
    }
    expect(notifications.whereType<ScrollEndNotification>(), hasLength(1));
    expect(notifications.whereType<ScrollStartNotification>(), isEmpty);
    expect(controller.position.isScrollingNotifier.value, isFalse);
    final resting = controller.offset;
    await tester.pump(const Duration(milliseconds: 100));
    expect(controller.offset, resting);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
