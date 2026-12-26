import 'dart:async';

import 'package:blackpearl_mobile/connection/remote_link.dart';
import 'package:blackpearl_mobile/connection/transport.dart';
import 'package:clock/clock.dart';
import 'package:blackpearl_mobile/debug/preview.dart';
import 'package:blackpearl_mobile/playback/phone_playback.dart';
import 'package:blackpearl_mobile/protocol/library.dart';
import 'package:blackpearl_mobile/ui/player_host.dart' show drainPictureUpdates;
import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
// ignore: implementation_imports
import 'package:media_kit_video/src/video_controller/android_video_controller/real.dart' show AndroidVideoController;
import 'package:synchronized/synchronized.dart';

import 'fake_pc.dart';
import 'fake_audio.dart';

void main() {
  FakeRemoteLink link() => FakeRemoteLink(pcName: 'Study', status: const LinkStatus(LinkPhase.connected))..offered = const {'watch'};

  test("an answer to a watch the phone gave up on lets the PC's stream go", () async {
    final pc = link();
    final answer = Completer<Map<String, dynamic>>();
    pc.answer = (type, fields) => answer.future;
    final playback = PhonePlayback(link: pc, createPlayer: () => throw StateError('no player for an abandoned watch'));
    final viewing = playback.startViewing();
    final opening = playback.watch('film');
    // The request is out; then the phone gives up.
    await pumpEventQueue();
    expect(pc.asked.map((a) => a.$1), ['watch']);
    await playback.stop(viewing: viewing);
    answer.complete({'type': 'stream', 'id': 'film', 'kind': 'file', 'resource': 'file/film', 'length': 10});
    await opening;
    expect(pc.told.map((t) => t.$1), contains('stream-stop'));
    expect(playback.phase, PhonePlaybackPhase.idle);
    playback.dispose();
  });

  group('a player made before a video is asked for', () {
    const film = {'type': 'stream', 'id': 'film', 'kind': 'file', 'resource': 'file/film', 'length': 10};

    test('is the one the next video opens in, and another waits once that video has gone', () async {
      final pc = link();
      final made = <_FakePlayer>[], pictures = <Player>[];
      final playback = PhonePlayback(link: pc, createPlayer: () => (made..add(_FakePlayer())).last, preparePicture: pictures.add);
      playback
        ..prepare()
        ..prepare();
      expect(made, hasLength(1));
      expect(pictures, made, reason: 'its video output is made with it');
      expect(playback.player, isNull, reason: 'it shows nothing yet');
      expect(playback.active, isFalse);
      pc.answer = (type, fields) async => film;
      expect(await playback.watch('film'), isTrue);
      expect(playback.player, same(made.single));
      expect(pictures, hasLength(1));
      playback.prepare();
      expect(made, hasLength(1), reason: 'the next episode opens in the player on screen');
      await playback.stop();
      expect(made, hasLength(2));
      expect(made.last.disposed, isFalse);
      playback.dispose();
      await pumpEventQueue();
      expect(made.last.disposed, isTrue);
    });

    test('goes while the app is away, and is made again when it is back', () async {
      final made = <_FakePlayer>[];
      final playback = PhonePlayback(link: link(), createPlayer: () => (made..add(_FakePlayer())).last);
      playback.prepare();
      await playback.background();
      await pumpEventQueue();
      expect(made.single.disposed, isTrue);
      playback.prepare();
      expect(made, hasLength(1), reason: 'none is made in the background');
      await playback.foreground();
      expect(made, hasLength(2));
      playback.dispose();
    });

    test('backgrounding drains running and queued surface updates before disposal and blocks later ones', () async {
      final player = _FakePlayer();
      final output = _Surface();
      final created = Completer<AndroidVideoController>();
      final playback = PhonePlayback(
        link: link(),
        createPlayer: () => player,
        releasePicture: (_) => drainPictureUpdates(created.future),
      );
      playback.prepare();
      await playback.background();
      await pumpEventQueue();
      expect(player.disposed, isFalse, reason: 'the video controller is still being created');
      output.wid.value = 1;
      output.wid.value = 2;
      created.complete(output);
      await pumpEventQueue();
      expect(player.disposed, isFalse, reason: 'the first surface update is still using the player');
      expect(output.params.hasListener, isFalse);
      output.wid.value = 3;
      output.first.complete();
      await pumpEventQueue();
      expect(output.started, 2, reason: 'only the two updates already scheduled should run');
      expect(player.disposed, isFalse, reason: 'the second update is still using the player');
      output.second.complete();
      await pumpEventQueue();
      expect(player.disposed, isTrue);
      output.wid.value = 4;
      await pumpEventQueue();
      expect(output.started, 2);
      await output.params.close();
      output.wid.dispose();
      playback.dispose();
    });

    test('stopping an open video still disposes the player if its output failed to initialize', () async {
      final pc = link()..answer = (type, fields) async => film;
      final player = _FakePlayer();
      final released = <Player>[];
      final playback = PhonePlayback(
        link: pc,
        createPlayer: () => player,
        releasePicture: (p) async {
          released.add(p);
          throw StateError('no output');
        },
      );
      await playback.watch('film');
      await playback.stop();
      expect(released, [player]);
      expect(player.disposed, isTrue);
      playback.dispose();
    });

    test("a video opened without one has its player's video output made with the player", () async {
      final pc = link();
      final pictures = <Player>[];
      final playback = PhonePlayback(link: pc, createPlayer: () => _FakePlayer(), preparePicture: pictures.add);
      pc.answer = (type, fields) async => film;
      await playback.watch('film');
      expect(pictures, [playback.player]);
      await playback.stop();
      await pumpEventQueue();
      expect(playback.player, isNull, reason: 'nobody asked for a player to wait');
      playback.dispose();
    });

    test('the picture is given its size before the file opens, when the PC says it', () async {
      final pc = link();
      final player = _FakePlayer();
      final sized = <(int, int, int)>[];
      final playback = PhonePlayback(
        link: pc,
        createPlayer: () => player,
        sizePicture: (given, width, height) async => sized.add((width, height, (given as _FakePlayer).opened.length)),
      );
      // A player that waits has its output made at the usual size, and then at the last picture's.
      playback.prepare();
      expect(sized, [(1920, 1080, 0)]);
      sized.clear();
      pc.answer = (type, fields) async => {...film, 'width': 1888, 'height': 1080};
      await playback.watch('film');
      expect(sized, [(1888, 1080, 0)], reason: 'before the file opened');
      expect(player.opened, hasLength(1));
      // Another video in the player that shows one: its output stays as it is under the picture on screen, and
      // media_kit sizes it once the new video shows, as before.
      pc.answer = (type, fields) async => {...film, 'id': 'other', 'width': 1280, 'height': 720};
      await playback.watch('other');
      expect(sized, hasLength(1));
      expect(player.opened, hasLength(2));
      // So does another stream of the video on screen.
      pc.answer = (type, fields) async => {...film, 'id': 'other', 'width': 3840, 'height': 2160};
      await playback.watch('other', quality: 'original');
      expect(sized, hasLength(1));
      expect(player.opened, hasLength(3));
      await playback.stop();
      playback.prepare();
      expect(sized.last.$1, 1888, reason: "the next player's output is made at the last picture's size");
      playback.dispose();
    });
  });

  group("an opening that waits for its player's video output", () {
    Map<String, dynamic> sizedFilm(String id) => {'type': 'stream', 'id': id, 'kind': 'file', 'resource': 'file/$id', 'length': 10, 'width': 1920, 'height': 1080};

    test("a PC that doesn't say the picture's size has nothing made ahead", () async {
      final pc = link();
      final player = _FakePlayer();
      var sized = 0;
      final playback = PhonePlayback(link: pc, createPlayer: () => player, sizePicture: (_, _, _) async => sized++);
      pc.answer = (type, fields) async => {'type': 'stream', 'id': 'film', 'kind': 'file', 'resource': 'file/film', 'length': 10};
      expect(await playback.watch('film'), isTrue);
      expect(sized, 0);
      expect(player.opened, hasLength(1));
      playback.dispose();
    });

    test('replaced by another video meanwhile, it opens nothing: the other one opens', () async {
      final pc = link();
      final player = _FakePlayer();
      final made = Completer<void>();
      final playback = PhonePlayback(link: pc, createPlayer: () => player, sizePicture: (_, _, _) => made.future);
      pc.answer = (type, fields) async => sizedFilm(fields['id'] as String);
      final first = playback.watch('one');
      await pumpEventQueue();
      expect(player.opened, isEmpty, reason: 'the output is still being made');
      // The player is there now, so the second video opens in it, without an output to make.
      expect(await playback.watch('two'), isTrue);
      expect(player.opened, hasLength(1));
      made.complete();
      expect(await first, isFalse);
      await pumpEventQueue();
      expect(player.opened, hasLength(1), reason: "the first video's file is not opened after the second's");
      expect(playback.stream?.id, 'two');
      expect(playback.phase, PhonePlaybackPhase.playing);
      playback.dispose();
    });

    test('stopped meanwhile, it opens nothing', () async {
      final pc = link();
      final player = _FakePlayer();
      final made = Completer<void>();
      final playback = PhonePlayback(link: pc, createPlayer: () => player, sizePicture: (_, _, _) => made.future);
      pc.answer = (type, fields) async => sizedFilm(fields['id'] as String);
      final opening = playback.watch('one');
      await pumpEventQueue();
      await playback.stop();
      made.complete();
      expect(await opening, isFalse);
      expect(player.opened, isEmpty);
      expect(playback.phase, PhonePlaybackPhase.idle);
      expect(playback.stream, isNull);
      playback.dispose();
    });

    test("it waits for the output a player made ahead is still being given, whatever the PC says", () async {
      final pc = link();
      final player = _FakePlayer();
      final made = Completer<void>();
      final playback = PhonePlayback(link: pc, createPlayer: () => player, sizePicture: (_, _, _) => made.future);
      playback.prepare();
      pc.answer = (type, fields) async => {'type': 'stream', 'id': 'film', 'kind': 'file', 'resource': 'file/film', 'length': 10};
      final opening = playback.watch('film');
      await pumpEventQueue();
      expect(player.opened, isEmpty, reason: 'a file opened while the output is handed over would be sent back to 0:00');
      made.complete();
      expect(await opening, isTrue);
      expect(player.opened, hasLength(1));
      playback.dispose();
    });
  });

  test('a video left part-way starts at the keyframe before; one from its beginning, and another stream of the video on screen, exactly', () async {
    final pc = link();
    final seen = <bool>[];
    final playback = PhonePlayback(link: pc, createPlayer: () => _FakePlayer(), beforeOpen: (_, {required bool exact}) async => seen.add(exact));
    Map<String, dynamic> film(String id, int positionMs) =>
        {'type': 'stream', 'id': id, 'kind': 'file', 'resource': 'file/$id', 'length': 10, 'positionMs': positionMs, 'durationMs': 600000};
    pc.answer = (type, fields) async => film('left', 60000);
    await playback.watch('left');
    expect(seen, [false]);
    // Another stream of it, as for a quality picked by hand.
    await playback.watch('left', quality: 'original');
    expect(seen, [false, true]);
    pc.answer = (type, fields) async => film('new', 0);
    await playback.watch('new');
    expect(seen, [false, true, true]);
    // Left part-way, and played from its beginning all the same.
    pc.answer = (type, fields) async => film('again', 60000);
    await playback.watch('again', startAt: 0);
    expect(seen, [false, true, true, true]);
    playback.dispose();
  });

  test('an earlier viewing stopping late leaves the next one alone', () async {
    final pc = link();
    final answers = <Completer<Map<String, dynamic>>>[];
    pc.answer = (type, fields) => (answers..add(Completer())).last.future;
    final playback = PhonePlayback(link: pc, createPlayer: () => Player());
    final first = playback.startViewing();
    unawaited(playback.watch('a'));
    final second = playback.startViewing();
    unawaited(playback.watch('b'));
    await playback.stop(viewing: first);
    expect(playback.phase, PhonePlaybackPhase.opening, reason: 'b is still opening');
    expect(second, isNot(first));
    await playback.stop(viewing: second);
    expect(playback.phase, PhonePlaybackPhase.idle);
    playback.dispose();
  });

  test('a viewing stopped before its request went out sends none', () async {
    final pc = link();
    pc.answer = (type, fields) => Completer<Map<String, dynamic>>().future;
    final playback = PhonePlayback(link: pc, createPlayer: () => throw StateError('no player'));
    final viewing = playback.startViewing();
    final opening = playback.watch('film');
    await playback.stop(viewing: viewing);
    expect(await opening, isFalse);
    expect(pc.asked, isEmpty);
    playback.dispose();
  });

  test('leaving while a video opens resumes it once on return; a picture-in-picture window showing again clears that', () async {
    final pc = link();
    pc.answer = (type, fields) => Completer<Map<String, dynamic>>().future;
    final playback = PhonePlayback(link: pc, createPlayer: () => throw StateError('no player'));
    unawaited(playback.watch('film'));
    await pumpEventQueue();
    await playback.background();
    expect(playback.resumesOnReturn, isTrue);
    expect(playback.inBackground, isTrue);
    playback.pictureInPictureShown();
    expect(playback.resumesOnReturn, isFalse);
    expect(playback.inBackground, isFalse);
    await playback.background();
    await playback.foreground();
    expect(playback.resumesOnReturn, isFalse, reason: 'used once');
    playback.dispose();
  });

  group("a conversion's audio", () {
    Map<String, dynamic> converted(String quality, int? audio) => {
      'type': 'stream', 'id': 'film', 'kind': 'hls', 'streamId': 'a' * 32, 'segments': 10, 'segmentMs': 4000, 'durationMs': 40000,
      'quality': quality, 'qualities': ['original', '720p', '480p'],
      'audioTracks': [
        {'index': 0, 'language': 'jpn', 'title': null, 'codec': 'eac3', 'layout': '5.1(side)'},
        {'index': 1, 'language': 'eng', 'title': 'Commentary', 'codec': 'aac', 'layout': 'stereo'},
      ],
      'audioTrack': audio,
    };

    test('lists the file\'s tracks, and another one is converted again from where the video is, at the same quality', () async {
      final pc = link();
      final player = _FakePlayer();
      final playback = PhonePlayback(link: pc, createPlayer: () => player);
      pc.answer = (type, fields) async => converted('480p', 0);
      await playback.watch('film', quality: '480p');
      expect(pc.asked.single.$2.containsKey('audio'), isFalse, reason: "the PC's preferences pick the first track");
      expect(playback.audioTracks.map((t) => (t.id, t.language, t.title)), [('1', 'jpn', null), ('2', 'eng', 'Commentary')]);
      expect((await playback.selectedTracks()).audio, '1');

      player.positionMs = 61000;
      player.positions.add(const Duration(milliseconds: 61000));
      await pumpEventQueue();
      final answer = Completer<Map<String, dynamic>>();
      pc.answer = (type, fields) => answer.future;
      final switching = playback.chooseAudio(playback.audioTracks[1]);
      await pumpEventQueue();
      expect(pc.asked.last.$2, containsPair('audio', 1));
      expect(pc.asked.last.$2, containsPair('quality', '480p'));
      expect(playback.pending.value?.audio, '2', reason: 'the menus tick the track on its way');
      expect(playback.pending.value?.label, 'Switching to English audio…');
      // Picking it again while it's on its way asks nothing more.
      await playback.chooseAudio(playback.audioTracks[1]);
      expect(pc.asked, hasLength(2));
      answer.complete(converted('480p', 1));
      await switching;
      expect(player.opened.last.start, const Duration(milliseconds: 61000));
      expect(playback.pending.value, isNull);
      expect((await playback.selectedTracks()).audio, '2');

      // Another quality, or a recovery, keeps the track picked.
      pc.answer = (type, fields) async => converted('720p', 1);
      await playback.changeQuality('720p');
      expect(pc.asked.last.$2, containsPair('audio', 1));
      // Picking the track playing asks nothing.
      await playback.chooseAudio(playback.audioTracks[1]);
      expect(pc.asked, hasLength(3));
      playback.dispose();
    });

    test('a refused switch keeps the track playing, and one switch waits for the other', () async {
      final pc = link();
      final playback = PhonePlayback(link: pc, createPlayer: () => _FakePlayer());
      pc.answer = (type, fields) async => converted('480p', 0);
      await playback.watch('film', quality: '480p');
      pc.answer = (type, fields) => Future.error(const RemoteRequestException('busy', 'The PC is busy.'));
      await playback.chooseAudio(playback.audioTracks[1]);
      expect(playback.pending.value, isNull);
      expect(playback.notice.value, 'The PC is busy.');
      expect((await playback.selectedTracks()).audio, '1', reason: 'the refused track was never played');
      pc.answer = (type, fields) async => converted('720p', 0);
      await playback.changeQuality('720p');
      expect(pc.asked.last.$2, containsPair('audio', 0));

      // While another quality is on its way, an audio pick says to wait, and the other way round.
      final quality = Completer<Map<String, dynamic>>();
      pc.answer = (type, fields) => quality.future;
      final toQuality = playback.changeQuality('480p');
      await pumpEventQueue();
      await playback.chooseAudio(playback.audioTracks[1]);
      expect(playback.notice.value, 'Wait for the switch to 480p to finish, then pick the audio.');
      quality.complete(converted('480p', 0));
      await toQuality;
      final audio = Completer<Map<String, dynamic>>();
      pc.answer = (type, fields) => audio.future;
      final toAudio = playback.chooseAudio(playback.audioTracks[1]);
      await pumpEventQueue();
      final asked = pc.asked.length;
      await playback.changeQuality('720p');
      expect(pc.asked, hasLength(asked));
      expect(playback.notice.value, 'Wait for the switch to English audio to finish, then pick the quality.');
      audio.complete(converted('480p', 1));
      await toAudio;
      expect((await playback.selectedTracks()).audio, '2');
      playback.dispose();
    });

    test('the original file opens on the track the conversion played, by its place, and not on one the PC refused', () async {
      Map<String, dynamic> file() => {'type': 'stream', 'id': 'film', 'kind': 'file', 'resource': 'file/film', 'length': 10, 'qualities': ['original', '480p']};
      // libmpv lists the file's tracks untagged where the PC identified one; the PC lists the second as Russian.
      const mpv = [AudioTrack('1', null, 'jpn'), AudioTrack('2', null, null)];
      final listing = converted('480p', 0)
        ..['audioTracks'] = [
          {'index': 0, 'language': 'jpn'},
          {'index': 1, 'language': 'ru'},
        ];
      Future<(_FakePlayer, PhonePlayback, FakeRemoteLink)> converting() async {
        final pc = link();
        final player = _FakePlayer();
        final playback = PhonePlayback(link: pc, createPlayer: () => player);
        pc.answer = (type, fields) async => listing;
        await playback.watch('film', quality: '480p');
        return (player, playback, pc);
      }

      // Refused: the file opens as libmpv would, on its first track, though it could tell the refused one by language.
      var (player, playback, pc) = await converting();
      pc.answer = (type, fields) => Future.error(const RemoteRequestException('busy', 'The PC is busy.'));
      await playback.chooseAudio(playback.audioTracks[1]);
      pc.answer = (type, fields) async => file();
      await playback.changeQuality('original');
      await player.lists(const [AudioTrack('1', null, 'jpn'), AudioTrack('2', null, 'ru')]);
      expect(player.audioSet, isNot(contains('2')));
      playback.dispose();

      // Accepted: the file opens on the second track, although libmpv gives it no language.
      (player, playback, pc) = await converting();
      pc.answer = (type, fields) async => {...listing, 'audioTrack': 1};
      await playback.chooseAudio(playback.audioTracks[1]);
      pc.answer = (type, fields) async => file();
      await playback.changeQuality('original');
      await player.lists(mpv);
      expect(player.audioSet.last, '2');
      playback.dispose();
    });

    test('a new video starts with the PC\'s preferences again', () async {
      final pc = link();
      final playback = PhonePlayback(link: pc, createPlayer: () => _FakePlayer());
      pc.answer = (type, fields) async => converted('480p', 1);
      await playback.watch('film', quality: '480p');
      pc.answer = (type, fields) async => {...converted('480p', 0), 'id': 'next'};
      await playback.watch('next', quality: '480p');
      expect(pc.asked.last.$2.containsKey('audio'), isFalse);
      playback.dispose();
    });

    test('from an older PC, the player lists what it plays', () async {
      final pc = link();
      final playback = PhonePlayback(link: pc, createPlayer: () => _FakePlayer());
      pc.answer = (type, fields) async => {...converted('480p', null)}..remove('audioTracks')..remove('audioTrack');
      await playback.watch('film', quality: '480p');
      expect(playback.stream?.sourceAudio, isNull);
      expect(playback.audioTracks, isEmpty);
      playback.dispose();
    });
  });

  group('tracks picked by hand', () {
    Map<String, dynamic> converted(String id, int audio) => {
      'type': 'stream', 'id': id, 'kind': 'hls', 'streamId': 'a' * 32, 'segments': 10, 'segmentMs': 4000, 'durationMs': 40000,
      'quality': '480p', 'qualities': ['original', '480p'],
      'audioTracks': [
        {'index': 0, 'language': 'eng', 'title': null},
        {'index': 1, 'language': 'jpn', 'title': 'Original'},
      ],
      'audioTrack': audio,
    };
    Map<String, dynamic> file(String id) => {'type': 'stream', 'id': id, 'kind': 'file', 'resource': 'file/$id', 'length': 10, 'qualities': ['original', '480p'],
      'tracks': {'audio': ['en'], 'subtitles': ['en'], 'rules': []}};

    test("carry on to the next episode's conversion: the PC hears the language, and an older PC's conversion is switched to it", () async {
      final pc = link();
      final player = _FakePlayer();
      final playback = PhonePlayback(link: pc, createPlayer: () => player);
      pc.answer = (type, fields) async => converted(fields['id'] as String, fields['audio'] as int? ?? 0);
      await playback.watch('e1', quality: '480p');
      await player.lists(const [AudioTrack('1', null, null)]);
      await playback.chooseAudio(playback.audioTracks[1]);
      expect(pc.asked.last.$2, containsPair('audio', 1));

      // A PC that hears the language starts the next episode on that track: nothing more is asked.
      pc.answer = (type, fields) async => converted('e2', fields['audioLanguage'] == 'ja' ? 1 : 0);
      await playback.playEpisode(const EpisodeStep(id: 'e2', title: 'Episode 2'));
      expect(pc.asked.last.$2, allOf(containsPair('audioLanguage', 'ja'), containsPair('audioTitle', 'Original')));
      expect(pc.asked.last.$2.containsKey('audio'), isFalse, reason: "another file's tracks have places of their own");
      await player.lists(const [AudioTrack('1', null, null)]);
      expect(pc.asked, hasLength(3));

      // An older PC starts it on its preferred track; the phone then asks for the one picked, once.
      pc.answer = (type, fields) async => converted('e3', fields['audio'] as int? ?? 0);
      await playback.playEpisode(const EpisodeStep(id: 'e3', title: 'Episode 3'));
      await player.lists(const [AudioTrack('1', null, null)]);
      await pumpEventQueue();
      expect(pc.asked, hasLength(5));
      expect(pc.asked.last.$2, allOf(containsPair('id', 'e3'), containsPair('audio', 1)));
      await player.lists(const [AudioTrack('1', null, null)]);
      expect(pc.asked, hasLength(5));
      expect((await playback.selectedTracks()).audio, '2');
      playback.dispose();
    });

    test("carry on to the next episode's file ahead of the PC's preferences, and a new viewing starts from them again", () async {
      final pc = link();
      final player = _FakePlayer();
      final playback = PhonePlayback(link: pc, createPlayer: () => player);
      const english = AudioTrack('1', null, 'eng'), japanese = AudioTrack('2', null, 'jpn');
      const englishSubtitles = SubtitleTrack('3', null, 'eng');
      pc.answer = (type, fields) async => file(fields['id'] as String);
      final viewing = playback.startViewing();
      await playback.watch('e1');
      await player.lists(const [english, japanese], subtitles: const [englishSubtitles]);
      expect(player.audioSet.last, '1', reason: "the PC's preferences pick English");
      expect(player.subtitleSet.last, '3');
      await playback.chooseAudio(japanese);
      await playback.chooseSubtitle(null);

      // Another file lists the same languages in another order.
      player.audioSet.clear();
      player.subtitleSet.clear();
      await playback.playEpisode(const EpisodeStep(id: 'e2', title: 'Episode 2'));
      await player.lists(const [AudioTrack('1', null, 'jpn'), AudioTrack('2', null, 'eng')], subtitles: const [englishSubtitles]);
      expect(player.audioSet, ['1'], reason: 'Japanese, as picked, though the PC prefers English');
      expect(player.subtitleSet, ['no'], reason: 'subtitles stay off, as picked');

      // An episode without the language picked starts with the PC's preferences.
      player.audioSet.clear();
      player.subtitleSet.clear();
      await playback.playEpisode(const EpisodeStep(id: 'e3', title: 'Episode 3'));
      await player.lists(const [AudioTrack('1', null, 'rus'), AudioTrack('2', null, 'eng')], subtitles: const [englishSubtitles]);
      expect(player.audioSet, ['2']);

      await playback.stop(viewing: viewing);
      player.audioSet.clear();
      player.subtitleSet.clear();
      playback.startViewing();
      await playback.watch('e4');
      await player.lists(const [english, japanese], subtitles: const [englishSubtitles]);
      expect(player.audioSet, ['1']);
      expect(player.subtitleSet, ['3']);
      playback.dispose();
    });

    test("subtitles carry on to the next episode's conversion: the PC hears their language, and an older PC's are switched", () async {
      Map<String, dynamic> subtitled(String id, int? subtitle) => {
        ...converted(id, 0),
        'subtitleTracks': [
          {'index': 0, 'language': 'eng', 'title': 'Full', 'codec': 'subrip', 'default': true, 'forced': false, 'burn': false},
          {'index': 1, 'language': 'rus', 'title': null, 'codec': 'subrip', 'default': false, 'forced': false, 'burn': false},
        ],
        'subtitleTrack': subtitle,
      };
      final pc = link();
      final player = _FakePlayer();
      final playback = PhonePlayback(link: pc, createPlayer: () => player, loadSubtitle: (player, resource, source) async => 'x${source.index}');
      pc.answer = (type, fields) async => subtitled(fields['id'] as String, 0);
      await playback.watch('e1', quality: '480p');
      await player.lists(const [AudioTrack('1', null, null)]);
      await playback.chooseSubtitle(playback.subtitleTracks[1]);
      expect(pc.asked, hasLength(1), reason: 'a file is shown without converting again');

      // A PC that hears the language starts the next episode with them: nothing more is asked.
      pc.answer = (type, fields) async => subtitled('e2', fields['subtitleLanguage'] == 'ru' ? 1 : 0);
      await playback.playEpisode(const EpisodeStep(id: 'e2', title: 'Episode 2'));
      expect(pc.asked.last.$2, containsPair('subtitleLanguage', 'ru'));
      expect(pc.asked.last.$2.containsKey('subtitle'), isFalse, reason: "another file's tracks have places of their own");
      await player.lists(const [AudioTrack('1', null, null)]);
      await pumpEventQueue();
      expect(pc.asked, hasLength(2));
      expect((await playback.selectedTracks()).subtitle, '2');

      // An older PC starts it with its preferred ones; the phone shows the ones picked instead.
      pc.answer = (type, fields) async => subtitled('e3', 0);
      await playback.playEpisode(const EpisodeStep(id: 'e3', title: 'Episode 3'));
      await player.lists(const [AudioTrack('1', null, null)]);
      await pumpEventQueue();
      expect(pc.asked, hasLength(3));
      expect((await playback.selectedTracks()).subtitle, '2');

      // Turned off, the next episode asks for none.
      await playback.chooseSubtitle(null);
      pc.answer = (type, fields) async => subtitled('e4', fields['subtitle'] == -1 ? null : 0);
      await playback.playEpisode(const EpisodeStep(id: 'e4', title: 'Episode 4'));
      expect(pc.asked.last.$2, containsPair('subtitle', -1));
      expect(pc.asked.last.$2.containsKey('subtitleLanguage'), isFalse);
      await player.lists(const [AudioTrack('1', null, null)]);
      await pumpEventQueue();
      expect(pc.asked, hasLength(4));
      expect((await playback.selectedTracks()).subtitle, isNull);
      playback.dispose();
    });

    test('the phone finds the carried track as the PC does, so a PC that heard it is not asked again', () async {
      expect(PhonePlayback.trackTitle('Full - [English]'), 'Full');
      expect(PhonePlayback.trackTitle('Track 3'), isNull);
      expect(PhonePlayback.trackTitle('  '), isNull);
      Map<String, dynamic> two(String id, List<Map<String, dynamic>> audio, int track) =>
          {...converted(id, track), 'audioTracks': audio};
      final pc = link();
      final player = _FakePlayer();
      final playback = PhonePlayback(link: pc, createPlayer: () => player);
      pc.answer = (type, fields) async => two('e1', [
        {'index': 0, 'language': 'jpn', 'title': null},
        {'index': 1, 'language': 'eng', 'title': null},
      ], fields['audio'] as int? ?? 0);
      await playback.watch('e1', quality: '480p');
      await player.lists(const [AudioTrack('1', null, null)]);
      await playback.chooseAudio(playback.audioTracks[1]);
      expect(pc.asked, hasLength(2));

      // An untitled English track picked: the PC takes the first English one, here a titled one, and that is the one.
      pc.answer = (type, fields) async => two('e2', [
        {'index': 0, 'language': 'eng', 'title': 'Commentary'},
        {'index': 1, 'language': 'eng', 'title': null},
      ], 0);
      await playback.playEpisode(const EpisodeStep(id: 'e2', title: 'Episode 2'));
      expect(pc.asked.last.$2.containsKey('audioTitle'), isFalse);
      await player.lists(const [AudioTrack('1', null, null)]);
      await pumpEventQueue();
      expect(pc.asked, hasLength(3));
      playback.dispose();
    });

    test('from an older PC, carried audio and subtitles are both asked for, the subtitles once the new audio plays', () async {
      Map<String, dynamic> both(String id, int audio, int? subtitle) => {
        ...converted(id, audio),
        'subtitleTracks': [
          {'index': 0, 'language': 'eng', 'title': 'Full', 'codec': 'subrip', 'default': true, 'forced': false, 'burn': false},
          {'index': 1, 'language': 'rus', 'title': null, 'codec': 'subrip', 'default': false, 'forced': false, 'burn': false},
          {'index': 2, 'language': 'jpn', 'title': 'Signs', 'codec': 'ass', 'default': false, 'forced': false, 'burn': true},
        ],
        'subtitleTrack': subtitle,
      };
      final pc = link();
      final player = _FakePlayer();
      final playback = PhonePlayback(link: pc, createPlayer: () => player, loadSubtitle: (player, resource, source) async => 'x${source.index}');
      pc.answer = (type, fields) async => both(fields['id'] as String, fields['audio'] as int? ?? 0, 0);
      await playback.watch('e1', quality: '480p');
      await player.lists(const [AudioTrack('1', null, null)]);
      await playback.chooseAudio(playback.audioTracks[1]);
      await player.lists(const [AudioTrack('1', null, null)]);
      await playback.chooseSubtitle(playback.subtitleTracks[1]);
      expect(pc.asked, hasLength(2));

      // An older PC answers with its own preferences, whatever the phone names, and keeps an audio track asked for.
      pc.answer = (type, fields) async => both('e2', fields['audio'] as int? ?? 0, 0);
      await playback.playEpisode(const EpisodeStep(id: 'e2', title: 'Episode 2'));
      await player.lists(const [AudioTrack('1', null, null)]);
      await pumpEventQueue();
      expect(pc.asked, hasLength(4));
      expect(pc.asked.last.$2, containsPair('audio', 1));
      await player.lists(const [AudioTrack('1', null, null)]);
      await pumpEventQueue();
      expect(pc.asked, hasLength(4), reason: 'subtitles sent as a file are shown without converting again');
      final selected = await playback.selectedTracks();
      expect((selected.audio, selected.subtitle), ('2', '2'));

      // Subtitles the PC would have to draw in are left as it started, rather than converted again.
      pc.answer = (type, fields) async => both('e2', fields['audio'] as int? ?? 0, fields['subtitle'] as int? ?? 0);
      await playback.chooseSubtitle(playback.subtitleTracks[2]);
      expect(pc.asked.last.$2, containsPair('subtitle', 2));
      final asked = pc.asked.length;
      pc.answer = (type, fields) async => both('e3', fields['audio'] as int? ?? 0, 0);
      await playback.playEpisode(const EpisodeStep(id: 'e3', title: 'Episode 3'));
      await player.lists(const [AudioTrack('1', null, null)]);
      await pumpEventQueue();
      await player.lists(const [AudioTrack('1', null, null)]);
      await pumpEventQueue();
      expect(pc.asked.skip(asked + 1).map((a) => a.$2['subtitle']), everyElement(isNull));
      playback.dispose();
    });

    test('a video converted anyway has its next episode converted anyway too', () async {
      final pc = link();
      final playback = PhonePlayback(link: pc, createPlayer: () => _FakePlayer());
      pc.answer = (type, fields) async => {...file(fields['id'] as String), 'convertible': true};
      await playback.watch('e1');
      await playback.changeQuality('480p');
      pc.answer = (type, fields) async => converted(fields['id'] as String, 0);
      await playback.convertAnyway('480p');
      await playback.playEpisode(const EpisodeStep(id: 'e2', title: 'Episode 2'));
      expect(pc.asked.last.$2, allOf(containsPair('id', 'e2'), containsPair('quality', '480p'), containsPair('convertAnyway', true)));
      // Another quality picked by hand is that quality only.
      pc.answer = (type, fields) async => file(fields['id'] as String);
      await playback.changeQuality('original');
      await playback.playEpisode(const EpisodeStep(id: 'e3', title: 'Episode 3'));
      expect(pc.asked.last.$2, containsPair('quality', 'original'));
      expect(pc.asked.last.$2.containsKey('convertAnyway'), isFalse);
      playback.dispose();
    });
  });

  group("a conversion's subtitles", () {
    // An SRT track and an ASS one with fonts of its own, which the PC can only draw into the picture.
    Map<String, dynamic> converted(String quality, int? subtitle) => {
      'type': 'stream', 'id': 'film', 'kind': 'hls', 'streamId': 'a' * 32, 'segments': 10, 'segmentMs': 4000, 'durationMs': 40000,
      'quality': quality, 'qualities': ['original', '720p', '480p'],
      'audioTracks': [{'index': 0, 'language': 'jpn', 'codec': 'aac', 'layout': 'stereo'}],
      'audioTrack': 0,
      'subtitleTracks': [
        {'index': 0, 'language': 'eng', 'title': 'Full', 'codec': 'subrip', 'default': true, 'forced': false, 'burn': false},
        {'index': 1, 'language': 'eng', 'title': 'Signs', 'codec': 'ass', 'default': false, 'forced': false, 'burn': true},
        {'index': 2, 'language': 'rus', 'title': null, 'codec': 'subrip', 'default': false, 'forced': false, 'burn': false},
      ],
      'subtitleTrack': subtitle,
    };
    final piece = 'a' * 32;

    // Reads subtitles as libmpv would get them: each file has libmpv's id x<index>. [read]: the resources read.
    Future<(_FakePlayer, PhonePlayback, FakeRemoteLink, List<String>)> watching(int? subtitle, {bool fails = false}) async {
      final pc = link();
      final player = _FakePlayer();
      final read = <String>[];
      final playback = PhonePlayback(
        link: pc,
        createPlayer: () => player,
        loadSubtitle: (player, resource, source) async {
          read.add(resource);
          return fails ? null : 'x${source.index}';
        },
      );
      pc.answer = (type, fields) async => converted('480p', subtitle);
      await playback.watch('film', quality: '480p');
      // libmpv has the stream open.
      await player.lists(const [AudioTrack('1', null, null)]);
      return (player, playback, pc, read);
    }

    test("lists the file's tracks, and shows the one the PC picked from a file once the stream is open", () async {
      final (player, playback, pc, read) = await watching(0);
      expect(pc.asked.single.$2.containsKey('subtitle'), isFalse, reason: "the PC's preferences pick");
      expect(playback.subtitleTracks.map((t) => (t.id, t.language, t.title)), [('1', 'eng', 'Full'), ('2', 'eng', 'Signs'), ('3', 'rus', null)]);
      expect(read, ['subtitle/$piece/0']);
      expect(player.subtitleSet.last, 'x0');
      expect((await playback.selectedTracks()).subtitle, '1');

      // Another file is read and shown at once, without asking the PC to convert again; one read already isn't read again.
      await playback.chooseSubtitle(playback.subtitleTracks[2]);
      expect(pc.asked, hasLength(1));
      expect(read, hasLength(2));
      expect((await playback.selectedTracks()).subtitle, '3');
      await playback.chooseSubtitle(playback.subtitleTracks[0]);
      expect(read, hasLength(2));
      expect((await playback.selectedTracks()).subtitle, '1');
      await playback.chooseSubtitle(null);
      expect(pc.asked, hasLength(1));
      expect((await playback.selectedTracks()).subtitle, isNull);
      playback.dispose();
    });

    test('subtitles drawn into the picture take another conversion from where the video is, to turn on and to turn off', () async {
      final (player, playback, pc, read) = await watching(null);
      expect(read, isEmpty);
      player.positionMs = 61000;
      player.positions.add(const Duration(milliseconds: 61000));
      await pumpEventQueue();
      final answer = Completer<Map<String, dynamic>>();
      pc.answer = (type, fields) => answer.future;
      final switching = playback.chooseSubtitle(playback.subtitleTracks[1]);
      await pumpEventQueue();
      expect(pc.asked.last.$2, containsPair('subtitle', 1));
      expect(pc.asked.last.$2, containsPair('quality', '480p'));
      expect(pc.asked.last.$2, containsPair('audio', 0));
      expect(playback.pending.value?.subtitle, '2', reason: 'the menus tick the subtitles on their way');
      expect(playback.pending.value?.label, 'Switching to English subtitles…');
      // Another quality waits for them.
      await playback.changeQuality('720p');
      expect(pc.asked, hasLength(2));
      expect(playback.notice.value, 'Wait for the switch to English subtitles to finish, then pick the quality.');
      answer.complete(converted('480p', 1));
      await switching;
      expect(player.opened.last.start, const Duration(milliseconds: 61000));
      expect(playback.pending.value, isNull);
      expect((await playback.selectedTracks()).subtitle, '2');
      // Drawn in, they need no file.
      await player.lists(const [AudioTrack('1', null, null)]);
      expect(read, isEmpty);

      // Another quality keeps them; a file track picked now takes them out of the picture first.
      pc.answer = (type, fields) async => converted('720p', 1);
      await playback.changeQuality('720p');
      expect(pc.asked.last.$2, containsPair('subtitle', 1));
      pc.answer = (type, fields) async => converted('720p', 2);
      await playback.chooseSubtitle(playback.subtitleTracks[2]);
      expect(pc.asked.last.$2, containsPair('subtitle', 2));
      await player.lists(const [AudioTrack('1', null, null)]);
      expect(read, ['subtitle/$piece/2']);
      expect((await playback.selectedTracks()).subtitle, '3');

      // Turned off from the picture, the PC converts without them.
      pc.answer = (type, fields) async => converted('720p', 1);
      await playback.chooseSubtitle(playback.subtitleTracks[1]);
      final off = Completer<Map<String, dynamic>>();
      pc.answer = (type, fields) => off.future;
      final turningOff = playback.chooseSubtitle(null);
      await pumpEventQueue();
      expect(pc.asked.last.$2, containsPair('subtitle', -1));
      expect(playback.pending.value?.label, 'Turning subtitles off…');
      off.complete(converted('720p', null));
      await turningOff;
      expect((await playback.selectedTracks()).subtitle, isNull);
      playback.dispose();
    });

    test('subtitles not picked by hand are left to the PC for another quality, and a new video', () async {
      final (_, playback, pc, _) = await watching(0);
      pc.answer = (type, fields) async => converted('720p', 0);
      await playback.changeQuality('720p');
      expect(pc.asked.last.$2.containsKey('subtitle'), isFalse);
      await playback.chooseSubtitle(null);
      await playback.changeQuality('480p');
      expect(pc.asked.last.$2, containsPair('subtitle', -1), reason: 'turned off by hand, they stay off');
      pc.answer = (type, fields) async => {...converted('480p', 0), 'id': 'next'};
      await playback.watch('next', quality: '480p');
      expect(pc.asked.last.$2.containsKey('subtitle'), isFalse);
      playback.dispose();
    });

    test("a pick the player refuses, as while another quality is on its way, leaves the PC's subtitles loading", () async {
      final pc = link();
      final player = _FakePlayer();
      final file = Completer<String?>();
      final playback = PhonePlayback(link: pc, createPlayer: () => player, loadSubtitle: (player, resource, source) => file.future);
      pc.answer = (type, fields) async => converted('480p', 0);
      await playback.watch('film', quality: '480p');
      await player.lists(const [AudioTrack('1', null, null)]);
      final quality = Completer<Map<String, dynamic>>();
      pc.answer = (type, fields) => quality.future;
      final switching = playback.changeQuality('720p');
      await pumpEventQueue();
      await playback.chooseSubtitle(playback.subtitleTracks[2]);
      expect(playback.notice.value, 'Wait for the switch to 720p to finish, then pick the subtitles.');
      file.complete('x0');
      await pumpEventQueue();
      expect(player.subtitleSet.last, 'x0', reason: 'the refused pick replaced nothing');
      quality.completeError(const RemoteRequestException('busy', 'The PC is busy.'));
      await switching;
      expect((await playback.selectedTracks()).subtitle, '1');
      playback.dispose();
    });

    test("subtitles the PC couldn't draw into the picture say so, and are off from then on", () async {
      final (player, playback, pc, _) = await watching(0);
      // A file track picked by hand first: the drawn-in pick that fails replaces it.
      await playback.chooseSubtitle(playback.subtitleTracks[2]);
      pc.answer = (type, fields) async => converted('480p', null);
      await playback.chooseSubtitle(playback.subtitleTracks[1]);
      expect(pc.asked.last.$2, containsPair('subtitle', 1));
      expect(playback.notice.value, "The PC couldn't draw those subtitles into the picture, so they are off.");
      await player.lists(const [AudioTrack('1', null, null)]);
      expect((await playback.selectedTracks()).subtitle, isNull);
      pc.answer = (type, fields) async => converted('720p', null);
      await playback.changeQuality('720p');
      expect(pc.asked.last.$2, containsPair('subtitle', -1), reason: 'off, as the menu shows');
      playback.dispose();
    });

    test("subtitles that can't be read from the PC say so", () async {
      final (player, playback, _, read) = await watching(0, fails: true);
      expect(read, hasLength(1));
      expect(player.subtitleSet, isEmpty);
      expect(playback.notice.value, "The subtitles couldn't be loaded from the PC.");
      playback.dispose();
    });

    test('from an older PC, the player lists what libmpv has', () async {
      final pc = link();
      final playback = PhonePlayback(link: pc, createPlayer: () => _FakePlayer());
      pc.answer = (type, fields) async => {...converted('480p', null)}..remove('subtitleTracks')..remove('subtitleTrack');
      await playback.watch('film', quality: '480p');
      expect(playback.stream?.sourceSubtitles, isNull);
      expect(playback.subtitleTracks, isEmpty);
      playback.dispose();
    });
  });

  test('Watch here left while it waits for the link asks nothing once the link is back: the PC plays on', () async {
    final pc = FakeRemoteLink(pcName: 'Study', status: const LinkStatus(LinkPhase.linking))..offered = const {'watch'};
    pc.answer = (type, fields) async => {'type': 'stream', 'id': 'film', 'kind': 'file', 'resource': 'file/film', 'length': 10};
    final playback = PhonePlayback(link: pc, createPlayer: () => _FakePlayer());
    final viewing = playback.startViewing();
    final opening = playback.watch('film', takeOver: true);
    await pumpEventQueue();
    // Back on the Opening screen.
    playback.cancelOpening(viewing);
    pc.status = const LinkStatus(LinkPhase.connected);
    expect(await opening, isFalse);
    expect(pc.asked, isEmpty);
    playback.dispose();
  });

  test('a stream lost while the app is away waits for its return rather than ending in an error', () {
    fakeAsync((async) {
      final pc = link();
      final player = _FakePlayer()..durationMs = 600000;
      final playback = PhonePlayback(link: pc, createPlayer: () => player);
      pc.answer = (type, fields) async => {'type': 'stream', 'id': 'film', 'kind': 'file', 'resource': 'file/film', 'length': 1000, 'durationMs': 600000};
      unawaited(playback.watch('film'));
      async.flushMicrotasks();
      player.positionMs = 61000;
      player.positions.add(const Duration(milliseconds: 61000));
      async.flushMicrotasks();
      unawaited(playback.background());
      async.flushMicrotasks();
      // Without the background service the link goes after 30 seconds, and the stream with it.
      pc.status = const LinkStatus(LinkPhase.idle);
      playback.proxy.onLost!(playback.stream!);
      async.elapse(const Duration(minutes: 10));
      expect(playback.phase, PhonePlaybackPhase.playing, reason: 'no error waits on return');
      unawaited(playback.foreground());
      pc.status = const LinkStatus(LinkPhase.connected);
      async.elapse(const Duration(seconds: 1));
      expect(pc.asked.where((a) => a.$1 == 'watch'), hasLength(2), reason: 'it asks again once back');
      playback.dispose();
    });
  });

  test("the place one video stalled at isn't the next video's end: running out of data there is a stall", () async {
    final pc = link();
    final player = _FakePlayer()..durationMs = 600000;
    final playback = PhonePlayback(link: pc, createPlayer: () => player);
    Map<String, dynamic> stream(String id) => {'type': 'stream', 'id': id, 'kind': 'file', 'resource': 'file/$id', 'length': 1000, 'durationMs': 600000};
    pc.answer = (type, fields) async => stream(fields['id'] as String);
    await playback.watch('e1');
    player.positionMs = 61000;
    player.positions.add(const Duration(milliseconds: 61000));
    await pumpEventQueue();
    // e1 stalls at 1:01 and is asked for again; meanwhile the user opens e2.
    pc.answer = (type, fields) => fields['id'] == 'e1' ? Completer<Map<String, dynamic>>().future : Future.value(stream('e2'));
    playback.proxy.onLost!(playback.stream!);
    await pumpEventQueue();
    await playback.watch('e2');
    player.positionMs = 61500;
    player.positions.add(const Duration(milliseconds: 61500));
    await pumpEventQueue();
    player.completes.add(true);
    await pumpEventQueue();
    expect(pc.told.where((t) => t.$1 == 'progress' && t.$2['id'] == 'e2' && t.$2['ended'] == true), isEmpty);
    expect(pc.asked.last.$2['id'], 'e2', reason: 'e2 is asked for again from where it stopped');
    playback.dispose();
  });

  test('another quality starts where the video is when it is ready, not where it was when asked for', () async {
    final pc = link();
    final player = _FakePlayer()..durationMs = 600000;
    final playback = PhonePlayback(link: pc, createPlayer: () => player);
    pc.answer = (type, fields) async => {'type': 'stream', 'id': 'film', 'kind': 'file', 'resource': 'file/film', 'length': 1000, 'durationMs': 600000, 'qualities': ['original', '720p']};
    await playback.watch('film');
    player.positionMs = 61000;
    player.positions.add(const Duration(milliseconds: 61000));
    await pumpEventQueue();
    final answer = Completer<Map<String, dynamic>>();
    pc.answer = (type, fields) => answer.future;
    final switching = playback.changeQuality('720p');
    await pumpEventQueue();
    expect(pc.asked.last.$2['quality'], '720p');
    // The PC takes 9 seconds to get it ready; the old stream plays on meanwhile.
    player.positionMs = 70000;
    player.positions.add(const Duration(milliseconds: 70000));
    await pumpEventQueue();
    answer.complete({'type': 'stream', 'id': 'film', 'kind': 'hls', 'streamId': 'a' * 32, 'segments': 150, 'segmentMs': 4000, 'durationMs': 600000, 'quality': '720p', 'qualities': ['original', '720p']});
    await switching;
    expect(player.opened.last.start, const Duration(milliseconds: 70000));
    playback.dispose();
  });

  group('another quality of a video that plays', () {
    Map<String, dynamic> converted(String quality) => {
      'type': 'stream', 'id': 'film', 'kind': 'hls', 'streamId': quality, 'segments': 150, 'segmentMs': 4000, 'durationMs': 600000,
      'quality': quality, 'qualities': ['original', '720p', '480p'],
    };

    // A video playing at 61 s of a 480p conversion, read through the proxy from a PC that has the 720p conversion's
    // pieces in [pieces].
    // [converting]: how many reads the PC answers that a piece is still being converted.
    Future<(PhonePlayback, _FakePlayer, FakePc, Completer<Map<String, dynamic>>)> playing(List<int> pieces, {int converting = 0}) async {
      final pc = link();
      final media = FakePc({for (final index in pieces) 'stream/720p/$index': pattern(5000 + index)}, busyFirst: converting);
      final player = _FakePlayer()..durationMs = 600000;
      pc.mediaReader = media.reader;
      final playback = PhonePlayback(link: pc, createPlayer: () => player);
      addTearDown(playback.dispose);
      pc.answer = (type, fields) async => converted('480p');
      await playback.watch('film', quality: '480p');
      player.positionMs = 61000;
      player.positions.add(const Duration(milliseconds: 61000));
      await pumpEventQueue();
      final answer = Completer<Map<String, dynamic>>();
      pc.answer = (type, fields) => answer.future;
      return (playback, player, media, answer);
    }

    List<String> read(FakePc media) => [for (final m in media.sent) if (m['type'] == 'read') m['resource'] as String];

    test('plays the old stream on until the new one has its pieces, then opens it at the start of a piece', () async {
      final (playback, player, media, answer) = await playing([0, 1, 17, 18]);
      final switching = playback.changeQuality('720p');
      await pumpEventQueue();
      answer.complete(converted('720p'));
      // The new stream's first two pieces (libmpv reads them to learn what it holds) and the piece ahead of the old
      // stream are read; nothing opens yet.
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(read(media), containsAll(['stream/720p/0', 'stream/720p/1', 'stream/720p/17']));
      expect(player.opened, hasLength(1), reason: 'the old stream plays on');
      expect(playback.pending.value?.quality, '720p');
      // The old stream gets near the piece's start (68 s); the new one opens right there.
      player.positionMs = 67000;
      player.positions.add(const Duration(milliseconds: 67000));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(player.opened, hasLength(1));
      player.positionMs = 67650;
      player.positions.add(const Duration(milliseconds: 67650));
      await switching;
      expect(player.opened.last.start, const Duration(milliseconds: 68000));
      expect(player.openedPlaying.last, isTrue);
      expect(playback.pending.value, isNull);
      expect(playback.stream?.quality, '720p');
    });

    test("the old stream's reads failing while it plays on start no recovery: the PC let it go for the new one", () async {
      final (playback, player, _, answer) = await playing([0, 1, 17, 18]);
      final pc = playback.link as FakeRemoteLink;
      final switching = playback.changeQuality('720p');
      await pumpEventQueue();
      answer.complete(converted('720p'));
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final asked = pc.asked.length;
      // The old conversion's next piece is gone on the PC.
      playback.proxy.onLost!(playback.stream!);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(pc.asked, hasLength(asked), reason: 'no watch asked again at the old quality');
      player.positionMs = 67650;
      player.positions.add(const Duration(milliseconds: 67650));
      await switching;
      expect(player.opened.last.start, const Duration(milliseconds: 68000));
      expect(playback.stream?.quality, '720p');
    });

    test('a piece the old stream got to first is passed for the next one', () async {
      final (playback, player, media, answer) = await playing([0, 1, 17, 18, 19]);
      final switching = playback.changeQuality('720p');
      await pumpEventQueue();
      // The old stream is past 68 s by the time the answer comes.
      player.positionMs = 67900;
      player.positions.add(const Duration(milliseconds: 67900));
      answer.complete(converted('720p'));
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(player.opened, hasLength(1));
      player.positionMs = 71700;
      player.positions.add(const Duration(milliseconds: 71700));
      await switching;
      expect(player.opened.last.start, const Duration(milliseconds: 72000));
    });

    test('a seek back while the old stream plays on aims at a piece ahead of where it is now', () async {
      final (playback, player, media, answer) = await playing([0, 1, 9, 10, 17, 18]);
      final switching = playback.changeQuality('720p');
      await pumpEventQueue();
      answer.complete(converted('720p'));
      await Future<void>.delayed(const Duration(milliseconds: 300));
      player.positionMs = 30000;
      player.positions.add(const Duration(milliseconds: 30000));
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(player.opened, hasLength(1));
      expect(read(media), contains('stream/720p/9'));
      player.positionMs = 35650;
      player.positions.add(const Duration(milliseconds: 35650));
      await switching;
      expect(player.opened.last.start, const Duration(milliseconds: 36000));
    });

    test("paused meanwhile, or pieces the PC can't give, it opens where the old stream is, as before", () async {
      final (playback, player, _, answer) = await playing([0, 1, 17, 18], converting: 1000);
      final switching = playback.changeQuality('720p');
      await pumpEventQueue();
      answer.complete(converted('720p'));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(player.opened, hasLength(1), reason: 'still reading');
      player.positionMs = 62000;
      await player.pause();
      await switching;
      expect(player.opened.last.start, const Duration(milliseconds: 62000));
      expect(player.openedPlaying.last, isFalse, reason: 'paused by hand, it stays paused');

      final (gone, goneplayer, _, goneAnswer) = await playing([0]);
      final missing = gone.changeQuality('720p');
      await pumpEventQueue();
      goneAnswer.complete(converted('720p'));
      await missing;
      expect(goneplayer.opened.last.start, const Duration(milliseconds: 61000), reason: 'piece 1 is gone: no waiting');
    });

    test('another quality asked for while the old stream plays on replaces the one on its way', () async {
      final (playback, player, media, answer) = await playing([0, 1, 17, 18]);
      final first = playback.changeQuality('720p');
      await pumpEventQueue();
      answer.complete(converted('720p'));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final pc = playback.link as FakeRemoteLink;
      pc.answer = (type, fields) async => {...converted('480p'), 'streamId': 'other'};
      final second = playback.changeQuality('480p');
      await first;
      await second;
      expect(player.opened.map((m) => m.uri).toSet(), hasLength(2), reason: 'the first quality never opened');
      expect(playback.stream?.streamId, 'other');
      expect(media.sent, isNotEmpty);
    });

    test("a conversion's first pieces are on their way as soon as the PC has answered, before the player asks", () async {
      final pc = link();
      final media = FakePc({for (final index in [0, 1, 20, 21]) 'stream/720p/$index': pattern(5000 + index)});
      final player = _FakePlayer()..durationMs = 600000;
      pc.mediaReader = media.reader;
      final playback = PhonePlayback(link: pc, createPlayer: () => player);
      addTearDown(playback.dispose);
      // The PC's resume point is 1:21, in piece 20.
      pc.answer = (type, fields) async => {...converted('720p'), 'positionMs': 81000};
      await playback.watch('film');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(player.opened.single.start, const Duration(milliseconds: 81000));
      // The player here never reads anything: the first two pieces, which libmpv reads wherever it opens, and then the
      // piece it starts at were asked for it.
      final asked = read(media);
      expect(asked, containsAll(['stream/720p/0', 'stream/720p/1', 'stream/720p/20', 'stream/720p/21']));
      expect(asked.indexOf('stream/720p/20'), greaterThan(asked.lastIndexOf('stream/720p/1')), reason: 'the first two first');
      expect(asked, isNot(contains('stream/720p/2')));
    });
  });

  test('Continue on TV follows the newly selected queue or show instead of the original stream queue', () async {
    final pc = link();
    final player = _FakePlayer()..durationMs = 600000;
    final playback = PhonePlayback(link: pc, createPlayer: () => player);
    addTearDown(pc.dispose);
    addTearDown(playback.dispose);
    pc.answer = (type, fields) async => {
      'type': 'stream',
      'id': 'episode',
      'kind': 'file',
      'resource': 'file/episode',
      'length': 1000,
      'durationMs': 600000,
      'queue': {'id': 'prior', 'name': 'Previous', 'index': 3},
    };
    await playback.watch('episode');
    expect(playback.followed?.id, 'prior');
    final target = {'id': 'display', 'name': 'TV', 'session': 'current'};
    pc.tv.targets = [target];
    pc.tv.choose(target);
    pc.answer = (type, fields) async => type == 'tv-command'
        ? {'target': 'current'}
        : {
            'targets': [target],
          };
    const entries = [LibraryEntry(id: 'episode', title: 'Pilot', index: 2)];
    playback.followList(null, entries);
    await playback.continueOnTv();
    playback.followList(const QueueRef(id: 'later', name: 'New'), entries);
    await playback.continueOnTv();
    final plays = pc.asked.where((a) => a.$1 == 'tv-command').map((a) => a.$2['value'] as Map).toList();
    expect(plays.first.containsKey('queue'), isFalse);
    expect(plays.last['queue'], {'id': 'later', 'index': 2});
    await playback.stop();
  });

  test('Continue on TV keeps the paused phone if startup fails and sends the actual position on retry', () async {
    final pc = link();
    final player = _FakePlayer()..durationMs = 600000;
    final playback = PhonePlayback(link: pc, createPlayer: () => player);
    addTearDown(pc.dispose);
    addTearDown(playback.dispose);
    pc.answer = (type, fields) async => {'type': 'stream', 'id': 'film', 'kind': 'file', 'resource': 'file/film', 'length': 1000, 'durationMs': 600000};
    await playback.watch('film');
    player.positionMs = 61000;
    player.positions.add(const Duration(milliseconds: 61000));
    await pumpEventQueue();
    final target = {'id': 'display', 'name': 'TV', 'session': 'current'};
    pc.tv.targets = [target];
    pc.tv.choose(target);
    pc.answer = (type, fields) async => throw const RemoteRequestException('tv', 'No playback');
    await expectLater(playback.continueOnTv(), throwsA(isA<RemoteRequestException>()));
    expect(player.playing, isFalse);
    expect(playback.stream?.id, 'film');
    final started = Completer<Map<String, dynamic>>();
    pc.answer = (type, fields) async => type == 'tv-command' ? started.future : {'targets': [target]};
    final moving = playback.continueOnTv();
    await pumpEventQueue();
    expect(pc.asked.last.$1, 'tv-command');
    expect(pc.asked.last.$2['value'], {'id': 'film', 'positionMs': 61000});
    expect(playback.active, isTrue);
    started.complete({'target': 'current'});
    await moving;
    await playback.stop();
    expect(playback.active, isFalse);
    expect(pc.sent, isEmpty);
  });

  test('Continue on PC: the stream the PC ends before it answers asks for nothing again', () async {
    final pc = link();
    final player = _FakePlayer()..durationMs = 600000;
    final playback = PhonePlayback(link: pc, createPlayer: () => player);
    pc.answer = (type, fields) async => {'type': 'stream', 'id': 'film', 'kind': 'file', 'resource': 'file/film', 'length': 1000, 'durationMs': 600000};
    await playback.watch('film');
    player.positionMs = 61000;
    player.positions.add(const Duration(milliseconds: 61000));
    await pumpEventQueue();
    final played = Completer<Map<String, dynamic>>();
    pc.answer = (type, fields) => type == 'play' ? played.future : Future.value({'type': 'stream', 'id': 'film', 'kind': 'file', 'resource': 'file/film', 'length': 1000});
    final handing = playback.continueOnPc();
    await pumpEventQueue();
    // The PC ends the phone's stream, then answers.
    playback.proxy.onLost!(playback.stream!);
    await pumpEventQueue();
    played.complete({'type': 'done'});
    expect(await handing, isNull);
    await pumpEventQueue();
    expect(pc.asked.map((a) => a.$1), ['watch', 'play']);
    playback.dispose();
  });

  group('a paused video', () {
    Map<String, dynamic> file() => {
      'type': 'stream', 'id': 'film', 'kind': 'file', 'resource': 'file/film', 'length': 1000, 'durationMs': 600000,
      'qualities': ['original', '720p'],
    };
    Map<String, dynamic> converted() => {
      'type': 'stream', 'id': 'film', 'kind': 'hls', 'streamId': 'a' * 32, 'segments': 150, 'segmentMs': 4000, 'durationMs': 600000,
      'quality': '720p', 'qualities': ['original', '720p'],
    };

    test('stays paused through another quality; a playing one plays on', () async {
      final pc = link();
      final player = _FakePlayer();
      final playback = PhonePlayback(link: pc, createPlayer: () => player);
      pc.answer = (type, fields) async => file();
      await playback.watch('film');
      expect(player.openedPlaying.single, isTrue);
      await player.pause();
      pc.answer = (type, fields) async => converted();
      await playback.changeQuality('720p');
      expect(player.openedPlaying.last, isFalse, reason: 'paused by hand, it stays paused');
      await player.play();
      pc.answer = (type, fields) async => file();
      await playback.changeQuality('original');
      expect(player.openedPlaying.last, isTrue);
      playback.dispose();
    });

    test('stays paused through a recovery of its stream', () async {
      final pc = link();
      final player = _FakePlayer()..durationMs = 600000;
      final playback = PhonePlayback(link: pc, createPlayer: () => player);
      pc.answer = (type, fields) async => file();
      await playback.watch('film');
      player.positionMs = 61000;
      player.positions.add(const Duration(milliseconds: 61000));
      await player.pause();
      await pumpEventQueue();
      // The PC let the stream go while the video waited paused; the proxy's read fails.
      playback.proxy.onLost!(playback.stream!);
      await pumpEventQueue();
      expect(pc.asked.last.$1, 'watch');
      expect(player.opened, hasLength(2));
      expect(player.openedPlaying.last, isFalse);
      playback.dispose();
    });
  });

  test("closing the picture-in-picture window stops the up-next countdown: nothing starts on the app's return", () async {
    final pc = link();
    final player = _FakePlayer()..durationMs = 600000;
    final playback = PhonePlayback(link: pc, createPlayer: () => player);
    pc.answer = (type, fields) async => {
      'type': 'stream', 'id': 'e1', 'kind': 'file', 'resource': 'file/e1', 'length': 1000, 'durationMs': 600000,
      'next': {'id': 'e2', 'title': 'Episode 2'},
    };
    await playback.watch('e1');
    player.positionMs = 599000;
    player.positions.add(const Duration(milliseconds: 599000));
    player.completes.add(true);
    await pumpEventQueue();
    expect(playback.upNext.value?.step.id, 'e2');
    await playback.pictureInPictureClosed();
    expect(playback.upNext.value, isNull);
    playback.dispose();
  });

  test("the tracks stay listed after the video's end, when libmpv plays it on without listing them again", () async {
    final pc = link();
    final player = _FakePlayer()..durationMs = 600000;
    final playback = PhonePlayback(link: pc, createPlayer: () => player);
    pc.answer = (type, fields) async => {'type': 'stream', 'id': 'film', 'kind': 'file', 'resource': 'file/film', 'length': 1000, 'durationMs': 600000};
    await playback.watch('film');
    await player.lists(const [AudioTrack('1', null, 'jpn'), AudioTrack('2', null, 'eng')]);
    expect(playback.audioTracks, hasLength(2));
    // At the end media_kit empties its lists; Loop one or Previous then plays the same file from the start.
    player.audio = const [];
    player.listed.add(const Tracks());
    await pumpEventQueue();
    expect(playback.audioTracks.map((t) => t.id), ['1', '2']);
    // Let go of, the player lists nothing.
    await playback.stop();
    expect(playback.tracks.audio, isNot(contains(predicate<AudioTrack>((t) => t.id == '1'))));
    playback.dispose();
  });

  group('a file already smaller than the quality picked', () {
    Map<String, dynamic> file({bool convertible = true}) => {
      'type': 'stream', 'id': 'film', 'kind': 'file', 'resource': 'file/film', 'length': 1000, 'extension': '.avi', 'durationMs': 40000,
      'quality': 'original', 'qualities': ['original', '480p'], 'convertible': convertible,
      'note': 'This file is already smaller than 480p would be, so the phone plays it as it is.',
    };
    Map<String, dynamic> converted() => {
      'type': 'stream', 'id': 'film', 'kind': 'hls', 'streamId': 'a' * 32, 'segments': 10, 'segmentMs': 4000, 'durationMs': 40000,
      'quality': '480p', 'qualities': ['original', '480p'], 'audioTracks': [{'index': 0, 'language': null, 'title': null, 'codec': 'mp3', 'layout': 'mono'}],
      'audioTrack': 0,
    };

    test('is offered to convert anyway, and once converted stays converted through a recovery and another track', () async {
      final pc = link();
      final player = _FakePlayer();
      final playback = PhonePlayback(link: pc, createPlayer: () => player);
      pc.answer = (type, fields) async => file(convertible: false);
      await playback.watch('film');
      expect(playback.convertOffer.value, isNull, reason: 'the file was asked for');

      pc.answer = (type, fields) async => file();
      await playback.changeQuality('480p');
      expect(pc.asked.last.$2.containsKey('convertAnyway'), isFalse);
      expect(playback.convertOffer.value?.quality, '480p');

      player.positionMs = 30000;
      player.positions.add(const Duration(milliseconds: 30000));
      await pumpEventQueue();
      pc.answer = (type, fields) async => converted();
      await playback.convertAnyway('480p');
      expect(pc.asked.last.$2, containsPair('convertAnyway', true));
      expect(pc.asked.last.$2, containsPair('quality', '480p'));
      expect(playback.stream?.hls, isTrue);
      expect(player.opened.last.start, const Duration(milliseconds: 30000));
      expect(playback.convertOffer.value, isNull);

      // Another stream of this video, such as after a stall or for another track, is converted anyway too.
      await playback.watch('film', quality: '480p', audio: 0);
      expect(pc.asked.last.$2, containsPair('convertAnyway', true));

      // Another video isn't.
      pc.answer = (type, fields) async => {...file(), 'id': 'other', 'resource': 'file/other'};
      await playback.watch('other', quality: '480p');
      expect(pc.asked.last.$2.containsKey('convertAnyway'), isFalse);
      expect(playback.convertOffer.value, isNull, reason: 'only a quality picked in the player asks');
      playback.dispose();
    });

    test('the same video opened again later, away from home, is not converted anyway unasked', () async {
      final pc = link();
      final playback = PhonePlayback(link: pc, createPlayer: () => _FakePlayer());
      final first = playback.startViewing();
      pc.answer = (type, fields) async => file(convertible: false);
      await playback.watch('film');
      pc.answer = (type, fields) async => file();
      await playback.changeQuality('480p');
      pc.answer = (type, fields) async => converted();
      await playback.convertAnyway('480p');
      expect(pc.asked.last.$2, containsPair('convertAnyway', true));
      await playback.stop(viewing: first);

      pc.answer = (type, fields) async => file();
      playback.startViewing();
      await playback.watch('film');
      expect(pc.asked.last.$2.containsKey('convertAnyway'), isFalse);
      playback.dispose();
    });

    test('convert anyway while another quality is on its way says to wait, and asks nothing', () async {
      final pc = link();
      final playback = PhonePlayback(link: pc, createPlayer: () => _FakePlayer());
      pc.answer = (type, fields) async => file(convertible: false);
      await playback.watch('film');
      final answer = Completer<Map<String, dynamic>>();
      pc.answer = (type, fields) => answer.future;
      final switching = playback.changeQuality('480p');
      await pumpEventQueue();
      final said = <String?>[];
      playback.notice.addListener(() => said.add(playback.notice.value));
      await playback.convertAnyway('480p');
      expect(pc.asked, hasLength(2));
      expect(said.whereType<String>().single, contains('Wait for the switch to finish'));
      answer.complete(file());
      await switching;
      playback.dispose();
    });

    test('declined, the file plays on and nothing more is asked', () async {
      final pc = link();
      final playback = PhonePlayback(link: pc, createPlayer: () => _FakePlayer());
      pc.answer = (type, fields) async => file(convertible: false);
      await playback.watch('film');
      pc.answer = (type, fields) async => file();
      await playback.changeQuality('480p');
      expect(playback.convertOffer.value, isNotNull);
      playback.convertOffer.value = null;
      expect(pc.asked, hasLength(2));
      expect(playback.stream?.hls, isFalse);
      playback.dispose();
    });

    test("a PC that doesn't say the file can be converted offers nothing", () async {
      final pc = link();
      final playback = PhonePlayback(link: pc, createPlayer: () => _FakePlayer());
      pc.answer = (type, fields) async => file(convertible: false);
      await playback.watch('film');
      pc.answer = (type, fields) async => {...file()}..remove('convertible');
      await playback.changeQuality('480p');
      expect(playback.convertOffer.value, isNull);
      playback.dispose();
    });
  });

  group("Android's signals", () {
    Map<String, dynamic> file() => {
      'type': 'stream', 'id': 'film', 'title': 'Low Tide', 'kind': 'file', 'resource': 'file/film', 'length': 1000, 'durationMs': 600000,
    };
    Iterable<Object?> sessions(RecordingAudio audio) => audio.calls.where((c) => c.$1 == 'video').map((c) => c.$2);

    test('a call pauses the video and its end plays it on; ended while the app is away, it waits for the app', () async {
      final pc = link();
      final player = _FakePlayer()..durationMs = 600000;
      final audio = RecordingAudio();
      final playback = PhonePlayback(link: pc, createPlayer: () => player, audio: audio);
      pc.answer = (type, fields) async => file();
      await playback.watch('film');
      await pumpEventQueue();
      expect(audio.user, same(playback));
      expect(audio.requests, 1);
      audio.focusChanged('loss-transient');
      expect(player.playing, isFalse);
      audio.focusChanged('gain');
      expect(player.playing, isTrue);

      audio.focusChanged('loss-transient');
      await playback.background();
      expect(playback.resumesOnReturn, isFalse);
      audio.focusChanged('gain');
      expect(player.playing, isFalse, reason: 'no one sees it');
      expect(playback.resumesOnReturn, isTrue);
      await playback.foreground();
      expect(player.playing, isTrue);
      await playback.stop();
      expect(audio.methods.last, 'release');
      playback.dispose();
    });

    test('a video stopped by closing its small window, or handed to the PC, during a call stays stopped after it', () async {
      final pc = link();
      final player = _FakePlayer()..durationMs = 600000;
      final audio = RecordingAudio();
      final playback = PhonePlayback(link: pc, createPlayer: () => player, audio: audio);
      pc.answer = (type, fields) async => file();
      await playback.watch('film');
      await pumpEventQueue();
      playback.pictureInPictureShown();
      audio.focusChanged('loss-transient');
      expect(player.playing, isFalse);
      await playback.pictureInPictureClosed();
      await playback.background();
      audio.focusChanged('gain');
      expect(playback.resumesOnReturn, isFalse);
      await playback.foreground();
      expect(player.playing, isFalse);

      await player.play();
      audio.playing(playback, true);
      audio.focusChanged('loss-transient');
      pc.answer = (type, fields) async => {'type': type};
      await playback.continueOnPc();
      audio.focusChanged('gain');
      expect(player.playing, isFalse, reason: 'the PC plays it now');
      playback.dispose();
    });

    test('its media session shows it, except while the app is away, and takes its buttons', () async {
      final pc = link();
      final player = _FakePlayer()..durationMs = 600000;
      final audio = RecordingAudio();
      final playback = PhonePlayback(link: pc, createPlayer: () => player, audio: audio);
      pc.answer = (type, fields) async => file();
      await playback.watch('film');
      player.positionMs = 61000;
      player.positions.add(const Duration(milliseconds: 61000));
      await pumpEventQueue();
      expect((sessions(audio).last as Map)['title'], 'Low Tide');

      audio.buttonPressed('pause', null);
      expect(player.playing, isFalse);
      audio.buttonPressed('seek-by', -10000);
      expect(player.positionMs, 51000);
      audio.buttonPressed('seek-to', 700000);
      expect(player.positionMs, 600000, reason: 'not past the end');
      audio.buttonPressed('play', null);
      expect(player.playing, isTrue);

      await playback.background();
      expect(sessions(audio).last, isNull);
      audio.buttonPressed('play', null);
      expect(player.playing, isFalse, reason: 'headset buttons start nothing no one sees');
      await playback.foreground();
      expect(sessions(audio).last, isNotNull);
      playback.dispose();
    });
  });

  test('a refused watch says why', () async {
    final pc = link();
    pc.answer = (type, fields) => Future.error(const RemoteRequestException('gone', 'Its drive may be disconnected.'));
    final playback = PhonePlayback(link: pc, createPlayer: () => Player());
    await playback.watch('film');
    expect(playback.phase, PhonePlaybackPhase.failed);
    expect(playback.error, 'Its drive may be disconnected.');
    playback.dispose();
  });

  group('a quality that follows the link', () {
    Map<String, dynamic> file() => {'type': 'stream', 'id': 'film', 'kind': 'file', 'resource': 'file/film', 'length': 1000, 'durationMs': 600000,
      'qualities': ['original', '720p', '480p']};
    Map<String, dynamic> converted(String quality) => {
      'type': 'stream', 'id': 'film', 'kind': 'hls', 'streamId': 'a' * 32, 'segments': 150, 'segmentMs': 4000, 'durationMs': 600000,
      'quality': quality, 'qualities': ['original', '720p', '480p'],
    };

    test('away from home a video asks for the away quality by name, 720p unless set otherwise; at home the file', () async {
      final pc = link()..status = const LinkStatus(LinkPhase.connected, path: NetworkPath.away);
      final playback = PhonePlayback(link: pc, createPlayer: _FakePlayer.new);
      pc.answer = (type, fields) async => fields['quality'] == 'auto' ? file() : converted(fields['quality'] as String);
      await playback.watch('film');
      expect(pc.asked.last.$2, allOf(containsPair('quality', '720p'), containsPair('network', 'away')));
      playback.awayQuality = '480p';
      await playback.watch('film');
      expect(pc.asked.last.$2, containsPair('quality', '480p'));
      pc.status = const LinkStatus(LinkPhase.connected, path: NetworkPath.home);
      await playback.watch('film');
      expect(pc.asked.last.$2, allOf(containsPair('quality', 'auto'), containsPair('network', 'home')));
      playback.dispose();
    });

    test('a video that started at home moves to the conversion it would have started with away from home', () async {
      final pc = link()..status = const LinkStatus(LinkPhase.connected, path: NetworkPath.home);
      final player = _FakePlayer();
      final playback = PhonePlayback(link: pc, createPlayer: () => player);
      pc.answer = (type, fields) async => fields['quality'] == 'auto' ? file() : converted(fields['quality'] as String);
      await playback.watch('film');
      expect(pc.asked.single.$2, containsPair('network', 'home'));
      player.positionMs = 90000;
      player.positions.add(const Duration(seconds: 90));
      await pumpEventQueue();
      // The Wi-Fi goes, or a VPN comes on: the link comes back through the relay.
      pc.status = const LinkStatus(LinkPhase.connected, path: NetworkPath.relayed);
      await pumpEventQueue();
      expect(pc.asked, hasLength(2));
      expect(pc.asked.last.$2, allOf(containsPair('quality', '720p'), containsPair('network', 'relayed')));
      // Coming home again leaves the conversion alone.
      pc.status = const LinkStatus(LinkPhase.connected, path: NetworkPath.home);
      await pumpEventQueue();
      expect(pc.asked, hasLength(2));
      playback.dispose();
    });

    test("one whose quality was picked by hand, or that is converted already, stays as it is", () async {
      final pc = link()..status = const LinkStatus(LinkPhase.connected, path: NetworkPath.home);
      final playback = PhonePlayback(link: pc, createPlayer: _FakePlayer.new);
      pc.answer = (type, fields) async => fields['quality'] == '480p' ? converted('480p') : file();
      await playback.watch('film');
      await playback.changeQuality('480p');
      pc.status = const LinkStatus(LinkPhase.connected, path: NetworkPath.away);
      await pumpEventQueue();
      expect(pc.asked.map((a) => a.$2['quality']), ['auto', '480p']);
      playback.dispose();
    });

    test('a video that keeps running out of data steps down a quality, and the next episode opens at it', () async {
      var now = DateTime(2026, 12, 5, 20);
      await withClock(Clock(() => now), () async {
        final pc = link()..status = const LinkStatus(LinkPhase.connected, path: NetworkPath.relayed);
        final player = _FakePlayer();
        final playback = PhonePlayback(link: pc, createPlayer: () => player);
        pc.answer = (type, fields) async => converted(fields['quality'] == '480p' ? '480p' : '720p');
        await playback.watch('film');
        Future<void> playFor(int seconds) async {
          for (var i = 0; i < seconds; i++) {
            now = now.add(const Duration(seconds: 1));
            player.positionMs += 1000;
            player.positions.add(Duration(milliseconds: player.positionMs));
          }
          await pumpEventQueue();
        }

        Future<void> stall(Duration length) async {
          player.bufferings.add(true);
          await pumpEventQueue();
          now = now.add(length);
          player.bufferings.add(false);
          await pumpEventQueue();
        }

        player.playing = true;
        player.positionMs = 60000;
        await playFor(10);
        // A short wait for data now and then is no reason.
        await stall(const Duration(milliseconds: 800));
        await playFor(20);
        await stall(const Duration(seconds: 3));
        expect(pc.asked, hasLength(1));
        // Nor is the wait just after a seek.
        player.positionMs = 300000;
        await playFor(1);
        await stall(const Duration(seconds: 3));
        expect(pc.asked, hasLength(1));
        // A second stall within two minutes is.
        await playFor(30);
        await stall(const Duration(seconds: 4));
        expect(pc.asked, hasLength(2));
        expect(pc.asked.last.$2, containsPair('quality', '480p'));
        expect(playback.autoQuality, '480p');
        expect(playback.notice.value, contains('480p'));
        // At the lowest quality there is nothing lower to go to.
        await playFor(60);
        await stall(const Duration(seconds: 3));
        await playFor(10);
        await stall(const Duration(seconds: 3));
        expect(pc.asked, hasLength(2));
        await playback.playEpisode(const EpisodeStep(id: 'next', title: 'Episode 2'));
        expect(pc.asked.last.$2, allOf(containsPair('id', 'next'), containsPair('quality', '480p')));
        playback.dispose();
      });
    });

    // A video that stops while the link is down waits for the link; that says nothing about its speed. Taken for a slow
    // link, it stepped the file down to 1080p, and that won over the 720p a relay should get once the link came back.
    group('with the file playing at home', () {
      Map<String, dynamic> file() => {'type': 'stream', 'id': 'film', 'kind': 'file', 'resource': 'file/film', 'length': 1000, 'durationMs': 600000,
        'qualities': ['original', '1080p', '720p', '480p']};
      Map<String, dynamic> converted(String quality) => {
        'type': 'stream', 'id': 'film', 'kind': 'hls', 'streamId': 'a' * 32, 'segments': 150, 'segmentMs': 4000, 'durationMs': 600000,
        'quality': quality, 'qualities': ['original', '1080p', '720p', '480p'],
      };
      late DateTime now;
      late _FakePlayer player;
      Future<void> playFor(int seconds) async {
        for (var i = 0; i < seconds; i++) {
          now = now.add(const Duration(seconds: 1));
          player.positionMs += 1000;
          player.positions.add(Duration(milliseconds: player.positionMs));
        }
        await pumpEventQueue();
      }

      Future<void> stall(Duration length) async {
        player.bufferings.add(true);
        await pumpEventQueue();
        now = now.add(length);
        player.bufferings.add(false);
        await pumpEventQueue();
      }

      test('stalls while the link is down step nothing down, and the relay then gets the away quality', () async {
        now = DateTime(2026, 12, 6, 20);
        await withClock(Clock(() => now), () async {
          final pc = link()..status = const LinkStatus(LinkPhase.connected, path: NetworkPath.home);
          player = _FakePlayer();
          final playback = PhonePlayback(link: pc, createPlayer: () => player);
          pc.answer = (type, fields) async => fields['quality'] == 'auto' ? file() : converted(fields['quality'] as String);
          await playback.watch('film');
          player.playing = true;
          player.positionMs = 60000;
          await playFor(10);
          // The Wi-Fi goes: the link is down while the player runs out of data, twice.
          pc.status = const LinkStatus(LinkPhase.connecting);
          await pumpEventQueue();
          await stall(const Duration(seconds: 4));
          await playFor(5);
          await stall(const Duration(seconds: 4));
          expect(pc.asked, hasLength(1));
          expect(playback.autoQuality, isNull);
          // It comes back through the relay: the conversion a video starts with away from home.
          pc.status = const LinkStatus(LinkPhase.connected, path: NetworkPath.relayed);
          await pumpEventQueue();
          expect(pc.asked, hasLength(2));
          expect(pc.asked.last.$2, allOf(containsPair('quality', '720p'), containsPair('network', 'relayed')));
          // Nor do stalls just after it came back.
          await playFor(3);
          await stall(const Duration(seconds: 3));
          await playFor(2);
          await stall(const Duration(seconds: 3));
          expect(pc.asked, hasLength(2));
          expect(playback.autoQuality, isNull);
          playback.dispose();
        });
      });

      test('a step down taken at home is no more than the away quality once away', () async {
        now = DateTime(2026, 12, 6, 20);
        await withClock(Clock(() => now), () async {
          final pc = link()..status = const LinkStatus(LinkPhase.connected, path: NetworkPath.home);
          player = _FakePlayer();
          final playback = PhonePlayback(link: pc, createPlayer: () => player);
          pc.answer = (type, fields) async => fields['quality'] == 'auto' ? file() : converted(fields['quality'] as String);
          await playback.watch('film');
          player.playing = true;
          player.positionMs = 60000;
          await playFor(20);
          await stall(const Duration(seconds: 3));
          await playFor(20);
          await stall(const Duration(seconds: 3));
          // At home, one level down from the file.
          expect(pc.asked.last.$2, allOf(containsPair('quality', '1080p'), containsPair('network', 'home')));
          expect(playback.autoQuality, '1080p');
          pc.status = const LinkStatus(LinkPhase.connected, path: NetworkPath.relayed);
          await pumpEventQueue();
          await playback.playEpisode(const EpisodeStep(id: 'next', title: 'Episode 2'));
          expect(pc.asked.last.$2, allOf(containsPair('id', 'next'), containsPair('quality', '720p')));
          playback.dispose();
        });
      });
    });
  });
}

// A player that opens nothing: it remembers what it was asked to open, and says it is wherever the test puts it.
// As in media_kit_video, each surface change queues asynchronous work under the output lock.
class _Surface extends Fake implements AndroidVideoController {
  _Surface() {
    wid.addListener(widListener);
    videoParamsSubscription = params.stream.listen((_) {});
  }

  final params = StreamController<VideoParams>();
  final first = Completer<void>(), second = Completer<void>();
  int started = 0;

  @override
  StreamSubscription<VideoParams>? videoParamsSubscription;
  @override
  final wid = ValueNotifier<int?>(null);
  @override
  final lock = Lock();
  @override
  Future<void> widListener() => lock.synchronized(() => ++started == 1 ? first.future : second.future);
}

class _FakePlayer extends Fake implements Player {
  final List<Media> opened = [];
  int positionMs = 0;
  final StreamController<Duration> positions = StreamController<Duration>.broadcast();
  // The audio tracks libmpv lists for what is open, and the ones set, by id.
  List<AudioTrack> audio = const [];
  final StreamController<Tracks> listed = StreamController<Tracks>.broadcast();
  final List<String> audioSet = [];
  // Whether it plays, and what each open was asked: play at once or not.
  bool playing = false;
  final List<bool> openedPlaying = [];
  int durationMs = 0;
  final StreamController<bool> completes = StreamController<bool>.broadcast();
  // Whether it waits for data, as libmpv says.
  bool buffering = false;
  final StreamController<bool> bufferings = StreamController<bool>.broadcast();

  @override
  PlayerState get state => PlayerState(
    position: Duration(milliseconds: positionMs),
    duration: Duration(milliseconds: durationMs),
    playing: playing,
    buffering: buffering,
    tracks: Tracks(audio: audio),
    track: Track(subtitle: SubtitleTrack(subtitleSet.lastOrNull ?? 'no', null, null)),
  );

  @override
  late final PlayerStream stream = PlayerStream(
    const Stream.empty(), const Stream.empty(), completes.stream, positions.stream, const Stream.empty(),
    const Stream.empty(), const Stream.empty(), const Stream.empty(), bufferings.stream, const Stream.empty(),
    const Stream.empty(), const Stream.empty(), const Stream.empty(), const Stream.empty(), const Stream.empty(),
    const Stream.empty(), const Stream.empty(), const Stream.empty(), const Stream.empty(), listed.stream,
    const Stream.empty(), const Stream.empty(), const Stream.empty(), const Stream.empty(), const Stream.empty(),
  );

  /// libmpv lists [tracks] (and [subtitles]) for what it opened.
  Future<void> lists(List<AudioTrack> tracks, {List<SubtitleTrack> subtitles = const []}) async {
    audio = tracks;
    listed.add(Tracks(audio: tracks, subtitle: subtitles));
    await pumpEventQueue();
  }

  @override
  PlatformPlayer? get platform => null;

  @override
  Future<void> open(Playable playable, {bool play = true}) async {
    opened.add(playable as Media);
    openedPlaying.add(play);
    playing = play;
  }

  @override
  Future<void> pause() async => playing = false;

  @override
  Future<void> play() async => playing = true;

  @override
  Future<void> seek(Duration position) async => positionMs = position.inMilliseconds;

  @override
  Future<void> setAudioTrack(AudioTrack track) async => audioSet.add(track.id);

  // The subtitle tracks set, by id; the last one is shown.
  final List<String> subtitleSet = [];

  @override
  Future<void> setSubtitleTrack(SubtitleTrack track) async => subtitleSet.add(track.id);

  bool disposed = false;
  @override
  Future<void> dispose() async => disposed = true;
}
