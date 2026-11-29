import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Why an [AudioUser] is asked to pause.
enum Interruption {
  /// Another app took the phone's sound for good (it plays music or a video): pause, and stay paused.
  lost,

  /// A passing sound took it (a call, a navigation prompt, an alarm): pause; [AudioUser.carryOn] follows when it ends.
  passing,

  /// The headphones were unplugged, or Bluetooth went: pause rather than carry on through the speaker.
  unplugged,
}

/// Something that plays sound on the phone: the phone's own player, or the PC's sound.
abstract interface class AudioUser {
  /// Pause, for [why].
  void interrupt(Interruption why);

  /// The passing sound that paused it ended: play again.
  void carryOn();

  /// A button of the video's media session ([PhoneAudio.showVideo]): `play`, `pause`, `next`, `previous`, and with a
  /// value in milliseconds `seek-by` and `seek-to`.
  void button(String action, int? value);
}

/// The phone's video, as headsets, watches, cars and the Assistant see it through its media session.
@immutable
class SessionVideo {
  const SessionVideo({required this.title, this.detail = '', required this.playing, this.positionMs = 0, this.durationMs = 0, this.hasNext = false});
  final String title;
  final String detail;
  final bool playing;
  final int positionMs;
  final int durationMs;
  final bool hasNext;

  Map<String, Object?> toMap() => {
    'title': title,
    'detail': detail,
    'playing': playing,
    'positionMs': positionMs,
    'durationMs': durationMs,
    'hasNext': hasNext,
  };

  /// The same, apart from where it is.
  bool sameAs(SessionVideo other) =>
      other.title == title && other.detail == detail && other.playing == playing && other.durationMs == durationMs && other.hasNext == hasNext;
}

/// What Android tells an app that plays sound itself (PhoneAudio.kt), which libmpv doesn't hear: another app taking
/// the phone's sound (audio focus), the headphones coming out, and the buttons of headsets and other media controls.
///
/// One [AudioUser] at a time: whoever played last. It holds the phone's sound from when it plays until it is [done],
/// paused or not, so a call that ends gives it back.
class PhoneAudio {
  PhoneAudio({MethodChannel? channel, int Function()? now})
    : _channel = channel ?? const MethodChannel('blackpearl/audio'),
      _now = now ?? _steady;

  /// Android's, listening; null elsewhere.
  static PhoneAudio? platform() => !kIsWeb && Platform.isAndroid ? (PhoneAudio()..start()) : null;

  final MethodChannel _channel;
  final int Function() _now;
  static final Stopwatch _watch = Stopwatch()..start();
  static int _steady() => _watch.elapsedMilliseconds;

  void start() {
    _channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'focus':
          focusChanged(call.arguments as String? ?? '');
        case 'noisy':
          unplugged();
        case 'button':
          final pressed = call.arguments;
          if (pressed is String) {
            buttonPressed(pressed, null);
          } else if (pressed is Map && pressed['action'] is String) {
            final value = pressed['value'];
            buttonPressed(pressed['action'] as String, value is num ? value.round() : null);
          }
      }
      return null;
    });
  }

  AudioUser? _user;
  bool _playing = false;

  // Whether Android gave the phone's sound and hasn't taken it back.
  bool _focused = false;
  bool _asking = false;

  // Taken for good, and given up: Android says nothing more until it is asked again.
  bool _gaveUp = false;

  // How many times the sound was given up ([done]): an answer to a request from before that is about sound given up.
  int _releases = 0;

  // Paused for a passing sound: plays again when Android gives the sound back.
  bool _interrupted = false;

  @visibleForTesting
  AudioUser? get user => _user;

  /// [user] plays or stops playing. Playing takes the phone's sound from other apps, and the headphones coming out
  /// pause it.
  void playing(AudioUser user, bool playing) {
    if (!identical(user, _user)) {
      // Another one pausing says nothing about the one that plays now.
      if (!playing) return;
      _user = user;
      _playing = false;
      _interrupted = false;
    }
    if (playing == _playing) return;
    _playing = playing;
    // Played again by hand (or after the passing sound): nothing waits to resume.
    if (playing) _interrupted = false;
    if (playing && !_focused) unawaited(_ask(user));
    unawaited(invoke('playing', playing));
  }

  Future<void> _ask(AudioUser user) async {
    if (_asking) return;
    _asking = true;
    _gaveUp = false;
    final releases = _releases;
    final String? answer;
    try {
      answer = await invoke<String>('request');
    } finally {
      _asking = false;
    }
    if (releases != _releases) {
      // Given up while it asked: whoever plays since asks again.
      final now = _user;
      if (now != null && _playing && !_focused) unawaited(_ask(now));
      return;
    }
    // The phone's sound is the app's, whoever asked for it.
    if (answer == 'granted') _focused = true;
    if (!identical(user, _user)) return;
    switch (answer) {
      case 'granted':
        break;
      case 'delayed':
        // A call is on: it waits for the call to end.
        if (_playing) {
          _interrupted = true;
          user.interrupt(Interruption.passing);
        }
      default:
      // Refused outright (rare, and Android 7 during a call): it plays regardless, as it did before it asked.
    }
  }

  /// [user] was stopped on purpose (its small window closed, or it went to the PC) while a passing sound paused it: it
  /// doesn't play again when that sound ends.
  void stayPaused(AudioUser user) {
    if (identical(user, _user)) _interrupted = false;
  }

  /// [user] stopped for good (its player closed): the phone's sound goes, and its media session.
  void done(AudioUser user) {
    // Its own session only: another user's video stays.
    if (identical(user, _buttons) && _video != null) {
      _video = null;
      unawaited(invoke('video', null));
    }
    if (!identical(user, _user)) return;
    _user = null;
    _playing = _focused = _interrupted = _gaveUp = false;
    _releases++;
    unawaited(invoke('release'));
  }

  @visibleForTesting
  void focusChanged(String change) {
    final user = _user;
    if (user == null) return;
    switch (change) {
      case 'gain':
        if (_gaveUp) return;
        _focused = true;
        if (_interrupted) {
          _interrupted = false;
          user.carryOn();
        }
      case 'loss':
        _focused = _interrupted = false;
        _gaveUp = true;
        if (_playing) user.interrupt(Interruption.lost);
      case 'loss-transient':
        // Playing during the passing sound asks again, and waits for it to end.
        _focused = false;
        if (_playing) {
          _interrupted = true;
          user.interrupt(Interruption.passing);
        }
    }
  }

  @visibleForTesting
  void unplugged() {
    final user = _user;
    if (user == null) return;
    // Not after a call either: the headphones that were to hear it are gone.
    _interrupted = false;
    if (_playing) user.interrupt(Interruption.unplugged);
  }

  // ---- the video's media session ----

  SessionVideo? _video;
  int _videoAt = 0;
  AudioUser? _buttons;

  /// Shows [video] to headsets and other media controls, or takes it away (null), as while the app is in the
  /// background without a picture-in-picture window. Called as often as the video moves; Android hears again only
  /// when something changes or it jumped.
  void showVideo(AudioUser user, SessionVideo? video) {
    final shown = _video;
    if (video == null) {
      if (shown == null || !identical(user, _buttons)) return;
      _video = null;
      unawaited(invoke('video', null));
      return;
    }
    final now = _now();
    if (shown != null && identical(user, _buttons) && video.sameAs(shown)) {
      // Android moves the timeline on by itself while it plays.
      final expected = shown.positionMs + (shown.playing ? now - _videoAt : 0);
      if ((video.positionMs - expected).abs() < 2000) return;
    }
    _buttons = user;
    _video = video;
    _videoAt = now;
    unawaited(invoke('video', video.toMap()));
  }

  @visibleForTesting
  void buttonPressed(String action, int? value) {
    if (_video == null) return;
    _buttons?.button(action, value);
  }

  /// Calls Android; nothing answers elsewhere.
  @protected
  Future<T?> invoke<T>(String method, [Object? arguments]) async {
    try {
      return await _channel.invokeMethod<T>(method, arguments);
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }
}
