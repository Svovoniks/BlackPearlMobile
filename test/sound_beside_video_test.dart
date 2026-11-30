import 'dart:async';

import 'package:blackpearl_mobile/app_model.dart';
import 'package:blackpearl_mobile/connection/remote_connection.dart';
import 'package:blackpearl_mobile/connection/transport.dart';
import 'package:blackpearl_mobile/playback/phone_playback.dart';
import 'package:blackpearl_mobile/playback/phone_sound.dart';
import 'package:blackpearl_mobile/protocol/library.dart';
import 'package:blackpearl_mobile/storage/paired_pcs.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';

// The PC's sound on the phone, beside a video of the phone's own: only a video that starts playing takes it back.
void main() {
  final pc = PairedPc(pcId: '0123456789ABCDEF0123456789ABCDEF', name: 'Study', server: 'https://rooms.example.com', phoneId: 'a' * 32, secret: 'b' * 64);

  Future<AppModel> app() async {
    final secrets = MemorySecretStore();
    await PairedPcStore(secrets).save([pc]);
    final model = AppModel(
      store: PairedPcStore(secrets),
      connect: (target, {onPaired, onPcName}) => RemoteConnection(
        target: target,
        identity: const PhoneIdentity(appVersion: '1.0.0', device: 'Test phone'),
        connectSocket: (_) => Completer<SignalingSocket>().future,
        createPeer: (_, _) => Completer<PeerLink>().future,
        onPaired: onPaired,
        onPcName: onPcName,
      ),
      createPlayback: (connection) => PhonePlayback(link: connection, createPlayer: () => throw StateError('no player')),
      createSound: (connection, settings, _) => PhoneSound(link: connection, settings: settings),
    );
    await model.load();
    return model;
  }

  const video = StreamInfo(id: 'a', title: 'Title a', hls: false, quality: 'original', qualities: ['original']);

  test('a video left open on the phone, paused, no longer takes the sound back as soon as it is asked for', () async {
    final model = await app();
    final player = _Player()..playing = false;
    model.playback!.debugShow(player, video);

    await model.sound!.turnOn();
    // The phone's playback says something new, as it does all the time, with its video still paused.
    model.playback!.debugShow(player, video);
    await pumpEventQueue();
    expect(model.sound!.on, isTrue);
    expect(model.sound!.notice.value, isNull);

    // Played: its own sound, and the PC's goes back.
    await player.play();
    model.playback!.debugShow(player, video);
    await pumpEventQueue();
    expect(model.sound!.on, isFalse);
    expect(model.sound!.notice.value, 'The sound went back to the PC while this phone plays a video.');
    model.dispose();
  });

  test("the PC's sound asked for while a video plays on the phone pauses that video, and stays", () async {
    final model = await app();
    final player = _Player();
    model.playback!.debugShow(player, video);

    await model.sound!.turnOn();
    await pumpEventQueue();
    expect(player.playing, isFalse);
    model.playback!.debugShow(player, video);
    await pumpEventQueue();
    expect(model.sound!.on, isTrue);
    model.dispose();
  });
}

class _Player extends Fake implements Player {
  bool playing = true;

  @override
  PlayerState get state => PlayerState(playing: playing, duration: const Duration(minutes: 20));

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
  Future<void> play() async => playing = true;

  @override
  Future<void> pause() async => playing = false;

  @override
  Future<void> dispose() async {}
}
