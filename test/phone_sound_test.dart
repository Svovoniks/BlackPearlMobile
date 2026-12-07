import 'dart:async';
import 'dart:math';

import 'package:blackpearl_mobile/connection/remote_link.dart';
import 'package:blackpearl_mobile/connection/transport.dart';
import 'package:blackpearl_mobile/debug/preview.dart';
import 'package:blackpearl_mobile/playback/media_proxy.dart';
import 'package:blackpearl_mobile/playback/phone_audio.dart';
import 'package:blackpearl_mobile/playback/phone_sound.dart';
import 'package:blackpearl_mobile/protocol/library.dart';
import 'package:blackpearl_mobile/protocol/remote_state.dart';
import 'package:blackpearl_mobile/storage/app_settings.dart';
import 'package:blackpearl_mobile/ui/remote_screen.dart';
import 'package:blackpearl_mobile/ui/theme.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';

ClockSample sample(int sent, int received, int position, {bool playing = true, String source = 'film'}) =>
    ClockSample(sentMs: sent, receivedMs: received, positionMs: position, playing: playing, source: source);

void main() {
  group('the PC clock', () {
    test('follows the answer with the shortest round trip', () {
      final clock = SoundClock();
      // The PC was at 10,000 ms halfway through each round trip.
      clock.add(sample(0, 200, 10100));
      clock.add(sample(1000, 1020, 11010));
      clock.add(sample(2000, 2300, 12150));
      expect(clock.positionAt(3000), 13000);
      expect(clock.playing, isTrue);
    });

    test('starts over when the PC seeks, pauses or plays another video', () {
      final clock = SoundClock();
      clock.add(sample(0, 20, 5010));
      clock.add(sample(1000, 1300, 60000));
      expect(clock.positionAt(2300), 61150, reason: 'a seek replaces even a better answer from before it');
      clock.add(sample(3000, 3010, 61500, playing: false));
      expect(clock.positionAt(9000), 61500, reason: 'paused, the position stays');
      clock.add(sample(10000, 10010, 0, source: 'next'));
      expect(clock.source, 'next');
      expect(clock.positionAt(10010), 5);
    });

    test('an answer slower than the best one but in line with it is kept, not taken for a seek', () {
      final clock = SoundClock();
      clock.add(sample(0, 10, 1005));
      clock.add(sample(1000, 1400, 2200));
      expect(clock.positionAt(2000), 3000);
    });
  });

  group('the PC moving elsewhere', () {
    test('counts seeks of more than a second and other videos, not small corrections or a pause', () {
      final clock = SoundClock();
      clock.add(sample(0, 20, 5010));
      clock.add(sample(1000, 1020, 6200));
      expect(clock.jumps, 0, reason: 'a better guess at the same place is no seek');
      clock.add(sample(2000, 2020, 60000));
      expect(clock.jumps, 1);
      clock.add(sample(3000, 3020, 61000, playing: false));
      expect(clock.jumps, 1, reason: 'pausing where it is goes nowhere');
      clock.add(sample(4000, 4020, 0, source: 'next'));
      expect(clock.jumps, 2);
    });
  });

  group('after a seek', () {
    test('a seek stays within the sound the player has only between where it last went and what it read ahead', () {
      expect(PhoneSound.soundAlreadyRead(targetMs: 12000, leadMs: 200, cachedFromMs: 10000, bufferedToMs: 40000), isTrue);
      expect(PhoneSound.soundAlreadyRead(targetMs: 9000, leadMs: 200, cachedFromMs: 10000, bufferedToMs: 40000), isFalse);
      expect(PhoneSound.soundAlreadyRead(targetMs: 39500, leadMs: 200, cachedFromMs: 10000, bufferedToMs: 40000), isFalse);
      expect(PhoneSound.soundAlreadyRead(targetMs: 12000, leadMs: 200, cachedFromMs: 10000, bufferedToMs: 0), isFalse);
    });

    test('ahead of the picture, it waits rather than go back for sound it would have to get again, when that is quicker', () {
      // Landed 900 ms past the picture after a seek that took 1.6 s to play.
      expect(PhoneSound.waitsForPicture(errorMs: 900, targetMs: 100000, cachedFromMs: 100900, refetchMs: 1600), isTrue);
      expect(PhoneSound.waitsForPicture(errorMs: 5000, targetMs: 100000, cachedFromMs: 105000, refetchMs: 1600), isFalse);
      expect(
        PhoneSound.waitsForPicture(errorMs: 900, targetMs: 100000, cachedFromMs: 90000, refetchMs: 1600),
        isFalse,
        reason: 'sound it has is a seek away',
      );
      expect(PhoneSound.waitsForPicture(errorMs: -900, targetMs: 100000, cachedFromMs: 100900, refetchMs: 1600), isFalse);
    });

    // The PC is at [pcMs] when the test starts and plays on (until the phone sends it `pause`, which takes [oneWayMs]
    // to arrive, as each clock question and answer does); the sound of each new place takes [fetchMs] to arrive.
    ({PhoneSound sound, _SoundPlayer player, _Pc link, void Function(int ms) seekPc, int Function() pcAt}) start(
      FakeAsync async, {
      required int pcMs,
      required int fetchMs,
      int oneWayMs = 0,
    }) {
      int now() => async.elapsed.inMilliseconds;
      var pcFrom = pcMs, pcSince = 0, pcPlaying = true;
      int pcAt() => pcPlaying ? pcFrom + now() - pcSince : pcFrom;
      final link = _Pc(
        pcName: 'Den',
        status: const LinkStatus(LinkPhase.connected, path: NetworkPath.home),
        state: sampleState,
      )..offered = const {'sound'};
      // A command reaches the PC as a question sent at the same moment would: in order, [oneWayMs] later.
      link.onCommand = (action) {
        if (action != 'pause') return;
        Timer(Duration(milliseconds: oneWayMs), () {
          pcFrom = pcAt();
          pcPlaying = false;
        });
      };
      link.answer = (type, fields) async {
        if (oneWayMs > 0) await Future<void>.delayed(Duration(milliseconds: oneWayMs));
        final answer = {
          'type': type,
          if (type == 'clock') ...{'positionMs': pcAt(), 'playing': pcPlaying, 'source': 'film'},
        };
        if (oneWayMs > 0) await Future<void>.delayed(Duration(milliseconds: oneWayMs));
        return answer;
      };
      link.ignoreCommands = true;
      final player = _SoundPlayer(now, fetchMs: fetchMs);
      final sound = PhoneSound(
        link: link,
        settings: AppSettings(MemorySettingsStore()),
        proxy: _NoProxy(),
        createPlayer: () => player,
        now: now,
      );
      unawaited(sound.turnOn());
      async.flushMicrotasks();
      link.push({
        'type': 'sound',
        'on': true,
        'stream': {'streamId': 'a' * 32, 'source': 'film', 'segments': 1000, 'segmentMs': 4000, 'durationMs': 4000000},
        'why': null,
      });
      void seekPc(int ms) {
        pcFrom = ms;
        pcSince = now();
      }

      return (sound: sound, player: player, link: link, seekPc: seekPc, pcAt: pcAt);
    }

    test('on a slow link it waits for the sound to arrive instead of seeking again and again, and plays in step', () {
      fakeAsync((async) {
        final t = start(async, pcMs: 100000, fetchMs: 1600);
        async.elapse(const Duration(seconds: 12));
        expect((t.player.positionMs - t.pcAt()).abs(), lessThan(PhoneSound.seekBeyondMs), reason: 'in step before the seek');
        // The PC's timeline is dragged far ahead: the sound of that place takes 1.6 s to come, longer than a seek settles.
        final before = t.player.seeks.length;
        t.seekPc(900000);
        async.elapse(const Duration(seconds: 12));
        expect(t.player.seeks.length - before, lessThanOrEqualTo(3), reason: 'each seek threw away the sound on its way');
        expect((t.player.positionMs - t.pcAt()).abs(), lessThan(PhoneSound.seekBeyondMs));
        expect(t.sound.phase, SoundPhase.playing);
        t.sound.dispose();
        async.flushMicrotasks();
      });
    });

    test('landing ahead of the picture after a slow seek, it waits for the picture rather than fetch that sound again', () {
      fakeAsync((async) {
        final t = start(async, pcMs: 100000, fetchMs: 4000, oneWayMs: 300);
        async.elapse(const Duration(seconds: 25));
        expect((t.player.positionMs - t.pcAt()).abs(), lessThan(PhoneSound.seekBeyondMs), reason: 'in step before the seek');
        // The link got quicker: a seek aimed for a 4 s fetch lands ahead.
        t.player.fetchMs = 2500;
        t.player.pauses = 0;
        final before = t.player.seeks.length;
        t.seekPc(900000);
        async.elapse(const Duration(seconds: 12));
        expect(t.player.pauses, greaterThan(0), reason: 'it paused for the picture to catch up');
        expect(t.player.seeks.length - before, 1, reason: 'no seek back to sound it would have to get again');
        expect((t.player.positionMs - t.pcAt()).abs(), lessThan(PhoneSound.seekBeyondMs));
        t.sound.dispose();
        async.flushMicrotasks();
      });
    });

    test('headphones unplugged while it waits for the picture keep it quiet until the PC has paused', () {
      // At any moment of the wait, the end of it included.
      for (var delay = 0; delay <= 2400; delay += 200) {
        fakeAsync((async) {
          final t = start(async, pcMs: 100000, fetchMs: 4000, oneWayMs: 300);
          async.elapse(const Duration(seconds: 25));
          t.player.fetchMs = 2500;
          t.player.pauses = 0;
          t.seekPc(900000);
          // Into the wait: the sound has landed ahead and paused.
          for (var i = 0; i < 1000 && (t.player.pauses == 0 || t.player.playing); i++) {
            async.elapse(const Duration(milliseconds: 10));
          }
          expect(t.player.playing, isFalse, reason: 'waiting for the picture');
          async.elapse(Duration(milliseconds: delay));
          t.sound.interrupt(Interruption.unplugged);
          for (var i = 0; i < 400; i++) {
            async.elapse(const Duration(milliseconds: 10));
            expect(t.player.playing, isFalse, reason: 'unplugged $delay ms into the wait, it played ${i * 10} ms later');
          }
          expect(t.sound.phase, SoundPhase.paused);
          t.sound.dispose();
          async.flushMicrotasks();
        });
      }
    });

    test('the PC moving again while the sound is on its way goes straight to the new place', () {
      fakeAsync((async) {
        final t = start(async, pcMs: 100000, fetchMs: 4000);
        async.elapse(const Duration(seconds: 15));
        t.seekPc(500000);
        async.elapse(const Duration(milliseconds: 1500));
        // Dragged again before the sound of 500 s arrived.
        t.seekPc(1200000);
        async.elapse(const Duration(milliseconds: 1500));
        expect(t.player.seeks.last, greaterThan(1200000), reason: 'it went to the new place without waiting for the old one');
        async.elapse(const Duration(seconds: 15));
        expect((t.player.positionMs - t.pcAt()).abs(), lessThan(PhoneSound.seekBeyondMs));
        t.sound.dispose();
        async.flushMicrotasks();
      });
    });

    test('on a fast link a seek to sound it must get still lands in step at once', () {
      fakeAsync((async) {
        final t = start(async, pcMs: 100000, fetchMs: 300);
        async.elapse(const Duration(seconds: 8));
        final before = t.player.seeks.length;
        t.seekPc(700000);
        async.elapse(const Duration(seconds: 6));
        expect(t.player.seeks.length - before, lessThanOrEqualTo(2));
        expect((t.player.positionMs - t.pcAt()).abs(), lessThan(PhoneSound.seekBeyondMs));
        t.sound.dispose();
        async.flushMicrotasks();
      });
    });

    test('skipped back on the PC, the sound goes back as soon as the state shows it, though the clock trails the state', () {
      fakeAsync((async) {
        final t = start(async, pcMs: 100000, fetchMs: 300);
        t.player.readAheadMs = 30000;
        // 100 ms after the last of the clock questions, asked every second.
        async.elapse(const Duration(milliseconds: 10100));
        expect((t.player.positionMs - t.pcAt()).abs(), lessThan(PhoneSound.seekBeyondMs), reason: 'in step before the skip');
        // The PC's state has the new place at once; its clock moves there only once libVLC has done the seek.
        final skippedFrom = t.pcAt();
        t.link.setState(sampleState.copyWith(positionMs: skippedFrom - 10000, playing: true));
        async.elapse(const Duration(milliseconds: 300));
        t.seekPc(t.pcAt() - 10000);
        async.elapse(const Duration(milliseconds: 400));
        expect(t.player.seeks.last, lessThan(skippedFrom - 9000), reason: 'the sound played on from the old place');
        async.elapse(const Duration(seconds: 3));
        expect((t.player.positionMs - t.pcAt()).abs(), lessThan(PhoneSound.seekBeyondMs));
        t.sound.dispose();
        async.flushMicrotasks();
      });
    });

    test('a state that never agrees with the clock is followed up for a while, not for good', () {
      fakeAsync((async) {
        final t = start(async, pcMs: 100000, fetchMs: 300);
        async.elapse(const Duration(seconds: 5));
        t.link.setState(sampleState.copyWith(positionMs: 500000, playing: true));
        final before = t.link.asked.where((a) => a.$1 == 'clock').length;
        async.elapse(const Duration(seconds: 10));
        final asked = t.link.asked.where((a) => a.$1 == 'clock').length - before;
        expect(asked, lessThanOrEqualTo(PhoneSound.chaseMs ~/ 100 + 11));
        expect((t.player.positionMs - t.pcAt()).abs(), lessThan(PhoneSound.seekBeyondMs), reason: 'the clock is what it follows');
        t.sound.dispose();
        async.flushMicrotasks();
      });
    });
  });

  group('where the sound is', () {
    test("libmpv's answer counts", () {
      expect(PhoneSound.soundPosition(fromLibmpv: true, read: '12.5', reported: const Duration(seconds: 3)), 12500);
    });

    test("a libmpv too busy to answer skips the round instead of using media_kit's stale position", () {
      expect(PhoneSound.soundPosition(fromLibmpv: true, read: null, reported: const Duration(seconds: 3)), isNull);
      expect(PhoneSound.soundPosition(fromLibmpv: true, read: '', reported: const Duration(seconds: 3)), isNull);
    });

    test("a player that isn't libmpv's reports its own position", () {
      expect(PhoneSound.soundPosition(fromLibmpv: false, read: null, reported: const Duration(seconds: 3)), 3000);
    });
  });

  group('closing the gap', () {
    test('a large gap seeks', () {
      expect(soundCorrection(900, 1.0).seek, isTrue);
      expect(soundCorrection(-401, 1.0).seek, isTrue);
    });

    test('a small gap changes the speed a little, and in step it plays at normal speed', () {
      expect(soundCorrection(20, 1.0), (rate: 1.0, seek: false));
      final ahead = soundCorrection(120, 1.0);
      expect(ahead.rate, lessThan(1.0));
      expect(ahead.rate, greaterThanOrEqualTo(1 - PhoneSound.maxRateChange));
      expect(soundCorrection(-180, 1.0).rate, 1.045);
      expect(soundCorrection(-250, 1.0).seek, isTrue);
      // Once correcting, it carries on past the start threshold, and stops in step or past it.
      expect(soundCorrection(20, ahead.rate).rate, lessThan(1.0));
      expect(soundCorrection(5, ahead.rate).rate, 1.0);
      expect(soundCorrection(-20, ahead.rate).rate, 1.0);
    });
  });

  group('turning it on and off', () {
    FakeRemoteLink pc() => FakeRemoteLink(
      pcName: 'Den',
      status: const LinkStatus(LinkPhase.connected, path: NetworkPath.home),
      state: sampleState,
    )..offered = const {'sound'};

    test('asks the PC for its sound, waits for something to play, and gives it back', () async {
      final link = pc();
      link.answer = (type, fields) async => {
        'type': type,
        if (type == 'clock') ...{'positionMs': 0, 'playing': false},
      };
      final held = <bool>[];
      final sound = PhoneSound(link: link, settings: AppSettings(MemorySettingsStore()), keepAwake: held.add);
      await sound.turnOn();
      expect((link.asked.first.$1, link.asked.first.$2['on']), ('listen', true));
      expect(sound.phase, SoundPhase.waiting);
      expect(held, [true]);
      link.push({'type': 'sound', 'on': true, 'stream': null, 'why': "The PC's audio is turned off for this video."});
      expect(sound.statusText, "The PC's audio is turned off for this video.");
      await sound.turnOff();
      expect(sound.phase, SoundPhase.off);
      expect((link.asked.last.$1, link.asked.last.$2['on']), ('listen', false));
      expect(held, [true, false]);
      sound.dispose();
    });

    test('the PC taking the sound back turns it off here and says why', () async {
      final link = pc();
      link.answer = (type, fields) async => {'type': type};
      final sound = PhoneSound(link: link, settings: AppSettings(MemorySettingsStore()));
      await sound.turnOn();
      link.push({'type': 'sound', 'on': false, 'why': 'The sound is back on the PC.'});
      await pumpEventQueue();
      expect(sound.on, isFalse);
      expect(sound.message, 'The sound is back on the PC.');
      expect(sound.notice.value, 'The sound is back on the PC.', reason: 'the Remote tab says why');
      expect(link.asked.where((a) => a.$1 == 'listen' && a.$2['on'] == false), isEmpty, reason: 'the PC already knows');
      sound.dispose();
    });

    test('a link that stops turns the sound off and lets go of the locks; one that is retrying keeps it', () async {
      final link = pc();
      link.answer = (type, fields) async => {'type': type};
      final held = <bool>[];
      final sound = PhoneSound(link: link, settings: AppSettings(MemorySettingsStore()), keepAwake: held.add);
      await sound.turnOn();
      link.status = LinkStatus(LinkPhase.failed, retryAt: DateTime.now().add(const Duration(seconds: 5)));
      await pumpEventQueue();
      expect(sound.on, isTrue, reason: 'a dropped link that is coming back keeps the sound');
      link.status = const LinkStatus(LinkPhase.idle);
      await pumpEventQueue();
      expect(sound.on, isFalse);
      expect(held, [true, false]);
      expect(sound.notice.value, contains('link to the PC stopped'));
      sound.dispose();
    });

    test("back with a PC that can't send its sound (BlackPearl closed, its phone host serving), the sound turns off", () async {
      final link = pc();
      link.answer = (type, fields) async => {'type': type};
      final held = <bool>[];
      final sound = PhoneSound(link: link, settings: AppSettings(MemorySettingsStore()), keepAwake: held.add);
      await sound.turnOn();
      link.status = LinkStatus(LinkPhase.failed, retryAt: DateTime.now().add(const Duration(seconds: 1)));
      await pumpEventQueue();
      link.offered = const {'library', 'watch'};
      link.answer = (type, fields) => Completer<Map<String, dynamic>>().future;
      link.status = const LinkStatus(LinkPhase.connected, path: NetworkPath.home);
      await pumpEventQueue();
      expect(sound.on, isFalse);
      expect(held, [true, false], reason: 'the phone sleeps again');
      expect(sound.notice.value, contains("BlackPearl isn't open"));
      sound.dispose();
    });

    test("a PC that doesn't answer is asked twice more, then the sound turns off and says so", () async {
      final link = pc();
      var asked = 0;
      link.answer = (type, fields) {
        if (type == 'listen' && fields['on'] == true) asked++;
        return Future.error(const RemoteRequestException('timeout', "The PC didn't answer. Try again."));
      };
      final held = <bool>[];
      final sound = PhoneSound(link: link, settings: AppSettings(MemorySettingsStore()), keepAwake: held.add);
      await sound.turnOn();
      await pumpEventQueue();
      expect(asked, 3);
      expect(sound.on, isFalse);
      expect(held, [true, false]);
      expect(sound.notice.value, contains("didn't send its sound"));
      sound.dispose();
    });

    test('turned off and on again, the sound gets its three tries again', () async {
      final link = pc();
      var asked = 0;
      link.answer = (type, fields) {
        if (type != 'listen' || fields['on'] != true) return Future.value({'type': type});
        asked++;
        // The first try goes unanswered; the second waits until the user turns the sound off.
        if (asked == 1) return Future.error(const RemoteRequestException('timeout', "The PC didn't answer. Try again."));
        return Completer<Map<String, dynamic>>().future;
      };
      final sound = PhoneSound(link: link, settings: AppSettings(MemorySettingsStore()));
      unawaited(sound.turnOn());
      await pumpEventQueue();
      await sound.turnOff();
      asked = 0;
      link.answer = (type, fields) {
        if (type == 'listen' && fields['on'] == true) asked++;
        return Future.error(const RemoteRequestException('timeout', "The PC didn't answer. Try again."));
      };
      await sound.turnOn();
      await pumpEventQueue();
      expect(asked, 3);
      sound.dispose();
    });

    test("a PC that refuses says why, and nothing stays on", () async {
      final link = pc();
      link.answer = (type, fields) =>
          Future.error(const RemoteRequestException('in-room', "Sound on the phone isn't available in a room."));
      final sound = PhoneSound(link: link, settings: AppSettings(MemorySettingsStore()));
      await sound.turnOn();
      expect(sound.on, isFalse);
      expect(sound.message, "Sound on the phone isn't available in a room.");
      sound.dispose();
    });
  });

  group('on the Remote tab', () {
    Future<(FakeRemoteLink, PhoneSound)> pump(WidgetTester tester, {Set<String> offered = const {'sound'}, double width = 1080}) async {
      tester.view.physicalSize = Size(width, 2340);
      tester.view.devicePixelRatio = 2.75;
      addTearDown(tester.view.reset);
      final link = FakeRemoteLink(
        pcName: 'Den',
        status: const LinkStatus(LinkPhase.connected, path: NetworkPath.home),
        state: sampleState,
      )..offered = offered;
      link.answer = (type, fields) async => {
        'type': type,
        if (type == 'clock') ...{'positionMs': 0, 'playing': false},
      };
      final sound = PhoneSound(link: link, settings: AppSettings(MemorySettingsStore()));
      addTearDown(sound.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(),
          home: RemoteScreen(link: link, sound: sound, onChoosePc: () {}, onPairAgain: () {}),
        ),
      );
      await tester.pump();
      return (link, sound);
    }

    testWidgets('a PC that can send its sound gets the Sound option; others do not', (tester) async {
      await pump(tester, offered: const {});
      expect(find.bySemanticsLabel(RegExp('^Sound')), findsNothing);
      await pump(tester);
      expect(find.bySemanticsLabel(RegExp('^Sound, On the PC')), findsOneWidget);
    });

    testWidgets('turning it on moves the volume to the phone and offers the delay', (tester) async {
      final (link, sound) = await pump(tester);
      await tester.tap(find.bySemanticsLabel(RegExp('^Sound, On the PC')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect((link.asked.first.$1, link.asked.first.$2['on']), ('listen', true));
      expect(find.bySemanticsLabel(RegExp('^Sound, On this phone')), findsOneWidget);
      expect(find.text('Waiting for the PC to play something'), findsOneWidget);
      expect(find.text('Sound delay: none'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('Sound later'));
      await tester.pump();
      await tester.tap(find.bySemanticsLabel('Sound later'));
      await tester.pump();
      expect(sound.settings.soundDelayMs, 100);
      expect(find.text('Sound 0.10 s later'), findsOneWidget);
      // The volume row is the phone's now: nothing goes to the PC.
      await tester.tap(find.bySemanticsLabel('Mute the phone'));
      await tester.pump();
      expect(sound.muted, isTrue);
      final track = tester.getRect(find.bySemanticsLabel('Phone volume'));
      await tester.tapAt(track.centerLeft + Offset(track.width * 0.3, 0));
      await tester.pump();
      expect(sound.volume, closeTo(30, 2));
      expect(link.sent.where((c) => c.$1 == 'mute' || c.$1 == 'volume'), isEmpty);
      await tester.tap(find.bySemanticsLabel(RegExp('^Sound, On this phone')));
      await tester.pump(const Duration(milliseconds: 950));
      expect(sound.on, isFalse);
      expect(find.bySemanticsLabel('PC volume'), findsOneWidget);
    });

    testWidgets('on a 320 dp phone the Sound row leaves Stop and Fullscreen as large as without it', (tester) async {
      double height(String text) => tester.getRect(find.text(text)).height;
      await pump(tester, offered: const {}, width: 320 * 2.75);
      final fullscreen = height('Fullscreen'), stop = height('Stop');
      final (_, sound) = await pump(tester, width: 320 * 2.75);
      expect(height('Fullscreen'), fullscreen, reason: 'the Sound option takes none of their room');
      expect(height('Stop'), stop);
      await tester.tap(find.bySemanticsLabel(RegExp('^Sound, On the PC')));
      await tester.pump(const Duration(milliseconds: 50));
      expect(sound.on, isTrue);
      expect(tester.takeException(), isNull);
      expect(height('Fullscreen'), fullscreen);
      await tester.tap(find.bySemanticsLabel(RegExp('^Sound, On this phone')));
      await tester.pump(const Duration(milliseconds: 950));
      expect(sound.on, isFalse);
    });

    testWidgets("another phone's sound shows, and this one can take it", (tester) async {
      final (link, _) = await pump(tester);
      link.setState(
        RemoteState.fromJson({
          'media': true,
          'title': 'Night Signal',
          'playing': true,
          'durationMs': 60000,
          'shuffle': false,
          'phoneSound': true,
        }),
      );
      await tester.pump();
      expect(find.bySemanticsLabel(RegExp('^Sound, On a phone')), findsOneWidget);
    });
  });
}

// The PC, telling the test about each command it is sent.
class _Pc extends FakeRemoteLink {
  _Pc({required super.pcName, required super.status, super.state});

  void Function(String action)? onCommand;

  @override
  void command(String action, [Object? value]) {
    super.command(action, value);
    onCommand?.call(action);
  }
}

// A media proxy that serves nothing: the fake player reads nothing from it.
class _NoProxy extends MediaProxy {
  _NoProxy() : super(reader: () => null);

  @override
  Future<Uri> open(StreamInfo stream, {bool fromStart = false}) async => Uri.parse('http://127.0.0.1:1/v/sound/index.m3u8');

  @override
  void close(Uri address) {}

  @override
  Future<void> dispose() async {}
}

// libmpv playing the PC's sound, as Sound on the phone sees it: after a seek (or opening) it says it is where it went at
// once, but plays on from there only once that sound has come from the PC, [fetchMs] later.
class _SoundPlayer extends Fake implements Player {
  _SoundPlayer(this.now, {required this.fetchMs});

  final int Function() now;
  int fetchMs;

  /// How far ahead of where it plays it has read (libmpv's cache), 0 for nothing: a seek back into what it read since
  /// it last went to a new place, or ahead within it, plays from there at once.
  int readAheadMs = 0;
  int _cachedFrom = 0;
  int pauses = 0;
  final List<int> seeks = [];
  bool playing = false;
  // Playing, it is at [_from] until [_since], then plays on from there; paused, it stays at [_from].
  int _from = 0;
  int _since = 0;
  double _rate = 1.0;

  int get positionMs => playing ? _from + (max(0, now() - _since) * _rate).round() : _from;

  bool get audible => playing && now() >= _since;

  int get _bufferedTo => readAheadMs > 0 && now() >= _since ? positionMs + readAheadMs : _from;

  @override
  PlayerState get state =>
      PlayerState(position: Duration(milliseconds: positionMs), playing: playing, buffer: Duration(milliseconds: _bufferedTo));

  @override
  late final PlayerStream stream = PlayerStream(
    const Stream.empty(), const Stream.empty(), const Stream.empty(), const Stream.empty(), const Stream.empty(),
    const Stream.empty(), const Stream.empty(), const Stream.empty(), const Stream.empty(), const Stream.empty(),
    const Stream.empty(), const Stream.empty(), const Stream.empty(), const Stream.empty(), const Stream.empty(),
    const Stream.empty(), const Stream.empty(), const Stream.empty(), const Stream.empty(), const Stream.empty(),
    const Stream.empty(), const Stream.empty(), const Stream.empty(), const Stream.empty(), const Stream.empty(),
  );

  @override
  PlatformPlayer? get platform => null;

  @override
  Future<void> open(Playable playable, {bool play = true}) async {
    _from = _cachedFrom = (playable as Media).start?.inMilliseconds ?? 0;
    _since = now() + fetchMs;
    playing = play;
  }

  @override
  Future<void> seek(Duration position, {bool synchronized = true}) async {
    final to = position.inMilliseconds;
    seeks.add(to);
    final read = readAheadMs > 0 && to >= _cachedFrom && to < _bufferedTo;
    if (!read) _cachedFrom = to;
    _from = to;
    _since = now() + (read ? 30 : fetchMs);
  }

  @override
  Future<void> pause({bool synchronized = true}) async {
    pauses++;
    _from = positionMs;
    playing = false;
  }

  @override
  Future<void> play({bool synchronized = true}) async {
    if (playing) return;
    _since = max(_since, now());
    playing = true;
  }

  @override
  Future<void> setRate(double rate, {bool synchronized = true}) async {
    if (playing && now() > _since) {
      _from = positionMs;
      _since = now();
    }
    _rate = rate;
  }

  @override
  Future<void> setVolume(double volume, {bool synchronized = true}) async {}

  @override
  Future<void> stop({bool open = false, bool synchronized = true}) async {}

  @override
  Future<void> dispose({bool synchronized = true}) async {}
}
