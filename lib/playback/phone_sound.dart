import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:media_kit/media_kit.dart';

import '../connection/remote_link.dart';
import '../protocol/library.dart';
import '../storage/app_settings.dart';
import 'media_proxy.dart';
import 'mpv_reads.dart';
import 'phone_audio.dart';

/// Where Sound on the phone is: off; asking the PC; on, with nothing to play yet (nothing plays on the PC, or the PC is
/// getting the sound ready); opening or refilling the sound; playing in step with the PC; or paused with it.
enum SoundPhase { off, starting, waiting, loading, playing, paused }

/// One `clock` answer: where the PC's picture was, timed by when the question went and when the answer came, on the
/// phone's own steady clock.
class ClockSample {
  const ClockSample({required this.sentMs, required this.receivedMs, required this.positionMs, required this.playing, this.source});

  final int sentMs;
  final int receivedMs;
  final int positionMs;
  final bool playing;

  /// The video the PC plays, as its sound stream names it; null when nothing plays.
  final String? source;

  int get roundTripMs => receivedMs - sentMs;

  /// Where the PC was as the answer arrived, taking the answer to have spent half the round trip on its way.
  int get positionAtReceipt => playing ? positionMs + roundTripMs ~/ 2 : positionMs;
}

/// Where the PC's picture is at any moment, from its `clock` answers. The answer with the shortest round trip is the one
/// whose guess about its time on the way is the best, so it is the one followed, until an answer says the PC has
/// jumped (a seek, a pause, another video), which starts over from that one.
class SoundClock {
  final List<ClockSample> _samples = [];

  ClockSample? get _best => _samples.isEmpty ? null : _samples.reduce((a, b) => b.roundTripMs < a.roundTripMs ? b : a);

  bool get known => _samples.isNotEmpty;

  /// The round trip of the answer followed, in milliseconds.
  int? get roundTripMs => _best?.roundTripMs;
  bool? get playing => _samples.lastOrNull?.playing;
  String? get source => _samples.lastOrNull?.source;

  /// When the question of the latest answer went, on the phone's steady clock.
  int? get lastAskedMs => _samples.lastOrNull?.sentMs;

  /// How many times the PC has moved to another place (a seek of more than a second, or another video), counting
  /// from 0: what the sound was heading for is then no longer where the PC is.
  int get jumps => _jumps;
  int _jumps = 0;

  void add(ClockSample sample) {
    if (sample.roundTripMs < 0) return;
    final expected = positionAt(sample.receivedMs);
    final last = _samples.lastOrNull;
    if (last != null &&
        (sample.source != last.source ||
            sample.playing != last.playing ||
            expected == null ||
            (sample.positionAtReceipt - expected).abs() > 80 + sample.roundTripMs ~/ 2)) {
      if (sample.source != last.source || expected == null || (sample.positionAtReceipt - expected).abs() > 1000) _jumps++;
      _samples.clear();
    }
    _samples.add(sample);
    // Clocks drift apart by milliseconds a minute; a minute-old answer is still good, but not forever.
    _samples.removeWhere((s) => sample.receivedMs - s.receivedMs > 60000);
    while (_samples.length > 12) {
      _samples.removeAt(0);
    }
  }

  /// The PC's position at [nowMs] on the phone's steady clock, or null before any answer.
  int? positionAt(int nowMs) {
    final best = _best;
    if (best == null) return null;
    return best.playing ? best.positionAtReceipt + (nowMs - best.receivedMs) : best.positionMs;
  }

  void clear() => _samples.clear();
}

/// What the player does about being [errorMs] ahead of the PC (behind when negative), playing at [rate] now: a seek
/// for a large gap, a slightly slower or faster speed for a small one, which no one hears, and the normal speed again
/// once in step.
({double rate, bool seek}) soundCorrection(int errorMs, double rate) {
  if (errorMs.abs() > PhoneSound.seekBeyondMs) return (rate: 1.0, seek: true);
  final correcting = rate != 1.0;
  // Stops a little past in step, and starts again only past a gap worth hearing, so it doesn't hunt.
  final settled = correcting ? errorMs.abs() <= 8 || (errorMs > 0) != (rate < 1.0) : errorMs.abs() < PhoneSound.inStepMs;
  if (settled) return (rate: 1.0, seek: false);
  final adjusted = (1.0 - errorMs / 4000).clamp(1.0 - PhoneSound.maxRateChange, 1.0 + PhoneSound.maxRateChange);
  return (rate: (adjusted * 1000).round() / 1000, seek: false);
}

// A seek (or opening the sound) the player hasn't yet played from: since when, whether it went to sound it had to get
// from the PC (null for opening, which teaches the seek leads nothing), and the sound's position at the last look.
class _Settling {
  _Settling(this.at, {required this.far});
  final int at;
  final bool? far;
  int? lastMs;
}

/// Plays the PC's sound on the phone while the PC shows the picture, for headphones on the couch (PHONE-REMOTE.md,
/// "Sound on the phone"). The PC goes quiet and sends the sound of what it plays; the phone plays it through
/// [MediaProxy] as it plays videos, and keeps it in step with the PC's picture: it asks the PC where it is every
/// second and nudges its own speed by a few percent, or seeks when far off.
class PhoneSound extends ChangeNotifier implements AudioUser {
  PhoneSound({
    required this.link,
    required this.settings,
    MediaProxy? proxy,
    Player Function()? createPlayer,
    this.keepAwake,
    this.audio,
    int Function()? now,
  }) : _createPlayer = createPlayer ?? _defaultPlayer,
       _now = now ?? _steady {
    // No pieces read ahead: the sound moves with the PC's player, and what was read ahead for the place it left would
    // still be on its way when the sound of the new place is wanted.
    this.proxy = proxy ?? MediaProxy(reader: () => link.media, onLost: (_) => _lost(), readAhead: 0);
    _pushes = link.pushes.listen(_pushed);
    link.addListener(_linkChanged);
    _wasConnected = link.status.isConnected;
  }

  /// A gap this large is closed by seeking; smaller ones by speed.
  static const seekBeyondMs = 200;

  /// Within this, the sound counts as in step and plays at normal speed.
  static const inStepMs = 35;

  /// The most the speed changes to catch up, either way.
  static const maxRateChange = 0.05;

  final RemoteLink link;
  final AppSettings settings;
  late final MediaProxy proxy;
  final Player Function() _createPlayer;
  final int Function() _now;

  /// Keeps the phone's processor and Wi-Fi awake while the sound plays with the screen off (Android); null elsewhere.
  final void Function(bool hold)? keepAwake;

  /// Android's audio focus and headphones (PhoneAudio.kt); null where there are none.
  final PhoneAudio? audio;

  /// Debug builds only (`--sound-device=<mpv audio device>`): where the sound plays instead of the default output.
  static String? debugSoundDevice;

  /// Debug builds only (`--sound-log=<file>`): a line for every look at the gap, for checking how it closes.
  static void Function(String line)? debugLog;

  static final Stopwatch _watch = Stopwatch()..start();
  static int _steady() => _watch.elapsedMilliseconds;

  static Player _defaultPlayer() {
    final player = Player(
      configuration: const PlayerConfiguration(bufferSize: 8 * 1024 * 1024, title: 'BlackPearl sound'),
    );
    final native = player.platform;
    if (native is NativePlayer) {
      // AudioTrack knows how long the phone's output takes, Bluetooth included, so the position mpv reports is what is
      // heard; OpenSL ES, media_kit's default, doesn't.
      if (Platform.isAndroid) unawaited(native.setProperty('ao', 'audiotrack,opensles').catchError((_) {}));
      // Debug builds on a PC can play into another device, to measure the sound against the PC's picture.
      if (debugSoundDevice != null) unawaited(native.setProperty('audio-device', debugSoundDevice!).catchError((_) {}));
      unawaited(native.setProperty('vid', 'no').catchError((_) {}));
      unawaited(native.setProperty('network-timeout', '120').catchError((_) {}));
      unawaited(native.setProperty('demuxer-readahead-secs', '30').catchError((_) {}));
    }
    return player;
  }

  late final StreamSubscription<Map<String, dynamic>> _pushes;
  final SoundClock _clock = SoundClock();
  Player? _player;
  final List<StreamSubscription<Object?>> _subscriptions = [];
  StreamInfo? _stream;
  Uri? _address;
  Timer? _ticker;
  Timer? _clockTimer;
  bool _wanted = false;
  bool _wasConnected = false;
  bool _ticking = false;
  bool _askingClock = false;
  int _opening = 0;
  int _holdUntil = 0;
  double _rate = 1.0;
  int _lastClockAt = -1 << 40;

  /// How far ahead of where the PC is a seek aims, for the time the seek takes; learned from each seek. A seek within
  /// the sound the player already has takes a moment; one to a place it must first get from the PC takes as long as
  /// that does, seconds on a slow link. Each is learned from its own kind.
  int _nearLeadMs = 200;
  int _farLeadMs = 600;

  /// How long the last seek to sound the player didn't have took to play, from the seek: what going back to such a place
  /// is expected to cost.
  int _farSettleMs = 1500;

  /// Where the sound the player has read since it last went to a new place starts, in milliseconds.
  int _cachedFromMs = 0;

  // Set by a seek (or opening the sound) until the player plays from where it went.
  _Settling? _settling;

  // The clock's jumps already followed.
  int _jumpsSeen = 0;

  // Paused, ahead of the picture, until it catches up (on the phone's steady clock); null when not waiting.
  int? _resumeAt;

  // Paused here and on the PC by an interruption at this time: quiet until a clock answer asked after it, which the PC
  // sends after the pause before it, says what the PC does now.
  int? _interruptedAt;

  SoundPhase _phase = SoundPhase.off;
  SoundPhase get phase => _phase;
  bool get on => _phase != SoundPhase.off;

  /// Why the sound stopped or is waiting, to show beside the switch; null when there's nothing to say.
  String? _message;
  String? get message => _message;

  /// How far the phone was ahead of the PC's picture at the last look, in milliseconds (behind when negative).
  int? _errorMs;
  int? get errorMs => _errorMs;

  /// Why the sound stopped when it wasn't this phone's choice (the PC took it back, or refused), for a snack bar.
  final ValueNotifier<String?> notice = ValueNotifier(null);

  /// Whether the PC can send its sound.
  bool get available => link.features.contains('sound');

  int _volume = 100;
  int get volume => _volume;
  bool _muted = false;
  bool get muted => _muted;

  String get statusText => switch (_phase) {
    SoundPhase.off => _message ?? 'Off',
    SoundPhase.starting => 'Asking the PC…',
    SoundPhase.waiting => _message ?? 'Waiting for the PC to play something',
    SoundPhase.loading => 'Getting the sound from the PC…',
    SoundPhase.paused => 'Paused on the PC',
    SoundPhase.playing => (_errorMs ?? 0).abs() > inStepMs ? 'Catching up with the picture' : 'Playing on this phone',
  };

  /// Asks the PC for its sound. The PC goes quiet once it sends it.
  Future<void> turnOn() async {
    if (_wanted) return;
    _wanted = true;
    _unanswered = 0;
    _message = null;
    _setPhase(SoundPhase.starting);
    keepAwake?.call(true);
    _clockTimer ??= Timer.periodic(const Duration(seconds: 1), (_) => unawaited(_askClock()));
    _ticker ??= Timer.periodic(const Duration(milliseconds: 200), (_) => unawaited(_tick()));
    await _listen();
  }

  // Unanswered `listen` requests in a row.
  int _unanswered = 0;

  Future<void> _listen() async {
    try {
      await link.ask('listen', {'on': true}, timeout: const Duration(seconds: 10));
      _unanswered = 0;
      if (_wanted && _phase == SoundPhase.starting) _setPhase(SoundPhase.waiting);
      unawaited(_askClock());
    } on RemoteRequestException catch (e) {
      // Offline: the link asks again once it is back.
      if (e.code == 'offline' || !_wanted) return;
      if (e.code == 'timeout') {
        // Asked again, twice; then it gives up rather than wait (and hold the phone awake) for good.
        if (++_unanswered < 3) {
          unawaited(_listen());
        } else {
          _unanswered = 0;
          await turnOff(message: "The PC didn't send its sound. Try again.");
        }
        return;
      }
      await turnOff(message: e.message, tell: false);
    }
  }

  /// Stops the sound here; the PC plays it again. [message] says why, when it wasn't the user's choice.
  Future<void> turnOff({String? message, bool tell = true}) async {
    final was = _wanted;
    _wanted = false;
    _unanswered = 0;
    // Told first, before anything here waits: the connection may be disposed right after (another PC chosen).
    if (was && tell && link.status.isConnected) {
      unawaited(link.ask('listen', {'on': false}, timeout: const Duration(seconds: 5)).then((_) {}, onError: (Object _) {}));
    }
    _ticker?.cancel();
    _ticker = null;
    _clockTimer?.cancel();
    _clockTimer = null;
    _chase?.cancel();
    _chase = null;
    _chaseUntil = 0;
    _clock.clear();
    _errorMs = null;
    _message = message;
    if (message != null && !_disposed) {
      notice.value = null;
      notice.value = message;
    }
    if (was) keepAwake?.call(false);
    _pausedPc = false;
    await _closeStream();
    _setPhase(SoundPhase.off);
  }

  Future<void> toggle() => _wanted ? turnOff() : turnOn();

  Future<void> setVolume(int value) async {
    _volume = value.clamp(0, 100);
    if (_volume > 0) _muted = false;
    if (!_disposed) notifyListeners();
    await _player?.setVolume(_muted ? 0 : _volume.toDouble());
  }

  Future<void> toggleMute() async {
    _muted = !_muted;
    if (!_disposed) notifyListeners();
    await _player?.setVolume(_muted ? 0 : _volume.toDouble());
  }

  /// Moves the sound later (positive) or earlier, and saves it for next time.
  Future<void> adjustDelay(int byMs) => settings.setSoundDelayMs(settings.soundDelayMs + byMs);

  // ---- from the PC ----

  void _pushed(Map<String, dynamic> message) {
    if (message['type'] != 'sound' || !_wanted) return;
    final why = message['why'] is String && (message['why'] as String).isNotEmpty ? message['why'] as String : null;
    if (message['on'] == false) {
      unawaited(turnOff(message: why ?? 'The sound is back on the PC.', tell: false));
      return;
    }
    final stream = message['stream'];
    if (stream is! Map) {
      unawaited(_closeStream());
      _message = why;
      _setPhase(SoundPhase.waiting);
      return;
    }
    final id = stream['streamId'],
        source = stream['source'],
        segments = stream['segments'],
        segmentMs = stream['segmentMs'],
        duration = stream['durationMs'];
    if (id is! String || source is! String || segments is! num || segments <= 0 || segmentMs is! num || segmentMs <= 0) return;
    if (_stream?.streamId == id) return;
    unawaited(
      _open(
        StreamInfo(
          id: source,
          title: 'Sound',
          hls: true,
          streamId: id,
          segments: segments.round(),
          segmentMs: segmentMs.round(),
          durationMs: duration is num ? duration.round() : 0,
        ),
      ),
    );
  }

  void _linkChanged() {
    final status = link.status;
    // The link stopped (Disconnect, or the app closed without the background service) or gave up on a failure only
    // the user can fix: the sound stops here, and the phone lets go of its locks. A link that is retrying keeps it.
    if (_wanted && (status.phase == LinkPhase.idle || status.phase == LinkPhase.failed && status.retryAt == null)) {
      unawaited(turnOff(message: 'The link to the PC stopped, so the sound is back on the PC.', tell: false));
      _wasConnected = false;
      return;
    }
    final connected = status.isConnected;
    if (connected && !_wasConnected && _wanted && !available) {
      // Back with a PC that can't send its sound: BlackPearl closed on it, and its phone host has no player.
      _wasConnected = true;
      unawaited(turnOff(message: "The PC can't send its sound now: BlackPearl isn't open on it.", tell: false));
      return;
    }
    if (connected && !_wasConnected && _wanted) {
      // Back after a drop: the PC kept the sound for this phone a while; asking again keeps it, or starts it again.
      unawaited(_listen());
    }
    _wasConnected = connected;
    // A state follows every seek and pause on the PC: look where it is now rather than at the next second.
    final stateAt = link.stateReceivedAt;
    final freshState = stateAt != null && stateAt != _stateAt;
    _stateAt = stateAt;
    if (!_wanted || !connected) return;
    if (freshState && _stateDisagrees()) {
      // The state puts the PC elsewhere than its clock answers do: it skipped, and its clock, which libVLC moves only
      // once the seek is done, can still answer with the old place for a moment after its state has the new one. Asked
      // again shortly until they agree, so the sound goes there now rather than play on from the old place until the
      // next second's question.
      _chaseUntil = _now() + chaseMs;
      unawaited(_askClock());
    } else if (_now() - _lastClockAt > 300) {
      unawaited(_askClock());
    }
  }

  /// How long the clock is asked again and again after a state that disagrees with it, until it agrees.
  static const chaseMs = 2000;

  // When the last state handled arrived.
  DateTime? _stateAt;

  // Until when (on the steady clock) a state that disagreed with the clock is followed up; 0 when none.
  int _chaseUntil = 0;
  Timer? _chase;

  // Whether the PC's state says it is elsewhere than its clock answers do, or plays while they say it is paused.
  bool _stateDisagrees() {
    final state = link.state, pc = _clock.positionAt(_now());
    if (state == null || !state.media || pc == null) return false;
    return state.playing != _clock.playing || (link.currentPositionMs() - pc).abs() > 1000;
  }

  // The PC no longer has the stream, or the link stayed down too long: ask for the sound again.
  void _lost() {
    if (!_wanted) return;
    unawaited(_closeStream());
    _setPhase(SoundPhase.waiting);
    unawaited(_listen());
  }

  Future<void>? _clockAsk;
  // One question at a time; asking again while one is out waits for that one.
  Future<void> _askClock() => _clockAsk ??= _askClockNow().whenComplete(() {
    _clockAsk = null;
    _followUp();
  });

  // After an answer that still disagrees with the PC's latest state, while that state is being followed up: asks again
  // in a moment.
  void _followUp() {
    if (!_wanted || _chase != null) return;
    if (_now() >= _chaseUntil || !_stateDisagrees()) {
      _chaseUntil = 0;
      return;
    }
    _chase = Timer(const Duration(milliseconds: 100), () {
      _chase = null;
      unawaited(_askClock());
    });
  }

  Future<void> _askClockNow() async {
    if (!_wanted || _askingClock || !link.status.isConnected) return;
    _askingClock = true;
    final sent = _now();
    _lastClockAt = sent;
    try {
      final answer = await link.ask('clock', {}, timeout: const Duration(seconds: 3), polled: true);
      final position = answer['positionMs'];
      if (position is! num) return;
      _clock.add(
        ClockSample(
          sentMs: sent,
          receivedMs: _now(),
          positionMs: position.round(),
          playing: answer['playing'] == true,
          source: answer['source'] is String ? answer['source'] as String : null,
        ),
      );
    } catch (_) {
      // The next second asks again.
    } finally {
      _askingClock = false;
    }
  }

  // ---- the player ----

  Future<void> _open(StreamInfo stream) async {
    final opening = ++_opening;
    await _closeStream(keepPlayer: true);
    if (opening != _opening || !_wanted) return;
    _stream = stream;
    _errorMs = null;
    _message = null;
    _setPhase(SoundPhase.loading);
    final address = await proxy.open(stream);
    if (opening != _opening || !_wanted || _stream != stream) {
      proxy.close(address);
      return;
    }
    _address = address;
    // A fresh look at where the PC is, to start there: the first answers about a new video can still be about the last.
    for (var tries = 0; tries < 4 && _clock.source != stream.id; tries++) {
      await _askClock();
      if (opening != _opening || !_wanted) return;
      if (_clock.source != stream.id) await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    await _askClock();
    if (opening != _opening || !_wanted) return;
    final player = _player ??= _newPlayer();
    final target = _clock.source == stream.id ? _clock.positionAt(_now()) : null;
    final start = target == null ? 0 : max(0, target - settings.soundDelayMs + _farLeadMs);
    _rate = 1.0;
    // Turned off (or another stream opened) while this waits on the player, which may be disposed by then: media_kit
    // throws an AssertionError for a disposed player's calls, so each step looks first.
    bool current() => opening == _opening && _wanted && identical(_player, player);
    try {
      await player.setRate(1.0);
      if (!current()) return;
      await player.setVolume(_muted ? 0 : _volume.toDouble());
      if (!current()) return;
      await player.open(
        Media(address.toString(), start: start > 0 ? Duration(milliseconds: start) : null),
        play: _clock.playing != false,
      );
    } catch (_) {
      if (current()) rethrow;
      return;
    }
    // Opening waits for the PC to start converting, which a seek in the same sound doesn't: it teaches the leads nothing.
    _cachedFromMs = start;
    _jumpsSeen = _clock.jumps;
    _resumeAt = null;
    _settling = _Settling(_now(), far: null);
    _holdUntil = _now() + 1200;
  }

  Player _newPlayer() {
    final player = _createPlayer();
    _subscriptions.add(player.stream.error.listen((_) {}));
    return player;
  }

  Future<void> _closeStream({bool keepPlayer = false}) async {
    final address = _address;
    _address = null;
    _stream = null;
    if (address != null) proxy.close(address);
    final player = _player;
    if (player == null) return;
    if (keepPlayer) {
      await player.stop();
      return;
    }
    _player = null;
    for (final subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    _subscriptions.clear();
    await MpvReads.instance.release(player);
    await player.dispose();
  }

  // libmpv's own position, read away from the screen's thread.
  Future<int?> _position(Player player) async {
    final native = player.platform is NativePlayer;
    final read = native ? await MpvReads.instance.read(player, 'time-pos', within: const Duration(milliseconds: 250)) : null;
    return soundPosition(fromLibmpv: native, read: read, reported: player.state.position);
  }

  /// Where the sound is, in milliseconds, from libmpv's [read] of `time-pos`, or media_kit's [reported] position for a
  /// player that isn't libmpv's. Null when libmpv doesn't answer in time: the tick then skips a round. media_kit's
  /// position stops while libmpv is busy, and the tick counts the whole wait as time that passed, so acting on it
  /// would see the sound that much behind and seek for nothing.
  @visibleForTesting
  static int? soundPosition({required bool fromLibmpv, required String? read, required Duration reported}) {
    if (!fromLibmpv) return reported.inMilliseconds;
    final value = double.tryParse(read ?? '');
    return value == null ? null : (value * 1000).round();
  }

  Future<void> _seek(Player player, int toMs) async {
    _rate = 1.0;
    await player.setRate(1.0);
    await player.seek(Duration(milliseconds: max(0, toMs)));
  }

  /// Sends the sound to [targetMs], where the picture is (less the sound delay), aimed ahead by the time the seek is
  /// expected to take; then it settles, and plays from there, before the gap is looked at again.
  Future<void> _seekTo(Player player, int targetMs, {int holdMs = 1200}) async {
    final near = soundAlreadyRead(
      targetMs: targetMs,
      leadMs: _nearLeadMs,
      cachedFromMs: _cachedFromMs,
      bufferedToMs: player.state.buffer.inMilliseconds,
    );
    final to = max(0, targetMs + (near ? _nearLeadMs : _farLeadMs));
    if (!near) _cachedFromMs = to;
    _jumpsSeen = _clock.jumps;
    _settling = _Settling(_now(), far: !near);
    await _seek(player, to);
    _holdUntil = _now() + holdMs;
  }

  /// Whether a seek to [targetMs] (aimed [leadMs] further) stays within the sound the player has read: from
  /// [cachedFromMs], where it last went to a new place, to [bufferedToMs], how far it has read ahead (libmpv's
  /// `demuxer-cache-time`), with half a second to spare.
  @visibleForTesting
  static bool soundAlreadyRead({required int targetMs, required int leadMs, required int cachedFromMs, required int bufferedToMs}) =>
      targetMs >= cachedFromMs && targetMs + leadMs < bufferedToMs - 500;

  /// Whether the sound, [errorMs] ahead of the picture, pauses until the picture catches up rather than seeking back:
  /// when the place it would go back to ([targetMs]) is before the sound it has read (from [cachedFromMs]), so going
  /// there means getting it from the PC again, which is expected to take [refetchMs], at least as long as the wait.
  @visibleForTesting
  static bool waitsForPicture({required int errorMs, required int targetMs, required int cachedFromMs, required int refetchMs}) =>
      errorMs > 0 && targetMs < cachedFromMs && errorMs <= refetchMs;

  /// How long a seek's sound may take to arrive before the player is sent there again.
  static const waitForSoundMs = 15000;

  // Five times a second: follows the PC's play and pause, and closes any gap to its picture.
  Future<void> _tick() async {
    final player = _player, stream = _stream;
    if (_ticking || player == null || stream == null || !_wanted) return;
    _ticking = true;
    try {
      final now = _now();
      final pc = _clock.positionAt(now);
      // An answer about another video: its sound is on its way.
      if (pc == null || _clock.source != stream.id) return;
      final target = pc - settings.soundDelayMs;
      if (_clock.playing == false) {
        _settling = null;
        _resumeAt = null;
        if (player.state.playing) await player.pause();
        final position = await _position(player);
        if (position != null && (position - target).abs() > 150) {
          // Outside the sound it has read, the player now reads it from here.
          final read = soundAlreadyRead(
            targetMs: target,
            leadMs: 0,
            cachedFromMs: _cachedFromMs,
            bufferedToMs: player.state.buffer.inMilliseconds,
          );
          if (!read) _cachedFromMs = target;
          await _seek(player, target);
        }
        _errorMs = null;
        _interruptedAt = null;
        _setPhase(SoundPhase.paused);
        return;
      }
      final interrupted = _interruptedAt;
      if (interrupted != null) {
        // A question asked in the same millisecond may have gone before the pause.
        if ((_clock.lastAskedMs ?? -1) <= interrupted) return;
        // Asked after the pause, the PC still plays: it couldn't pause, or was played again since.
        _interruptedAt = null;
      }
      // The PC went somewhere else (its timeline dragged again) while the sound was still getting to the last place:
      // straight to the new one, rather than first waiting to arrive where the PC no longer is.
      if (_clock.jumps != _jumpsSeen && (now < _holdUntil || _settling != null) && player.state.playing) {
        debugLog?.call('pc=$pc target=$target moved on while settling: seek');
        await _seekTo(player, target);
        _setPhase(SoundPhase.loading);
        return;
      }
      final resumeAt = _resumeAt;
      if (resumeAt != null) {
        if (_clock.jumps != _jumpsSeen) {
          // The PC went elsewhere while this waited for it.
          _resumeAt = null;
          await _seekTo(player, target);
          await player.play();
        } else if (now >= resumeAt) {
          _resumeAt = null;
          await player.play();
          _settling = _Settling(_now(), far: null);
          _holdUntil = _now() + 600;
        }
        _setPhase(SoundPhase.loading);
        return;
      }
      // Just opened or seeked: it settles first.
      if (now < _holdUntil) return;
      // The sound ended before the PC's video did (credits without sound, or a shorter track): nothing to catch up to.
      if (player.state.completed && target >= stream.durationMs - 1000) return;
      if (!player.state.playing) {
        // Playing again with the PC: straight to where the picture is, rather than catching up from where it paused.
        await _seekTo(player, target, holdMs: 800);
        await player.play();
        return;
      }
      if (player.state.buffering) {
        _setPhase(SoundPhase.loading);
        return;
      }
      final position = await _position(player);
      if (position == null) return;
      // After a seek the player says it is where it went before it has the sound to play there, which can take seconds
      // on a slow link. Until it plays from there, the gap to the picture says nothing; seeking again would throw away
      // the sound on its way and wait for it anew, and on a slow enough link the sound never played again.
      final settling = _settling;
      bool? learnFar;
      if (settling != null) {
        final started = settling.lastMs != null && position - settling.lastMs! >= 50;
        if (!started && now - settling.at < waitForSoundMs) {
          settling.lastMs = position;
          _setPhase(SoundPhase.loading);
          return;
        }
        _settling = null;
        if (started) learnFar = settling.far;
        if (started && settling.far == true) _farSettleMs = now - settling.at;
      }
      final error = position - (target + (_now() - now));
      _errorMs = error;
      // How long the seek took shows in where it landed; the next one of its kind aims that much further. A seek to
      // sound the player must get from the PC takes as long as the link and the PC's converter do, which each such seek
      // measures afresh, so it follows the last one more closely.
      if (learnFar == false && error.abs() < 3000) _nearLeadMs = (_nearLeadMs - (error * 0.6).round()).clamp(0, 3000);
      if (learnFar == true && error.abs() < 10000) _farLeadMs = (_farLeadMs - (error * 0.8).round()).clamp(0, 10000);
      final correction = soundCorrection(error, _rate);
      final waits =
          correction.seek && waitsForPicture(errorMs: error, targetMs: target, cachedFromMs: _cachedFromMs, refetchMs: _farSettleMs);
      debugLog?.call(
        'pc=$pc target=$target phone=$position error=$error rate=$_rate rtt=${_clock.roundTripMs} '
        'lead=$_nearLeadMs/$_farLeadMs buffered=${player.state.buffer.inMilliseconds}${learnFar == null ? '' : ' started'} '
        '${waits ? 'wait' : correction.seek ? 'seek' : 'rate=${correction.rate}'}',
      );
      if (correction.seek) {
        if (waits) {
          await player.pause();
          _resumeAt = _now() + error;
          _jumpsSeen = _clock.jumps;
        } else {
          await _seekTo(player, target);
        }
        _setPhase(SoundPhase.loading);
        return;
      }
      if (correction.rate != _rate) {
        _rate = correction.rate;
        await player.setRate(_rate);
      }
      _setPhase(SoundPhase.playing);
    } catch (_) {
      // A player closing under the tick; the next one looks again.
    } finally {
      _ticking = false;
    }
  }

  // Told only when something shown changes: the tick sets the phase five times a second.
  String? _shown;
  bool _disposed = false;
  void _setPhase(SoundPhase phase) {
    _phase = phase;
    if (phase == SoundPhase.off) {
      audio?.done(this);
    } else {
      // Asked for while the PC plays, so other apps on the phone go quiet; held while it is paused.
      audio?.playing(this, phase == SoundPhase.playing || phase == SoundPhase.loading);
    }
    final shown = '$phase $statusText';
    if (shown == _shown || _disposed) return;
    _shown = shown;
    notifyListeners();
  }

  // ---- Android: another app's sound, and the headphones coming out ----

  // The PC was paused here for a passing sound, such as a call, and plays again when it ends.
  bool _pausedPc = false;

  /// The sound is the PC's: pausing it pauses the PC, as the PC's picture would otherwise run on unheard.
  @override
  void interrupt(Interruption why) {
    if (!_wanted || !(link.state?.canControl ?? false)) return;
    link.command('pause');
    _pausedPc = why == Interruption.passing;
    // Quiet now, not once the PC's next clock answer says it paused: the tick plays again only after an answer to a
    // question asked after the pause (on a slow link, past any fixed wait), and not before this. A wait for the
    // picture, or a seek settling, would otherwise play it again sooner.
    _holdUntil = _now() + 1500;
    _interruptedAt = _now();
    _resumeAt = null;
    _settling = null;
    unawaited(_player?.pause());
    unawaited(_askClock());
  }

  @override
  void carryOn() {
    if (!_pausedPc) return;
    _pausedPc = false;
    if (_wanted && (link.state?.canControl ?? false)) link.command('play');
  }

  // Headset buttons reach the PC's own media session (RemoteSession.kt), which is there while the sound is.
  @override
  void button(String action, int? value) {}

  @override
  void dispose() {
    _disposed = true;
    link.removeListener(_linkChanged);
    unawaited(_pushes.cancel());
    unawaited(turnOff());
    unawaited(proxy.dispose());
    notice.dispose();
    super.dispose();
  }
}
