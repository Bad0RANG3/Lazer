import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/data/catalog.dart';
import 'package:lazer_nextgen/data/models.dart';
import 'package:lazer_nextgen/local/local_library.dart';
import 'package:lazer_nextgen/state/app_state.dart';
import 'package:lazer_nextgen/state/playback_queue_store.dart';
import 'package:lazer_nextgen/state/ui_preferences.dart';
import 'package:lazer_nextgen/theme/apple_design.dart';
import 'package:lazer_nextgen/ui/playlist_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _playlist = Playlist(
  id: 'locator-playlist',
  name: 'Locator playlist',
  trackIds: [],
  coverSeed: 1,
);

List<Track> _tracks() => List<Track>.generate(
  80,
  (index) => Track(
    id: 'locator-$index',
    title: 'Track $index',
    artist: 'Artist',
    album: 'Album',
    duration: const Duration(minutes: 3),
    coverSeed: index,
  ),
);

class _Catalog extends Catalog {
  _Catalog(this.tracks);

  final List<Track> tracks;

  @override
  Future<List<Track>?> cachedPlaylistTracks(String playlistId) async => null;

  @override
  Stream<List<Track>> playlistTrackPages(String playlistId) =>
      Stream.value(tracks);
}

class _Playback extends AppState {
  _Playback(this._source)
    : super(
        catalog: _Catalog(_source),
        localLibrary: LocalLibrary(),
        queueStore: PlaybackQueueStore(
          read: () async => null,
          write: (_) async {},
        ),
      );

  final List<Track> _source;
  int _index = -1;

  @override
  List<Track> get queue => _index < 0 ? const [] : _source;

  @override
  int get queueIndex => _index;

  @override
  int get queueRevision => _index;

  @override
  Track? get current => _index < 0 ? null : _source[_index];

  @override
  bool get playing => false;

  @override
  bool get audioReady => current != null;

  @override
  void playQueue(List<Track> tracks, {int startIndex = 0}) {
    change(startIndex);
  }

  @override
  void playTrackAt(int index) => change(index);

  void change(int index) {
    _index = index;
    notifyListeners();
  }
}

Widget _host(
  AppState state, {
  double bottomPadding = 0,
  double rightPadding = 0,
}) => MaterialApp(
  showSemanticsDebugger: false,
  theme: buildAppleTheme(),
  builder: (BuildContext context, Widget? child) => MediaQuery(
    data: MediaQuery.of(context).copyWith(
      padding: EdgeInsets.only(bottom: bottomPadding, right: rightPadding),
    ),
    child: child!,
  ),
  home: Scaffold(
    body: AppPlaylistPage(state: state, playlist: _playlist, embedded: true),
  ),
);

void _setWindow(WidgetTester tester, Size size) {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  for (final width in <double>[1706, 1280, 1000, 720]) {
    testWidgets(
      'at ${width.toInt()} px the desktop locator uses the right gutter, not the rows',
      (WidgetTester tester) async {
        _setWindow(tester, Size(width, 900));
        final state = _Playback(_tracks());
        addTearDown(state.dispose);
        await tester.pumpWidget(_host(state));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('playlist-locate')), findsNothing);

        state.change(60);
        await tester.pump();
        await tester.pumpAndSettle();

        final scroll = tester.getRect(find.byType(CustomScrollView));
        final locate = tester.getRect(
          find.byKey(const ValueKey('playlist-locate')),
        );
        expect(scroll.width, lessThanOrEqualTo(1100));
        expect(
          locate.left,
          greaterThanOrEqualTo(scroll.right),
          reason: 'the button never overlays track titles or durations',
        );
        expect(locate.width, 48);
        expect(locate.height, 48);
        expect(locate.right, closeTo(width - 12, .001));
        expect(locate.bottom, closeTo(900 - 18, .001));
        if (width == 1706) {
          // The full reading column survives in the desktop gutter.
          expect(scroll.width, 1100);
          expect(locate.left, greaterThan(scroll.right + 100));
        }
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets(
    'on a phone the locator is a larger floating button above the bottom bar',
    (WidgetTester tester) async {
      _setWindow(tester, const Size(390, 844));
      const bottomBar = 76.0;
      final state = _Playback(_tracks());
      addTearDown(state.dispose);
      await tester.pumpWidget(_host(state, bottomPadding: bottomBar));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('playlist-locate')), findsNothing);

      state.change(60);
      await tester.pump();
      await tester.pumpAndSettle();

      final scroll = tester.getRect(find.byType(CustomScrollView));
      final locateFinder = find.byKey(const ValueKey('playlist-locate'));
      final locate = tester.getRect(locateFinder);
      expect(scroll.width, 390);
      expect(locate.width, 56);
      expect(locate.height, 56);
      expect(locate.right, closeTo(390 - 16, .001));
      expect(
        locate.bottom,
        closeTo(844 - bottomBar - 16, .001),
        reason:
            'the button stays above the bottom navigation and gesture inset',
      );
      expect(locate.left, lessThan(scroll.right));

      await tester.tap(locateFinder);
      await tester.pumpAndSettle();
      expect(find.text('Track 60'), findsOneWidget);
      expect(find.byKey(const ValueKey('playlist-locate')), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'a phone keeps the touch locator in landscape instead of squeezing in a desktop lane',
    (WidgetTester tester) async {
      _setWindow(tester, const Size(844, 390));
      final state = _Playback(_tracks())..layoutStyle = AppLayoutStyle.phone;
      addTearDown(state.dispose);
      const cameraCutout = 44.0;
      await tester.pumpWidget(_host(state, rightPadding: cameraCutout));
      await tester.pumpAndSettle();

      state.change(60);
      await tester.pump();
      await tester.pumpAndSettle();

      final scroll = tester.getRect(find.byType(CustomScrollView));
      final locate = tester.getRect(
        find.byKey(const ValueKey('playlist-locate')),
      );
      expect(scroll.width, 844);
      expect(locate.width, 56);
      expect(locate.height, 56);
      expect(locate.right, closeTo(844 - cameraCutout - 16, .001));
      expect(locate.bottom, closeTo(390 - 16, .001));
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
