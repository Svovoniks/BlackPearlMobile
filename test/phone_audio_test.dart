import 'package:blackpearl_mobile/connection/remote_link.dart';
import 'package:blackpearl_mobile/connection/transport.dart';
import 'package:blackpearl_mobile/debug/preview.dart';
import 'package:blackpearl_mobile/playback/phone_audio.dart';
import 'package:blackpearl_mobile/playback/phone_sound.dart';
import 'package:blackpearl_mobile/protocol/remote_state.dart';
import 'package:blackpearl_mobile/storage/app_settings.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_audio.dart';

class FakeUser implements AudioUser {
  final List<Object> heard = [];
  @override
  void interrupt(Interruption why) => heard.add(why);
  @override
  void carryOn() => heard.add('carry on');
  @override
  void button(String action, int? value) => heard.add(value == null ? action : '$action $value');
}

void main() {
  setUp(() => RecordingAudio.clockMs = 0);

  group("another app's sound", () {
    test('playing asks for the phone\'s sound once, and holds it while paused', () async {
      final audio = RecordingAudio();
      final video = FakeUser();
      audio.playing(video, true);
      await pumpEventQueue();
      audio.playing(video, false);
      audio.playing(video, true);
      await pumpEventQueue();
      expect(audio.requests, 1);
      expect(audio.calls.where((c) => c.$1 == 'playing').map((c) => c.$2), [true, false, true], reason: 'the headphones are watched while it plays');
      audio.done(video);
      expect(audio.methods.last, 'release');
    });

    test('a call pauses it and its end plays it again; music started elsewhere pauses it for good', () async {
      final audio = RecordingAudio();
      final video = FakeUser();
      audio.playing(video, true);
      await pumpEventQueue();
      audio.focusChanged('loss-transient');
      audio.playing(video, false);
      audio.focusChanged('gain');
      expect(video.heard, [Interruption.passing, 'carry on']);
      audio.playing(video, true);

      audio.focusChanged('loss');
      audio.playing(video, false);
      audio.focusChanged('gain');
      expect(video.heard, [Interruption.passing, 'carry on', Interruption.lost], reason: 'nothing plays again by itself');
      audio.playing(video, true);
      await pumpEventQueue();
      expect(audio.requests, 2, reason: 'played again by hand, it asks again');
    });

    test('paused by hand during a call, it stays paused after it', () async {
      final audio = RecordingAudio();
      final video = FakeUser();
      audio.playing(video, true);
      await pumpEventQueue();
      // Playing again by hand during the call asks again, and Android says to wait for it to end.
      audio.focusChanged('loss-transient');
      audio.playing(video, false);
      audio.answer = 'delayed';
      audio.playing(video, true);
      await pumpEventQueue();
      expect(video.heard, [Interruption.passing, Interruption.passing]);
      audio.playing(video, false);
      audio.focusChanged('gain');
      expect(video.heard.last, 'carry on', reason: 'it waited for the call');
      audio.playing(video, true);

      audio.focusChanged('loss-transient');
      audio.playing(video, false);
      // Played and paused by hand while the call is on.
      audio.playing(video, true);
      audio.playing(video, false);
      await pumpEventQueue();
      final heard = video.heard.length;
      audio.focusChanged('gain');
      expect(video.heard, hasLength(heard), reason: 'paused by hand, it stays paused');
    });

    test('a video opened during a call waits for it to end', () async {
      final audio = RecordingAudio()..answer = 'delayed';
      final video = FakeUser();
      audio.playing(video, true);
      await pumpEventQueue();
      expect(video.heard, [Interruption.passing]);
      audio.playing(video, false);
      audio.focusChanged('gain');
      expect(video.heard, [Interruption.passing, 'carry on']);
    });

    test('a request refused outright plays regardless', () async {
      final audio = RecordingAudio()..answer = 'failed';
      final video = FakeUser();
      audio.playing(video, true);
      await pumpEventQueue();
      expect(video.heard, isEmpty);
    });

    test('the headphones coming out pause it, and a call ending after that plays nothing', () async {
      final audio = RecordingAudio();
      final sound = FakeUser();
      audio.playing(sound, true);
      await pumpEventQueue();
      audio.unplugged();
      audio.playing(sound, false);
      expect(sound.heard, [Interruption.unplugged]);
      audio.unplugged();
      expect(sound.heard, hasLength(1), reason: 'paused already');

      audio.playing(sound, true);
      audio.focusChanged('loss-transient');
      audio.playing(sound, false);
      audio.unplugged();
      audio.focusChanged('gain');
      expect(sound.heard, [Interruption.unplugged, Interruption.passing]);
    });

    test('whoever played last is told; one that only pauses takes nothing over, and one that is done lets go of only its own', () async {
      final audio = RecordingAudio();
      final video = FakeUser(), sound = FakeUser();
      audio.playing(sound, true);
      await pumpEventQueue();
      audio.playing(video, false);
      expect(audio.user, same(sound));
      audio.playing(video, true);
      expect(audio.user, same(video));
      audio.done(sound);
      expect(audio.methods, isNot(contains('release')));
      audio.focusChanged('loss');
      expect(video.heard, [Interruption.lost]);
      expect(sound.heard, isEmpty);
    });
    test('given up while it asks, the answer counts for nothing, and whoever plays since asks again', () async {
      final audio = RecordingAudio();
      final sound = FakeUser(), video = FakeUser();
      audio.playing(sound, true);
      audio.done(sound);
      audio.playing(video, true);
      await pumpEventQueue();
      expect(audio.methods.where((m) => m == 'request' || m == 'release'), ['request', 'release', 'request']);
      audio.playing(video, false);
      audio.playing(video, true);
      await pumpEventQueue();
      expect(audio.requests, 2, reason: 'the second answer holds it');
    });
  });

  group("the video's media session", () {
    const film = SessionVideo(title: 'Low Tide', detail: 'Season 2 · Episode 3', playing: true, positionMs: 60000, durationMs: 1200000, hasNext: true);
    SessionVideo at(int positionMs, {bool playing = true}) =>
        SessionVideo(title: film.title, detail: film.detail, playing: playing, positionMs: positionMs, durationMs: film.durationMs, hasNext: true);
    Iterable<Object?> shown(RecordingAudio audio) => audio.calls.where((c) => c.$1 == 'video').map((c) => c.$2);

    test('Android hears of it again only when it changes or jumps', () {
      final audio = RecordingAudio();
      final video = FakeUser();
      audio.showVideo(video, film);
      RecordingAudio.clockMs = 5000;
      audio.showVideo(video, at(65000));
      expect(shown(audio), hasLength(1), reason: 'Android moves the timeline on by itself');
      audio.showVideo(video, at(200000));
      expect(shown(audio), hasLength(2), reason: 'a seek');
      audio.showVideo(video, at(200000, playing: false));
      expect(shown(audio), hasLength(3));
      RecordingAudio.clockMs = 60000;
      audio.showVideo(video, at(200000, playing: false));
      expect(shown(audio), hasLength(3), reason: 'paused, it stays where it is');
      audio.showVideo(video, null);
      audio.showVideo(video, null);
      expect(shown(audio).last, isNull);
      expect(shown(audio), hasLength(4));
    });

    test('its buttons go to the video while it shows, and to no one after', () {
      final audio = RecordingAudio();
      final video = FakeUser();
      audio.showVideo(video, film);
      audio.buttonPressed('pause', null);
      audio.buttonPressed('seek-by', 10000);
      expect(video.heard, ['pause', 'seek-by 10000']);
      audio.showVideo(video, null);
      audio.buttonPressed('play', null);
      expect(video.heard, hasLength(2));
    });

    test("the PC's sound done as a phone video shows its session leaves that session alone", () async {
      final audio = RecordingAudio();
      final sound = FakeUser(), video = FakeUser();
      audio.playing(sound, true);
      await pumpEventQueue();
      audio.showVideo(video, film);
      audio.done(sound);
      expect(shown(audio), hasLength(1), reason: 'the video keeps its session');
      audio.buttonPressed('pause', null);
      expect(video.heard, ['pause']);
      audio.done(video);
      expect(shown(audio).last, isNull, reason: 'and takes it away when done, though it never played');
    });

    test('a video that never played takes its session away when done', () {
      final audio = RecordingAudio();
      final video = FakeUser();
      audio.showVideo(video, at(0, playing: false));
      audio.done(video);
      expect(shown(audio).last, isNull);
    });
  });

  group('the PC\'s sound on the phone', () {
    FakeRemoteLink pc() => FakeRemoteLink(
      pcName: 'Den',
      status: const LinkStatus(LinkPhase.connected, path: NetworkPath.home),
      state: sampleState,
    )..offered = const {'sound'};

    test('a call pauses the PC and its end plays it again; the headphones coming out only pause it', () async {
      final link = pc();
      link.answer = (type, fields) async => {'type': type, if (type == 'clock') ...{'positionMs': 0, 'playing': true}};
      final sound = PhoneSound(link: link, settings: AppSettings(MemorySettingsStore()));
      await sound.turnOn();
      sound.interrupt(Interruption.passing);
      expect(link.sent.last, ('pause', null));
      sound.carryOn();
      expect(link.sent.last, ('play', null));
      sound.carryOn();
      expect(link.sent.where((s) => s.$1 == 'play'), hasLength(1));

      sound.interrupt(Interruption.unplugged);
      expect(link.sent.last, ('pause', null));
      sound.carryOn();
      expect(link.sent.last, ('pause', null), reason: 'nothing plays again by itself');
      sound.dispose();
    });

    test("leaves alone a PC the phone can't control", () async {
      final link = FakeRemoteLink(
        pcName: 'Den',
        status: const LinkStatus(LinkPhase.connected, path: NetworkPath.home),
        state: const RemoteState(media: true, title: 'Low Tide', playing: true, durationMs: 1200000, canControl: false),
      )..offered = const {'sound'};
      link.answer = (type, fields) async => {'type': type};
      final sound = PhoneSound(link: link, settings: AppSettings(MemorySettingsStore()));
      await sound.turnOn();
      sound.interrupt(Interruption.passing);
      sound.carryOn();
      expect(link.sent, isEmpty);
      sound.dispose();
    });
  });
}
