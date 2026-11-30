import 'package:blackpearl_mobile/connection/remote_link.dart';
import 'package:blackpearl_mobile/debug/preview.dart';
import 'package:blackpearl_mobile/playback/phone_playback.dart';
import 'package:blackpearl_mobile/protocol/library.dart';
import 'package:blackpearl_mobile/protocol/remote_state.dart';
import 'package:blackpearl_mobile/ui/player_options.dart';
import 'package:blackpearl_mobile/ui/queue_widgets.dart';
import 'package:blackpearl_mobile/ui/theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  // A show of 90 episodes, as the PC sends it: pages of 40, each a moment after it is asked for.
  FakeRemoteLink show({RemoteState? state}) {
    final link = FakeRemoteLink(pcName: 'Den', status: const LinkStatus(LinkPhase.connected), state: state)..offered = const {'library', 'watch', 'queues'};
    link.answer = (type, fields) async {
      await Future<void>.delayed(const Duration(milliseconds: 80));
      if (type == 'queues') return {'type': 'queues', 'queues': <Object>[]};
      final page = fields['page'] as int;
      return {
        'type': 'page',
        'total': 90,
        'page': page,
        'pageSize': 40,
        'location': 'Long Show',
        'entries': [
          for (var i = page * 40; i < 90 && i < page * 40 + 40; i++)
            {'id': 'e$i', 'title': 'Episode $i', 'level': 'episode', 'playable': true, 'index': i},
        ],
      };
    };
    return link;
  }

  Future<PhonePlayback> openList(WidgetTester tester, FakeRemoteLink link, {double height = 320}) async {
    final playback = PhonePlayback(link: link, createPlayer: () => throw StateError('no player'))
      ..debugShow(null, const StreamInfo(id: 'e85', title: 'Episode 85', hls: false));
    await tester.pumpWidget(MaterialApp(
      theme: buildTheme(),
      home: Scaffold(
        body: Align(
          alignment: Alignment.topCenter,
          child: SizedBox(height: height, child: UpNextList(playback: playback)),
        ),
      ),
    ));
    return playback;
  }

  ScrollPosition listPosition(WidgetTester tester) =>
      tester.state<ScrollableState>(find.descendant(of: find.byType(ListView), matching: find.byType(Scrollable))).position;

  bool shown(WidgetTester tester, String text) {
    final finder = find.text(text);
    if (finder.evaluate().isEmpty) return false;
    final list = tester.getRect(find.byType(ListView));
    final row = tester.getRect(finder);
    return row.top >= list.top && row.bottom <= list.bottom;
  }

  testWidgets('opens at the playing episode of a long show, past its first page', (tester) async {
    final link = show();
    await openList(tester, link);
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    await tester.pumpAndSettle();
    expect(shown(tester, 'Episode 85'), isTrue);
  });

  testWidgets("the Remote's Up next opens at what the PC plays in a long show, and follows it on", (tester) async {
    final link = show(state: const RemoteState(media: true, title: 'Episode 85', durationMs: 1000, mediaId: 'e85'));
    await tester.pumpWidget(MaterialApp(
      theme: buildTheme(),
      home: Builder(
        builder: (context) => Scaffold(
          body: TextButton(onPressed: () => showRemoteUpNext(context, link: link, mediaId: 'e85', queue: null), child: const Text('open')),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    await tester.pumpAndSettle();
    expect(shown(tester, 'Episode 85'), isTrue);
    final opened = listPosition(tester).pixels;
    link.setState(const RemoteState(media: true, title: 'Episode 89', durationMs: 1000, mediaId: 'e89'));
    await tester.pumpAndSettle();
    expect(shown(tester, 'Episode 89'), isTrue);
    expect(listPosition(tester).pixels, greaterThan(opened));
  });

  testWidgets('shows the list already at the playing episode, without scrolling to it', (tester) async {
    await openList(tester, show());
    // Until the whole list is there it waits, rather than show the first page and move away from it.
    var first = -1.0;
    for (var i = 0; i < 200 && first < 0; i++) {
      await tester.pump(const Duration(milliseconds: 16));
      if (find.byType(QueueEntryRow).evaluate().isNotEmpty) first = listPosition(tester).pixels;
    }
    expect(first, greaterThan(0));
    expect(shown(tester, 'Episode 85'), isTrue);
    await tester.pumpAndSettle();
    expect(listPosition(tester).pixels, first);
  });
}
