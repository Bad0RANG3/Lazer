import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/data/catalog.dart';
import 'package:lazer_nextgen/local/local_music_page.dart';
import 'package:lazer_nextgen/state/app_state.dart';
import 'package:lazer_nextgen/theme/apple_design.dart';
import 'package:lazer_nextgen/ui/library_page.dart';
import 'package:lazer_nextgen/widgets/apple_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/music_gateway.dart';

Widget _host(Widget child) => MaterialApp(
  showSemanticsDebugger: false,
  theme: buildAppleTheme().copyWith(platform: TargetPlatform.windows),
  builder: (context, child) => MediaQuery(
    data: MediaQuery.of(context).copyWith(disableAnimations: true),
    child: child!,
  ),
  home: Scaffold(body: child),
);

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('library entry columns end on the same line', (tester) async {
    final state = AppState(catalog: Catalog(gateway: TestMusicGateway()));
    addTearDown(state.dispose);

    for (final width in <double>[990, 1010, 1180]) {
      tester.view.physicalSize = Size(width, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        _host(
          SizedBox(
            width: width,
            child: AppLibraryPage(
              state: state,
              onOpenPlaylist: (_) {},
              onOpenLocalMusic: () {},
              onOpenSavedAlbums: () {},
            ),
          ),
        ),
      );
      await tester.pump();

      final left = tester.getRect(find.byType(LocalMusicCard));
      final right = tester.getRect(
        find
            .ancestor(
              of: find.byKey(const ValueKey<String>('open-network-sources')),
              matching: find.byType(AppleGroupedCard),
            )
            .first,
      );
      expect(left.top, closeTo(right.top, .01), reason: 'at $width');
      expect(left.bottom, closeTo(right.bottom, .01), reason: 'at $width');
      expect(tester.takeException(), isNull, reason: 'at $width');

      await tester.pumpWidget(const SizedBox.shrink());
    }
  });
}
