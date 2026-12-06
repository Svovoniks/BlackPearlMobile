import 'package:blackpearl_mobile/connection/remote_link.dart';
import 'package:blackpearl_mobile/debug/titles_preview.dart';
import 'package:blackpearl_mobile/protocol/library.dart';
import 'package:blackpearl_mobile/ui/library_screen.dart';
import 'package:blackpearl_mobile/ui/search_screen.dart';
import 'package:blackpearl_mobile/ui/theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

// With a watched mark, as the app's own: a sheet that offered it on a placeholder would show it.
final _actions = LibraryActions(
  watchHere: (entry, {bool fromStart = false, queue}) async {},
  playOnPc: (entry, {bool fromStart = false, queue}) async => null,
  markWatched: (entry, watched, {String? level, int? season}) async => null,
);

Future<void> _phone(WidgetTester tester, Widget home) async {
  tester.view.physicalSize = const Size(1080, 2340);
  tester.view.devicePixelRatio = 2.75;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(theme: buildTheme(), home: home));
  await tester.pumpAndSettle();
}

List<Map<String, dynamic>> _asked(TitlesStandIn standIn, String type) => [for (final (t, fields) in standIn.asked) if (t == type) fields];

void main() {
  testWidgets("a season lists what's missing, and Acquire picks a title, ticks its best release and downloads it", (tester) async {
    final standIn = TitlesStandIn(delay: Duration.zero);
    await _phone(tester, ShowScreen(link: standIn.link, show: TitlesStandIn.show, season: TitlesStandIn.season, actions: _actions));
    expect(_asked(standIn, 'browse').single['missing'], isTrue, reason: 'a PC that offers missing is asked for placeholders');
    expect(find.text('1 episode missing'), findsOneWidget);
    expect(find.text('Missing · aired Jan 5, 2024'), findsOneWidget);
    expect(find.text('Upcoming · airs Jan 5, 2099'), findsOneWidget);
    expect(find.bySemanticsLabel('Acquire Episode 3 · Dead Air'), findsOneWidget);

    await tester.tap(find.text('Acquire missing'));
    await tester.pumpAndSettle();
    expect(_asked(standIn, 'acquire-options').single, {'id': 'harbor-1', 'level': 'season', 'season': 1});
    expect(find.text('Acquire episodes 3–4'), findsOneWidget);
    expect(find.text('SubsPlease'), findsOneWidget);
    // It searched straight away; several titles could be this show, so they're listed to choose from.
    expect(_asked(standIn, 'acquire-browse').single['action'], 'search');
    expect(find.text('Several titles could be this one. Tap the right one to see its releases.'), findsOneWidget);

    await tester.tap(find.text('Harbor Lights').last);
    await tester.pumpAndSettle();
    final releases = _asked(standIn, 'acquire-browse').last;
    expect(releases['action'], 'releases');
    expect((releases['options'] as Map)['sourceUrl'], 'show-1');
    expect((releases['options'] as Map)['resolution'], 1080);
    // The best release of the episode is ticked, as Select best matches does; the upcoming episode has none yet.
    expect(find.text('Download 1 release'), findsOneWidget);
    await tester.dragUntilVisible(find.textContaining('no matching release yet'), find.byType(ListView).last, const Offset(0, -200));
    expect(find.text('Episode 4 · airs Jan 5, 2099 · no matching release yet.'), findsOneWidget);

    // Another quality's release can be ticked, not downloaded.
    await tester.tap(find.textContaining('(720p)'));
    await tester.pump();
    expect(find.textContaining('Only releases of a requested episode'), findsOneWidget);
    await tester.tap(find.textContaining('(720p)'));
    await tester.pump();

    await tester.tap(find.text('Download 1 release'));
    await tester.pumpAndSettle();
    final start = _asked(standIn, 'acquire-start').single;
    expect(start['plugin'], 'subsplease');
    expect(start['selected'], ['e3-1080']);
    expect(start['remember'], isTrue);
    expect(find.text('Acquire episodes 3–4'), findsNothing, reason: 'the sheet closes once the PC handed it over');
    expect(find.text('Sent Harbor Lights S01E03 to qBittorrent'), findsOneWidget);
  });

  testWidgets('a film with no file says so on its sheet, which offers Acquire', (tester) async {
    final standIn = TitlesStandIn(delay: Duration.zero);
    const film = LibraryEntry(id: 'quiet', title: 'The Long Quiet', caption: 'Movie · 2024 · Missing', level: 'movie', placeholder: true, airDate: '2024-03-01');
    await _phone(tester, Builder(builder: (context) => Scaffold(body: Center(child: TextButton(onPressed: () => showTitleSheet(context, link: standIn.link, entry: film, actions: _actions), child: const Text('open'))))));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.text('Not on the PC yet · Missing · out since Mar 1, 2024'), findsOneWidget);
    expect(find.text('Play on phone'), findsNothing);
    expect(find.text('Mark as watched'), findsNothing, reason: 'a missing film has nothing to have watched');
    await tester.tap(find.text('Acquire'));
    await tester.pumpAndSettle();
    expect(_asked(standIn, 'acquire-options').single, {'id': 'quiet', 'level': 'movie', 'season': null});
    expect(find.text('Acquire The Long Quiet'), findsOneWidget);
  });

  testWidgets('Search opens on the library, and Add titles finds a show and adds it', (tester) async {
    final standIn = TitlesStandIn(delay: Duration.zero);
    await _phone(tester, Scaffold(body: SearchScreen(link: standIn.link, actions: _actions)));
    expect(find.text('Library'), findsOneWidget);
    expect(find.text('Add titles'), findsOneWidget);
    expect(find.text('Search the library'), findsOneWidget);

    await tester.tap(find.text('Add titles'));
    await tester.pumpAndSettle();
    expect(find.text('Add a title'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'harbor');
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pumpAndSettle();
    expect(_asked(standIn, 'title-search').single, {'query': 'harbor'});
    expect(_asked(standIn, 'browse'), isEmpty, reason: "Add titles doesn't search the library");
    expect(find.text('In library'), findsOneWidget);
    expect(find.text('Add'), findsNWidgets(3));

    await tester.tap(find.text('Add').first);
    await tester.pumpAndSettle();
    expect(_asked(standIn, 'title-details').single, {'key': 'tmdb:tv:600'});
    expect(find.text('8 episodes will show as Missing, 6 as Upcoming.'), findsOneWidget);
    // Specials aren't tracked until chosen, as on the PC.
    await tester.tap(find.text('Season 2'));
    await tester.pump();
    expect(find.text('8 episodes will show as Missing.'), findsOneWidget);
    await tester.ensureVisible(find.text('Through season 1'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Through season 1'));
    await tester.pump();
    await tester.tap(find.text('Add to library'));
    await tester.pumpAndSettle();
    final add = _asked(standIn, 'title-add').single;
    expect(add, {'key': 'tmdb:tv:600', 'kind': 'Show', 'seasons': [1], 'addNewSeasons': true, 'watchedThrough': 1});
    // The show opens, its seasons listed with the placeholders.
    expect(find.byType(ShowScreen), findsOneWidget);
    expect(find.text('Added Harbor Lights to the library on Living room PC.'), findsOneWidget);
  });

  testWidgets("a PC without Add titles keeps Search as it was", (tester) async {
    final standIn = TitlesStandIn(delay: Duration.zero);
    standIn.link.offered = const {'library', 'watch'};
    await _phone(tester, Scaffold(body: SearchScreen(link: standIn.link, actions: _actions)));
    expect(find.text('Add titles'), findsNothing);
    await tester.enterText(find.byType(TextField), 'harbor');
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(_asked(standIn, 'browse').single.containsKey('missing'), isFalse, reason: "a PC that doesn't offer missing isn't asked for it");
  });

  test('requests without missing stay as they were', () {
    expect(const BrowseRequest(query: 'x').toJson().containsKey('missing'), isFalse);
    expect(const BrowseRequest(query: 'x').withMissing(true).toJson()['missing'], isTrue);
    expect(const LinkStatus(LinkPhase.connected).isConnected, isTrue);
  });
}
