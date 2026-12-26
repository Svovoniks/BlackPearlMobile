import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:blackpearl_mobile/connection/remote_link.dart';
import 'package:blackpearl_mobile/connection/tv_controller.dart';
import 'package:blackpearl_mobile/debug/preview.dart';
import 'package:blackpearl_mobile/protocol/library.dart' show QueueRef;
import 'package:blackpearl_mobile/ui/theme.dart';
import 'package:blackpearl_mobile/ui/tv_remote.dart';
import 'package:flutter/services.dart' show FontLoader;
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  late FakeRemoteLink link;
  late TvController tv;
  final target = <String, dynamic>{
    'id': 'tv1',
    'name': 'Living room TV',
    'session': 'active',
    'state': {
      'id': 'item',
      'title': 'Tidal light',
      'playing': true,
      'position': 30000,
      'duration': 85000,
      'loop': 0,
      'audio': [
        {'id': 1, 'name': 'English'},
      ],
    },
  };
  setUp(() {
    link = FakeRemoteLink(pcName: 'Studio', status: const LinkStatus(LinkPhase.connected))
      ..offered = {'tv-targets-v1'}
      ..answer = (type, fields) async => type == 'tv-targets'
          ? {
              'targets': [target],
            }
          : {'target': 'active'};
    tv = link.tv;
  });
  tearDown(() => link.dispose());

  test('TV code accepts the app URI and manual groups, rejects a phone invitation', () {
    const code = '1234567890abcdef1234567890abcdef';
    expect(TvController.codeFrom('blackpearl://tv?v=1&code=$code'), code);
    expect(TvController.codeFrom('12345678-90abcdef 1234567890ABCDEF'), code);
    expect(TvController.codeFrom('blackpearl://pair?v=1&code=$code'), isNull);
    expect(TvController.codeFrom('blackpearl://tv?v=2&code=$code'), isNull);
    expect(TvController.codeFrom('abcd'), isNull);
  });

  test('normal TV playback lets the PC resume and start over explicitly selects zero', () async {
    await tv.refresh();
    tv.choose(tv.targets.single);
    const queue = QueueRef(id: 'evening', name: 'Evening', index: 3);
    await tv.playTitle('video', queue: queue);
    await tv.playTitle('video', fromStart: true);
    final plays = link.asked.where((r) => r.$1 == 'tv-command').map((r) => r.$2['value']);
    expect(plays, [
      {
        'id': 'video',
        'queue': {'id': 'evening', 'index': 3},
      },
      {'id': 'video', 'positionMs': 0},
    ]);
  });

  test('TV pauses, autoplay and stops refresh lists while position ticks do not', () async {
    await tv.refresh();
    tv.choose(tv.targets.single);
    Future<void> update(String? id, bool playing, int position) async {
      link.answer = (_, _) async => {
        'targets': [
          {
            ...target,
            'state': {'id': id, 'playing': playing, 'position': position},
          },
        ],
      };
      await tv.refresh();
    }

    await update('item', true, 32000);
    expect(tv.libraryChanges.value, 0);
    await update('item', false, 34000);
    expect(tv.libraryChanges.value, 1);
    await update('item', true, 36000);
    await update('next', true, 0);
    expect(tv.libraryChanges.value, 2);
    await update(null, false, 0);
    expect(tv.libraryChanges.value, 3);
  });

  testWidgets('only one handoff is requested while the TV starts playing', (tester) async {
    await tv.refresh();
    tv.choose(tv.targets.single);
    var sent = 0;
    final started = Completer<void>();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TvRemote(
            tv: tv,
            openLibrary: () {},
            handoff: () {
              sent++;
              return started.future;
            },
          ),
        ),
      ),
    );
    await tester.tap(find.text('Continue on TV'));
    await tester.pump();
    await tester.tap(find.text('Starting on TV…'));
    expect(sent, 1);
    started.complete();
    await tester.pumpAndSettle();
    expect(find.text('Continue on TV'), findsOneWidget);
    tv.choose(null);
  });

  test('commands address a specific session and reject late replies', () async {
    await tv.refresh();
    expect(tv.supported, isTrue);
    tv.choose(tv.targets.single);
    final reply = Completer<TvData>();
    link.answer = (_, _) => reply.future;
    final request = tv.command('seek', 1500);
    expect(link.asked.last.$1, 'tv-command');
    expect(link.asked.last.$2, {'id': 'tv1', 'session': 'active', 'action': 'seek', 'value': 1500});
    tv.choose(null);
    reply.complete({'target': 'active'});
    await expectLater(request, throwsA(isA<RemoteRequestException>()));
    expect(link.sent, isEmpty);
  });

  test('disconnection prevents commands, never falls back to the PC', () async {
    await tv.refresh();
    tv.choose(tv.targets.single);
    link.status = const LinkStatus(LinkPhase.failed);
    await tv.refresh();
    expect(tv.online, isFalse);
    await expectLater(tv.command('toggle'), throwsA(isA<RemoteRequestException>()));
    expect(link.asked.length, 1);
    expect(link.sent, isEmpty);
  });

  testWidgets('small phone remote sends pause, D-pad and audio and reflects going offline', (tester) async {
    tester.view.physicalSize = const Size(320, 680);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tv.refresh();
    tv.choose(tv.targets.single);
    final fonts = Platform.environment['TV_TEST_FONTS'];
    if (fonts != null) {
      await tester.runAsync(() async {
        for (final font in {
          'Roboto': '$fonts/Roboto-Regular.ttf',
          'MaterialIcons': '$fonts/MaterialIcons-Regular.otf',
          'SourceSerif4': 'assets/fonts/SourceSerif4.ttf',
        }.entries) {
          final loader = FontLoader(font.key)..addFont(File(font.value).readAsBytes().then((bytes) => bytes.buffer.asByteData()));
          await loader.load();
        }
      });
    }
    final key = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: key,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: buildTheme(),
          home: Scaffold(
            body: TvRemote(tv: tv, openLibrary: () {}),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Tidal light'), findsOneWidget);
    final capture = Platform.environment['TV_REMOTE_CAPTURE'];
    if (capture != null) {
      final box = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      await tester.runAsync(() async {
        final image = await box.toImage();
        final data = await image.toByteData(format: ui.ImageByteFormat.png);
        File(capture).writeAsBytesSync(data!.buffer.asUint8List());
        image.dispose();
      });
    }
    await tester.tap(find.byTooltip('Pause'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Audio'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('English'));
    await tester.pumpAndSettle();
    expect(link.asked.where((a) => a.$1 == 'tv-command').map((a) => (a.$2['action'], a.$2['value'])), [
      ('toggle', null),
      ('key', 'OK'),
      ('audio', 1),
    ]);
    link.status = const LinkStatus(LinkPhase.failed);
    await tv.refresh();
    await tester.pump();
    expect(find.text('Try again'), findsOneWidget);
    tv.choose(null);
  });
}
