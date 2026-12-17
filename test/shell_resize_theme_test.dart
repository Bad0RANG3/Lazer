import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lazer_nextgen/data/catalog.dart';
import 'package:lazer_nextgen/state/app_state.dart';
import 'package:lazer_nextgen/state/ui_preferences.dart';
import 'package:lazer_nextgen/theme/apple_design.dart';
import 'package:lazer_nextgen/ui/shell.dart';
import 'package:lazer_nextgen/widgets/ui_scaling.dart';

class _ResizeState extends AppState {
  @override
  Future<SearchResults> search(String query) async => SearchResults.empty;
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('window resize reuses the shell theme', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1000, 800);
    addTearDown(tester.view.reset);
    final state = _ResizeState()..layoutStyle = AppLayoutStyle.desktop;
    addTearDown(state.dispose);

    await tester.pumpWidget(
      MaterialApp(
        showSemanticsDebugger: false,
        theme: buildAppleTheme(),
        home: UiScaling(
          state: state,
          child: AppShell(state: state),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final before = tester
        .widgetList<Theme>(find.byType(Theme))
        .map((theme) => theme.data)
        .toList();
    final beforeTile = tester.getSize(
      find.byKey(const ValueKey('player-now-playing-tile')),
    );

    tester.view.physicalSize = const Size(1016, 800);
    await tester.pump();

    final after = tester
        .widgetList<Theme>(find.byType(Theme))
        .map((theme) => theme.data)
        .toList();
    expect(after.length, before.length);
    for (var i = 0; i < before.length; i++) {
      expect(identical(after[i], before[i]), isTrue);
    }
    expect(beforeTile.width, 250);
    expect(
      tester.getSize(find.byKey(const ValueKey('player-now-playing-tile'))).width,
      254,
    );
    expect(await tester.pumpAndSettle(), 1);
  });
}
