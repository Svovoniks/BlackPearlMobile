import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:media_kit/media_kit.dart';

import '../connection/media_channel.dart';
import '../connection/remote_link.dart';
import '../connection/transport.dart';
import '../diagnostics/crash_reports.dart';
import '../diagnostics/trail.dart';
import '../protocol/library.dart';
import 'hardware_decoding.dart';
import 'media_proxy.dart';
import 'mpv_reads.dart';
import 'phone_audio.dart';
import 'shuffle_order.dart';
import 'track_languages.dart';

/// What the phone's player does: what it opened, and how it's going.
enum PhonePlaybackPhase { idle, opening, playing, failed }

/// A change the player is waiting on the PC for: another quality of the video on screen, or another episode.
class PendingSwitch {
  const PendingSwitch.quality(String this.quality) : episode = null, audio = null, audioName = null, subtitle = null;
  const PendingSwitch.episode(EpisodeStep this.episode) : quality = null, audio = null, audioName = null, subtitle = null;
  /// Another audio track of a conversion, which the PC converts again with: its id in [PhonePlayback.audioTracks], and
  /// what to call it.
  const PendingSwitch.audio(String this.audio, String this.audioName) : quality = null, episode = null, subtitle = null;
  /// Other subtitles of a conversion, which the PC converts again for, as it draws the ones shown now or next into the
  /// picture: their id in [PhonePlayback.subtitleTracks] (`no` for none), and what to call them.
  const PendingSwitch.subtitle(String this.subtitle, String name) : quality = null, episode = null, audio = null, audioName = name;
  final String? quality;
  final EpisodeStep? episode;
  final String? audio;
  final String? audioName;
  final String? subtitle;

  /// A track switch: another audio track or other subtitles.
  bool get track => audio != null || subtitle != null;

  String get label => quality != null
      ? 'Switching to ${qualityLabel(quality!)}…'
      : subtitle == 'no'
      ? 'Turning subtitles off…'
      : track
      ? 'Switching to $audioName…'
      : 'Opening ${episode!.detail ?? episode!.title}…';
}

/// The picture on screen when another stream of the video started to open, and the shape it is shown at.
class HeldPicture {
  const HeldPicture(this.image, this.aspectRatio);
  final ui.Image image;
  final double aspectRatio;
}

/// Adds a conversion's subtitle track sent as a file ([resource]) to [player], and gives libmpv's id for it; null when
/// it couldn't be read or added.
typedef SubtitleLoader = Future<String?> Function(Player player, String resource, SourceSubtitle source);

/// A quality picked in the player that the PC didn't convert to, as the file is already as small as the conversion would
/// be: the player asks whether to convert it anyway, which saves no data but gives the phone a picture it can always
/// play.
class ConvertOffer {
  const ConvertOffer(this.quality);
  final String quality;
}

/// The next episode, offered when one ends; it plays when [deadline] passes unless the offer is canceled.
class UpNextOffer {
  const UpNextOffer({required this.step, required this.deadline, required this.length});
  final EpisodeStep step;
  final DateTime deadline;
  final Duration length;
}

/// Plays a PC's video on the phone (PHONE-REMOTE.md, "Watching on the phone"). The PC sends the video over the link;
/// [MediaProxy] hands it to libmpv. How far the phone gets goes back to the PC as `progress`, so Continue watching
/// and the watched marks are the same on both.
class PhonePlayback extends ChangeNotifier implements AudioUser {
  /// [shuffleOrder]: for tests, an order with a seeded random. [loadSubtitle]: for tests, in place of reading subtitles
  /// from the PC into libmpv.
  ///
  /// [preparePicture] and [sizePicture]: the player's video output, which the screens own (player_host.dart): made
  /// for a player as soon as there is one, and given the picture's size before a file opens. [beforeOpen]: for tests,
  /// in place of what is set on libmpv before a file opens.
  PhonePlayback({
    required this.link,
    MediaProxy? proxy,
    Player Function()? createPlayer,
    this.awayQuality = '720p',
    ShuffleOrder? shuffleOrder,
    SubtitleLoader? loadSubtitle,
    this.audio,
    this.preparePicture,
    this.sizePicture,
    this.releasePicture,
    @visibleForTesting Future<void> Function(Player player, {required bool exact})? beforeOpen,
  }) : _createPlayer = createPlayer ?? _defaultPlayer,
      _loadSubtitleWith = loadSubtitle,
      // Tests' players are no libmpv to set options on.
      _beforeOpen = beforeOpen ?? (createPlayer == null ? _setBeforeOpen : _nothingBeforeOpen),
      _shuffleOrder = shuffleOrder ?? ShuffleOrder() {
    // While the phone waits for an answer, new reads hold back for up to 4 seconds; the player plays from its cache.
    this.proxy = proxy ?? MediaProxy(reader: () => link.media, onLost: _streamLost, beforeRead: () => link.answered(const Duration(seconds: 4)));
    _linkWasUp = link.status.isConnected;
    link.addListener(_networkChanged);
  }

  final RemoteLink link;

  /// Android's audio focus, headphones and media buttons (PhoneAudio.kt); null where there are none.
  final PhoneAudio? audio;

  final SubtitleLoader? _loadSubtitleWith;
  final Future<void> Function(Player player, {required bool exact}) _beforeOpen;
  static Future<void> _nothingBeforeOpen(Player player, {required bool exact}) async {}

  /// Makes [player]'s video output; and gives it the size of the picture it is about to show.
  final void Function(Player player)? preparePicture;
  final Future<void> Function(Player player, int width, int height)? sizePicture;
  /// Stops surface updates and waits for those already using the player before disposing it.
  final Future<void> Function(Player player)? releasePicture;
  late final MediaProxy proxy;
  final Player Function() _createPlayer;

  /// The quality asked for away from home: `original`, `1080p`, `720p` or `480p`.
  String awayQuality;

  /// Loop, as on the PC: `off`, `all` (after a show's last episode its first plays) or `one` (the video replays).
  String loopMode = 'off';

  /// How long the up-next countdown runs, as on the PC.
  static const upNextLength = Duration(seconds: 15);

  /// Debug builds: libmpv's log, a line at a time.
  static void Function(String line)? debugPlayerLog;

  static Player _defaultPlayer() {
    final log = debugPlayerLog;
    final player = Player(
      configuration: PlayerConfiguration(bufferSize: 96 * 1024 * 1024, title: 'BlackPearl', logLevel: log == null ? MPVLogLevel.error : MPVLogLevel.v),
    );
    if (log != null) player.stream.log.listen((line) => log('mpv ${line.prefix}: ${line.text.trimRight()}'));
    final native = player.platform;
    if (native is NativePlayer) {
      // The link can stall for a while when the phone changes networks; mpv waits for the proxy instead of giving up.
      unawaited(native.setProperty('network-timeout', '120').catchError((_) {}));
      unawaited(native.setProperty('cache', 'yes').catchError((_) {}));
      unawaited(native.setProperty('demuxer-readahead-secs', '60').catchError((_) {}));
      keepHardwareCodecs(native.setProperty, native.videoControllerCompleter.future);
    }
    return player;
  }

  Player? _player;
  Player? get player => _player;
  StreamInfo? _stream;
  StreamInfo? get stream => _stream;
  Uri? _address;
  PhonePlaybackPhase _phase = PhonePlaybackPhase.idle;
  PhonePlaybackPhase get phase => _phase;
  String? _error;
  String? get error => _error;
  final List<StreamSubscription<Object?>> _subscriptions = [];
  Timer? _progressTimer;
  int _lastReported = -1;
  bool _ended = false;
  int _opening = 0;

  bool get active => _stream != null || _phase == PhonePlaybackPhase.opening;

  // One "viewing" per time the player screen opens; a quality change or a recovery stays in the same viewing. Whoever
  // opened a viewing stops only that one, so a late cleanup never stops the next video.
  int _viewing = 0;
  int startViewing() => ++_viewing;

  /// The player of [viewing] was left: a video still waiting to be asked for is no longer asked for, and one already
  /// asked for is let go when its answer comes. One that opened plays on until [stop].
  void cancelOpening(int viewing) {
    if (viewing == _viewing && _phase == PhonePlaybackPhase.opening && _stream == null) {
      _opening++;
      _cancelOpenTrace();
    }
  }

  // `watch` requests the PC hasn't answered yet.
  int _asking = 0;

  /// A short message for the player to show, such as a quality change that didn't work.
  final ValueNotifier<String?> notice = ValueNotifier(null);

  /// A conversion the PC declined for a quality picked here, to offer anyway ([convertAnyway]); null otherwise.
  final ValueNotifier<ConvertOffer?> convertOffer = ValueNotifier(null);

  // The video on screen the PC was asked to convert anyway: its recoveries, other audio tracks and qualities are
  // converted anyway too, rather than falling back to the file. Anything else starts without: another video, and this
  // one opened again later, which away from home would otherwise be converted at 720p, larger than the file, unasked.
  String? _convertAnyway;

  // Recoveries of a stream that stopped: the times they started, to give up after a few in a short while.
  final List<DateTime> _recoveries = [];

  String get _network => switch (link.status.path) {
    NetworkPath.home => 'home',
    NetworkPath.relayed => 'relayed',
    _ => 'away',
  };

  /// Starts [id] on the phone. [takeOver]: it's the video the PC plays now; the PC stops and the phone continues from
  /// where it was. [quality] overrides the automatic choice; [startAt] the PC's resume point. [step]: another episode
  /// of this viewing, which the player shows it is opening.
  ///
  /// One player serves the whole viewing: another quality, a recovery or another episode opens on the player already
  /// on screen. A second player got no video surface on Android, and libmpv took that for the end of the video.
  ///
  /// [audio]: for a conversion, the file's audio track to convert with. Another stream of the video on screen keeps the
  /// track playing now unless [audio] names another; a new video starts with the one the PC's preferences pick.
  ///
  /// [subtitle]: for a conversion, the file's subtitle track to show (-1: none), which the PC draws into the picture when
  /// it has to. Another stream of the video on screen keeps the subtitles picked by hand; otherwise the PC's
  /// preferences pick them.
  ///
  /// [convertAnyway]: convert even a file already as small as the conversion would be. [offerConversion]: the quality
  /// was picked here, so a conversion the PC declines for that reason is offered in [convertOffer].
  Future<bool> watch(String id, {bool takeOver = false, String? quality, int? startAt, EpisodeStep? step, QueueRef? queue, int? audio, int? subtitle, bool convertAnyway = false, bool offerConversion = false}) async {
    final attempt = ++_opening;
    final hadPlayer = _player != null;
    // Another stream of the video on screen (a quality change, a recovery): the old one plays on until the new one is
    // ready, and stays if the new one can't be had.
    final replacing = _stream?.id == id && hadPlayer;
    if (!replacing) _convertAnyway = null;
    if (convertAnyway) _convertAnyway = id;
    // How long it takes until the player shows it; one opening at a time, so an earlier one still going was replaced.
    _cancelOpenTrace();
    final trace = _openTrace = PlaybackOpenTrace.start(
      kind: replacing
          ? (_recovering ? 'recovery' : 'quality')
          : hadPlayer
          ? 'episode'
          : 'video',
      network: _network,
    );
    trace.stage('ask');
    if (replacing) {
      audio ??= await _playingAudioIndex();
      final chosen = _chosenSubtitle;
      subtitle ??= chosen == null ? null : (chosen.off ? -1 : chosen.index);
    }
    // Tracks picked by hand go with this video's other streams, and with the next episode of this viewing ([step]): by
    // language, as another file lists its tracks in its own order. Another video starts from the PC's preferences.
    final carries = replacing || step != null;
    final pickedAudio = carries ? _chosenAudio : null, pickedSubtitle = carries ? _chosenSubtitle : null;
    // Subtitles turned off by hand: off is the same in every file.
    if (!replacing && pickedSubtitle?.off == true) subtitle ??= -1;
    _handedOver = false;
    _switching = true;
    if (!replacing) {
      await _report(final_: true);
      _endUpNext();
      if (hadPlayer) {
        // Another episode: the last picture stays until the next one opens.
        unawaited(_player!.pause().catchError((_) {}));
        _setPending(PendingSwitch.episode(step ?? EpisodeStep(id: id, title: 'the next video')));
      } else {
        _phase = PhonePlaybackPhase.opening;
        _error = null;
        notifyListeners();
      }
    } else if (quality != null && !_recovering && pending.value?.track != true) {
      _setPending(PendingSwitch.quality(quality));
    }
    final StreamInfo? info;
    String? askedOn;
    _asking++;
    try {
      // The link may be coming back, as after the app was in the background: wait for it a while.
      if (!link.status.isConnected) await _whenConnected(const Duration(seconds: 20));
      if (attempt != _opening) return false;
      askedOn = _network;
      final reply = await link.ask('watch', {
        'id': id,
        'quality': quality ?? (_network == 'home' ? 'auto' : awayQuality),
        'network': _network,
        'takeOver': takeOver,
        // A video played as part of a queue: the PC's Previous, Next and Loop all follow the queue.
        if ((queue ?? (replacing ? _followed : null)) case final inQueue?) ...{'queue': inQueue.id, 'queueIndex': ?inQueue.index},
        'audio': ?audio,
        'subtitle': ?subtitle,
        // Another episode: a conversion starts with the tracks picked by hand earlier in this viewing, by language, as
        // its file has tracks of its own. PCs before 0.3.171 ignore this; [_applyTrackPreferences] then asks for them.
        if (pickedAudio case final picked? when audio == null && picked.language != null) ...{'audioLanguage': picked.language, 'audioTitle': ?picked.title},
        if (pickedSubtitle case final picked? when subtitle == null && !picked.off && picked.language != null) ...{'subtitleLanguage': picked.language, 'subtitleTitle': ?picked.title},
        if (_convertAnyway == id) 'convertAnyway': true,
      }, timeout: const Duration(seconds: 45));
      info = StreamInfo.fromJson(reply);
    } on RemoteRequestException catch (e) {
      if (attempt == _opening) {
        // The kind of refusal only: the PC's words can name the video or who plays it.
        Trail.note('playback', 'the PC refused', {'code': e.code});
        trace.failed();
        _switching = false;
        _setPending(null);
        if (hadPlayer && _stream != null) {
          _lastRefusal = e.message;
          _say(e.message);
        } else {
          _fail(e.message);
        }
      }
      return false;
    } finally {
      _asking--;
    }
    if (attempt != _opening) {
      // An answer nobody waits for any more: the PC holds a stream for it, which nothing will read. Let it go, unless
      // a newer request or stream is the PC's current one now.
      if (_asking == 0 && _stream == null && _player == null) link.tell('stream-stop', {});
      return false;
    }
    if (info == null) {
      trace.failed();
      _switching = false;
      _setPending(null);
      if (hadPlayer && _stream != null) {
        _say("The PC's answer didn't say how to play the video.");
      } else {
        _fail("The PC's answer didn't say how to play the video.");
      }
      return false;
    }
    trace.stage('open');
    // Another conversion of a video that plays on the screen (another quality, audio track or subtitles): the old stream
    // plays on until the new one can show a picture where the old one is, then the new one opens there (_switchPoint).
    Uri? readAhead;
    int? switchAt;
    final holding = _player;
    if (replacing && !_recovering && _stalledAt == null && info.hls && holding != null && holding.state.playing && !holding.state.buffering &&
        !_inBackground && _positionKnown) {
      readAhead = await proxy.open(info);
      switchAt = await _switchPoint(holding, info, readAhead, attempt);
      if (attempt != _opening || !identical(holding, _player)) {
        proxy.close(readAhead);
        return false;
      }
    }
    final stalledAt = _stalledAt;
    final playedBeforeStall = _playedBeforeStall;
    _endRecovery();
    final previousAddress = _address;
    if (!replacing) {
      // The next episode starts with the tracks picked for the last one, ahead of the PC's preferences; their places
      // were the last file's.
      _chosenAudio = pickedAudio == null ? null : (language: pickedAudio.language, title: pickedAudio.title, index: null);
      _chosenSubtitle = pickedSubtitle == null ? null : (off: pickedSubtitle.off, language: pickedSubtitle.language, title: pickedSubtitle.title, index: null);
      _tracksCarried = pickedAudio != null || pickedSubtitle != null;
    }
    _stream = info;
    _streamNetwork = askedOn;
    if (!replacing) _stalls.clear();
    final asked = quality;
    convertOffer.value = offerConversion && info.convertible && asked != null && asked != 'original' ? ConvertOffer(asked) : null;
    // Another video's answer says what comes next; another stream of this one keeps the list the player follows, unless
    // a list asked for it (the same video at another place of a queue).
    if (!replacing || queue != null) {
      _listSteps = null;
      _followed = info.queue;
    }
    _ensureShuffleList();
    _ended = false;
    _lastReported = -1;
    // Another stream of the video on screen, which played on while the PC got it ready, starts where the old one is now
    // rather than where it was when it was asked for. (A stalled one, from where it stopped.)
    final old = _player;
    final start = switchAt ?? (replacing && stalledAt == null && old != null && _positionKnown ? _positionOf(old) : startAt ?? info.positionMs);
    _openedAt = start;
    _positionKnown = false;
    _tracksApplied = false;
    _defaultSubtitle = null;
    final player = _player ??= _newPlayer();
    final address = _address = readAhead ?? await proxy.open(info, fromStart: start <= 0);
    // The pieces libmpv reads first are on their way before it asks for them.
    if (info.hls) proxy.startingAt(address, start);
    // A player that shows nothing yet has its video output at the picture's size before libmpv opens the file, when
    // the PC says the size: media_kit otherwise makes the output once libmpv has shown a first picture, and has libmpv
    // go back and decode that picture again. Not under a video on screen (the last episode's picture, the old stream
    // of a quality change): making the output takes the picture away and seeks what plays, and media_kit sizes it
    // for those once the new stream shows, behind the held picture, as before.
    if (!hadPlayer) {
      // What [prepare] started for a player made ahead ends first: an output handed to libmpv while the file opens
      // has media_kit seek to where the player says it is, which is 0:00 until the file has opened.
      var sizing = (_pictureSizing ?? Future<void>.value()).catchError((Object _) {});
      _pictureSizing = null;
      final sizePicture = this.sizePicture;
      if (sizePicture != null && info.pictureWidth > 0 && info.pictureHeight > 0) {
        final (width, height) = _lastPicture = (info.pictureWidth, info.pictureHeight);
        trace.stage('size');
        sizing = sizing.then((_) => sizePicture(player, width, height));
      }
      await sizing.timeout(const Duration(seconds: 3)).catchError((Object _) {});
      // Stopped, or replaced by another video, while the output was made: this file isn't opened, and whatever
      // replaced it goes on from a player that shows nothing.
      if (attempt != _opening || !identical(player, _player)) {
        if (identical(_stream, info)) _stream = null;
        if (_address == address) _address = null;
        proxy.close(address);
        return false;
      }
    }
    _tracks = const Tracks();
    // libmpv drops the subtitle files added to the stream it opened before.
    _subtitleFiles.clear();
    _addedSubtitles.clear();
    _deleteSubtitleFiles();
    // Another stream of the video on screen plays on only if it was playing: a video paused by hand stays paused through
    // a quality change or a recovery. (A stalled one was playing until its data ran out, unless it was paused before.)
    final play = !replacing || (stalledAt != null ? playedBeforeStall : player.state.playing);
    // The trace ends when the new stream first says where it is: libmpv has the file and shows it.
    if (identical(_openTrace, trace)) {
      _awaitingPicture = _awaitingTracks = true;
      _servedBefore = proxy.servedBytes;
    }
    // Another video starts at the keyframe before where it was left, a few seconds earlier at most: to start at
    // the exact picture libmpv decodes every picture from that keyframe on before it shows one. Another stream of the
    // video on screen starts exactly where the old one is.
    _exactSeeks = replacing || start <= 0;
    _startedFrom = null;
    _exactTimer?.cancel();
    _exactTimer = _exactSeeks ? null : Timer(const Duration(seconds: 5), () => _restoreExactSeeks(player));
    await _beforeOpen(player, exact: _exactSeeks);
    // The picture on screen stays until the new stream shows its own, rather than going black while it opens.
    if (replacing && stalledAt == null && !_recovering && play && !_inBackground) await _holdPicture(player);
    try {
      await player.open(Media(address.toString(), start: start > 0 ? Duration(milliseconds: start) : null), play: play && !_inBackground);
    } catch (_) {
      _dropHeldPicture();
      rethrow;
    }
    if (identical(_openTrace, trace)) trace.stage('load');
    _switching = false;
    // Opened paused (another stream of a paused video, or in the background), it may not say where it is until it plays,
    // so that opening isn't timed rather than timed out.
    if (!(play && !_inBackground) && identical(_openTrace, trace)) _cancelOpenTrace();
    // In the background a new video waits to play until the app is back; another stream of this one keeps what going to
    // the background decided.
    if (_inBackground && !replacing) _resumeOnReturn = true;
    // The old stream's address goes once the player has let it go.
    if (previousAddress != null && previousAddress != address) {
      unawaited(Future<void>.delayed(const Duration(seconds: 2), () => proxy.close(previousAddress)));
    }
    // The same spot running out again on a fresh stream is where the file itself ends. Another video's stall says
    // nothing about this one: taken as its end, it marked a video watched where the last one had stalled.
    _endsAt = replacing ? stalledAt : null;
    if (attempt != _opening) return true;
    _setPending(null, notify: false);
    _phase = PhonePlaybackPhase.playing;
    notifyListeners();
    _progressTimer?.cancel();
    _progressTimer = Timer.periodic(const Duration(seconds: 10), (_) {
      if (_player?.state.playing == true) unawaited(_report());
    });
    return true;
  }

  Player _newPlayer() {
    final spare = _spare;
    _spare = null;
    final player = spare ?? _createPlayer();
    if (spare == null) preparePicture?.call(player);
    _listen(player);
    return player;
  }

  // A player made before anyone asked for a video ([prepare]).
  Player? _spare;

  /// Makes the player the next video opens in, and its video output, ahead of time: libmpv and the output take a few
  /// tenths of a second to start, which a video asked for would otherwise wait for. Called while the app shows what
  /// can be played; a player that waits holds no file and plays nothing.
  void prepare() {
    _spareWanted = true;
    if (_player != null || _spare != null || _inBackground || _disposed) return;
    final player = _spare = _createPlayer();
    preparePicture?.call(player);
    // Its video output is made at the size of the last picture shown (1080p at first, and for a larger one, whose
    // output is too much to keep for a player that waits): the next video is often the same size, and then finds it
    // ready.
    final (width, height) = _lastPicture.$1 * _lastPicture.$2 <= 1920 * 1088 ? _lastPicture : (1920, 1080);
    _pictureSizing = sizePicture?.call(player, width, height);
  }

  (int, int) _lastPicture = (1920, 1080);

  // The sizing of the waiting player's video output that [prepare] started, until a video's opening has waited for it.
  Future<void>? _pictureSizing;

  void _dropSpare() {
    final spare = _spare;
    _spare = null;
    _pictureSizing?.ignore();
    _pictureSizing = null;
    if (spare != null) unawaited(_release((spare, null)));
  }

  // [prepare] was called: a player waits again once the app is back, and once the video on screen has gone.
  bool _disposed = false, _spareWanted = false;

  // From asking for another stream until it has opened, the old one running out is not the video's end.
  bool _switching = false;

  // How long before a piece starts the new stream opens there: what it takes to grab the picture on screen and for
  // libmpv to open a stream whose first pieces are already on the phone and show its first picture (about 0.4 s on an
  // emulator with the stand-in PC).
  static const int _switchLeadMs = 400;

  // How far ahead of the old stream the new one aims to open at first: about what converting and reading its first
  // pieces and the one there takes.
  static const int _switchAheadMs = 4000;

  // How long the old stream plays on at most while the new one's pieces are read; then the new one opens where the old
  // one is, as it did before.
  static const Duration _switchPatience = Duration(seconds: 20);

  // The request whose old stream plays on while the new one's pieces are read: that stream ending meanwhile is nothing
  // to recover from.
  int? _holdingFor;

  /// Where another conversion of the video on screen opens: the start of a piece just ahead of where [player] is, once
  /// the new stream's first pieces (which libmpv reads to learn what it holds) and that piece are on the phone, and
  /// [player] is [_switchLeadMs] before it. The new stream then shows its first picture where the old one is, with
  /// nothing to wait for: converted pieces start with a keyframe, so libmpv shows a piece's first picture without
  /// decoding the one before. Null opens it where the old one is now, as before: the pieces couldn't be read in
  /// [_switchPatience], or the old stream stopped meanwhile (paused, ran out of data, ended).
  Future<int?> _switchPoint(Player player, StreamInfo info, Uri address, int attempt) async {
    final segment = info.segmentMs;
    if (segment <= 0 || info.segments < 2) return null;
    bool stale() => attempt != _opening || !identical(player, _player);
    bool stopped() => !player.state.playing || player.state.buffering || player.state.completed;
    final deadline = DateTime.now().add(_switchPatience);
    _holdingFor = attempt;
    // Positions as they come wake the waits below.
    final moved = StreamController<void>.broadcast();
    final listening = player.stream.position.listen((_) => moved.add(null));
    Future<void> nextChange(Duration limit) => moved.stream.first.timeout(limit, onTimeout: () {});
    try {
      // libmpv reads a conversion's first two pieces to learn what it holds, whatever the place it opens at.
      final probe = Future.wait([proxy.prefetch(address, 0), proxy.prefetch(address, 1)]).then((both) => both.every((each) => each));
      final reads = <int, Future<bool>>{};
      // A piece, and the one after it: the PC converts them one after the other, so a piece the old stream gets to before
      // it is here is followed soon by the next.
      Future<bool> read(int piece) {
        for (final each in [piece, piece + 1]) {
          if (each < info.segments) reads[each] ??= proxy.prefetch(address, each);
        }
        return reads[piece]!;
      }

      int ahead() => ((_positionOf(player) + _switchAheadMs) / segment).ceil();
      var piece = ahead();
      // A seek back took the old stream far from the piece.
      bool far() => piece * segment - _positionOf(player) > _switchAheadMs + segment;
      while (true) {
        if (stale() || stopped() || DateTime.now().isAfter(deadline)) return null;
        // The first piece the old stream is still far enough from; after a seek back, the one ahead of where it is now.
        final reachable = ((_positionOf(player) + _switchLeadMs) / segment).ceil();
        if (piece < reachable) {
          piece = reachable;
        } else if (far()) {
          piece = ahead();
        }
        if (piece < 1 || piece >= info.segments) return null;
        final ready = Future.wait([probe, read(piece)]);
        var done = false, got = false;
        unawaited(ready.then((both) {
          done = true;
          got = both.every((each) => each);
        }));
        await Future.any([ready, nextChange(const Duration(milliseconds: 250))]);
        if (!done) continue;
        if (!got) return null;
        // Here: wait until the old stream gets there, unless it already has, or a seek took it elsewhere.
        final at = piece * segment;
        while (true) {
          if (stale() || stopped()) return null;
          final left = at - _switchLeadMs - _positionOf(player);
          if (left <= 0 || far()) break;
          await nextChange(Duration(milliseconds: left.clamp(1, 250)));
        }
        // Past it by more than a moment (a seek forward, or a slow phone), or far from it: another piece.
        if (far() || _positionOf(player) > at - _switchLeadMs + 150) continue;
        return at;
      }
    } finally {
      if (_holdingFor == attempt) _holdingFor = null;
      await listening.cancel();
      await moved.close();
    }
  }

  /// The picture shown while another stream of the video on screen opens, in place of the black of a player between
  /// two files; null when there is none. It goes once the new stream plays.
  final ValueNotifier<HeldPicture?> heldPicture = ValueNotifier(null);
  int? _heldFrom;
  Timer? _heldTimer;
  DateTime? _heldAt, _sizedAt;
  (int, int)? _heldSize;

  // Grabs the picture [player] shows. Tests' players have no libmpv, and a picture libmpv can't give is no picture.
  Future<void> _holdPicture(Player player) async {
    final native = player.platform;
    if (native is! NativePlayer) return;
    final params = player.state.videoParams;
    final width = params.w ?? player.state.width ?? 0, height = params.h ?? player.state.height ?? 0;
    // libmpv gives the picture unturned; a video its file says to turn has no picture held.
    if (width <= 0 || height <= 0 || (params.rotate ?? 0) % 180 != 0) return;
    try {
      final bytes = await native.screenshot(format: null, synchronized: false).timeout(const Duration(seconds: 1));
      if (bytes == null || bytes.length < width * height * 4 || bytes.length % height != 0) return;
      final completer = Completer<ui.Image>();
      var late = false;
      ui.decodeImageFromPixels(bytes, width, height, ui.PixelFormat.bgra8888, (image) {
        // Made after the opening went on without it: nothing shows it.
        if (late) {
          image.dispose();
        } else {
          completer.complete(image);
        }
      }, rowBytes: bytes.length ~/ height);
      final image = await completer.future.timeout(const Duration(milliseconds: 400), onTimeout: () {
        late = true;
        throw TimeoutException('picture');
      });
      _dropHeldPicture();
      final shownWidth = (params.dw ?? width).toDouble(), shownHeight = (params.dh ?? height).toDouble();
      heldPicture.value = HeldPicture(image, shownWidth / shownHeight);
      _heldFrom = null;
      _heldAt = DateTime.now();
      _sizedAt = null;
      _heldSize = (width, height);
      // However the opening goes, the picture doesn't outstay it for long.
      _heldTimer = Timer(const Duration(seconds: 20), _dropHeldPicture);
    } catch (_) {}
  }

  void _dropHeldPicture() {
    _heldTimer?.cancel();
    _heldTimer = null;
    _heldFrom = null;
    _heldAt = null;
    _sizedAt = null;
    _heldSize = null;
    final held = heldPicture.value;
    if (held == null) return;
    heldPicture.value = null;
    held.image.dispose();
  }

  // The new stream says where it is: once it moves on from where it started, it shows its own pictures. A picture of
  // another size makes media_kit size the video surface again and libmpv start its picture again, so the held one stays
  // a little past that too.
  void _newPosition(Duration position) {
    final heldAt = _heldAt;
    if (heldPicture.value == null || heldAt == null) return;
    final at = position.inMilliseconds;
    final from = _heldFrom ??= at;
    if ((at - from).abs() < 30) return;
    final now = DateTime.now();
    final sizedAt = _sizedAt;
    final settled = sizedAt != null ? now.difference(sizedAt) >= const Duration(milliseconds: 350) : now.difference(heldAt) >= const Duration(seconds: 2);
    if (!settled) return;
    _dropHeldPicture();
  }

  // How long the latest opening takes, for crash reports; and whether it has opened and waits for the player to show it.
  // [_awaitingTracks]: libmpv hasn't listed the file's tracks yet. [_servedBefore]: what the proxy had handed to the
  // player when this opening began.
  PlaybackOpenTrace? _openTrace;
  bool _awaitingPicture = false, _awaitingTracks = false;
  int _servedBefore = 0;

  void _cancelOpenTrace() {
    _awaitingPicture = _awaitingTracks = false;
    _openTrace?.cancelled();
  }

  /// What the player waits on the PC for, to show it.
  final ValueNotifier<PendingSwitch?> pending = ValueNotifier(null);
  void _setPending(PendingSwitch? value, {bool notify = true}) {
    pending.value = value;
    if (notify) notifyListeners();
  }

  // The quality the user chose in this viewing; the next episode opens at it too. [_chosenAnyway]: it was converted
  // though the file was already as small, for a file the phone can't play itself, and so is the next episode.
  String? _chosenQuality;
  bool _chosenAnyway = false;

  // Where a recovered stream started; data running out there again means the file is shorter than its header says.
  int? _endsAt;

  // Where the current player opened, and whether it has said where it is since. media_kit reports 0:00 until libmpv
  // has loaded and seeked, so until then the opening position is the player's.
  int _openedAt = 0;
  bool _positionKnown = false;
  int _positionOf(Player player) => _positionKnown ? player.state.position.inMilliseconds : _openedAt;

  /// Whether the player has said where it is since it opened; until then it is at [openedAtMs].
  bool get positionKnown => _positionKnown;
  int get openedAtMs => _openedAt;

  String? _lastRefusal;
  bool _recovering = false;

  // ---- A quality that follows the link ----
  //
  // At home the phone asks for the file itself, and away from home for a conversion. A video that started at home and
  // goes on away from it (the Wi-Fi gone, a VPN turned on) moves to the conversion it would have started with. And a
  // video that keeps running out of data steps down a quality, as long as its quality wasn't picked by hand; the next
  // episodes of the viewing open at that quality too.

  // The network the stream on screen was asked for on, the quality this viewing stepped down to, the stalls of the video
  // on screen in the last while, and when it last stepped down.
  String? _streamNetwork;
  String? _autoQuality;
  final List<DateTime> _stalls = [];
  DateTime? _steppedAt;
  // Where the player was, and when, to tell a seek from playing on; when it last jumped; and the stall under way.
  int _lastPosition = 0;
  DateTime _lastPositionAt = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _jumpedAt = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime? _stallStarted;
  Timer? _stallTimer;
  // When the link last came back. A video that stops while the link is down, or just after it came back, isn't slow:
  // it waits for the link, and recovery takes care of it.
  bool _linkWasUp = false;
  DateTime _linkUpAt = DateTime.fromMillisecondsSinceEpoch(0);
  static const Duration _afterLinkUp = Duration(seconds: 10);

  /// Stalls this long or longer, two in [stallWindow], or one of [longStall], step the quality down.
  @visibleForTesting
  static const Duration shortStall = Duration(milliseconds: 1500), longStall = Duration(seconds: 8), stallWindow = Duration(minutes: 2);

  /// The quality the viewing stepped down to on its own, if it did.
  String? get autoQuality => _autoQuality;

  bool get _canSwitchOnItsOwn =>
      _stream != null &&
      _player != null &&
      _chosenQuality == null &&
      _phase == PhonePlaybackPhase.playing &&
      pending.value == null &&
      _asking == 0 &&
      _stalledAt == null &&
      !_switching &&
      !_handedOver &&
      !_recovering;

  // A recovery opens the quality that played, unless the file itself played and the link has left home since: then the
  // conversion it would have started with away from home, as [_networkChanged] would have switched to.
  String _recoveryQuality(StreamInfo stream) {
    if (_chosenQuality != null || stream.hls || _network == 'home' || awayQuality == 'original') return stream.quality;
    final away = _automaticQuality ?? awayQuality;
    return stream.qualities.contains(away) ? away : stream.quality;
  }

  // The lower of two qualities.
  static const _qualityOrder = ['original', '1080p', '720p', '480p'];
  static String _lowerOf(String a, String b) => _qualityOrder.indexOf(b) > _qualityOrder.indexOf(a) ? b : a;

  // The quality this viewing stepped down to, but away from home never above what a video starts with there: a step
  // taken at home, from the file to 1080p, is still too much for a relay.
  String? get _automaticQuality {
    final stepped = _autoQuality;
    if (stepped == null || _network == 'home' || awayQuality == 'original') return stepped;
    return _lowerOf(stepped, awayQuality);
  }

  // Whether a video running out of data now says anything about the link's speed.
  bool get _linkSteady => link.status.isConnected && clock.now().difference(_linkUpAt) >= _afterLinkUp;

  void _forgetStall() {
    _stallTimer?.cancel();
    _stallTimer = null;
    _stallStarted = null;
  }

  void _networkChanged() {
    final up = link.status.isConnected;
    if (up && !_linkWasUp) _linkUpAt = clock.now();
    // A stall that began before the link went down isn't the link being slow either.
    if (!up) _forgetStall();
    _linkWasUp = up;
    final stream = _stream;
    final was = _streamNetwork;
    if (stream == null || was == null || !link.status.isConnected || link.status.path == NetworkPath.unknown) return;
    final now = _network;
    if (now == was) return;
    _streamNetwork = now;
    // Only leaving home changes what is asked for: away from home a conversion, where at home the file itself.
    if (was != 'home' || stream.hls || awayQuality == 'original' || !_canSwitchOnItsOwn) return;
    final quality = _automaticQuality ?? awayQuality;
    if (!stream.qualities.contains(quality)) return;
    Trail.note('playback', 'left home', {'network': now, 'quality': quality});
    unawaited(watch(stream.id, quality: quality, startAt: _positionOf(_player!)));
  }

  void _watchPosition(Duration position) {
    final now = clock.now(), ms = position.inMilliseconds;
    final expected = _lastPosition + now.difference(_lastPositionAt).inMilliseconds * 2;
    if (ms < _lastPosition - 1000 || ms > expected + 2500) _jumpedAt = now;
    _lastPosition = ms;
    _lastPositionAt = now;
  }

  void _bufferingChanged(Player player, bool buffering) {
    if (!identical(player, _player)) return;
    final now = clock.now();
    if (buffering) {
      // Data running out while it plays, not a seek's wait, a video still opening, or the link gone or just back.
      if (!player.state.playing || !_positionKnown || _switching || now.difference(_jumpedAt) < const Duration(seconds: 5) || !_linkSteady) {
        _forgetStall();
        return;
      }
      _stallStarted = now;
      _stallTimer?.cancel();
      _stallTimer = Timer(longStall, () => _stalled(longStall));
      return;
    }
    _stallTimer?.cancel();
    final started = _stallStarted;
    _stallStarted = null;
    if (started != null && now.difference(started) >= shortStall && now.difference(started) < longStall) _stalled(now.difference(started));
  }

  void _stalled(Duration length) {
    _stallStarted = null;
    final stream = _stream;
    if (stream == null || _chosenQuality != null || !_linkSteady) return;
    final now = clock.now();
    _stalls
      ..add(now)
      ..removeWhere((at) => now.difference(at) > stallWindow);
    Trail.note('playback', 'stalled', {'seconds': length.inMilliseconds ~/ 1000, 'quality': stream.quality, 'network': _network});
    if (length < longStall && _stalls.length < 2) return;
    final steppedAt = _steppedAt;
    if (steppedAt != null && now.difference(steppedAt) < const Duration(seconds: 45)) return;
    final at = stream.qualities.indexOf(stream.quality);
    if (at < 0 || at + 1 >= stream.qualities.length || !_canSwitchOnItsOwn) return;
    var lower = stream.qualities[at + 1];
    // Away from home, the file steps straight down to what a video starts with there.
    if (_network != 'home' && awayQuality != 'original' && stream.qualities.contains(awayQuality)) lower = _lowerOf(lower, awayQuality);
    _steppedAt = now;
    _stalls.clear();
    _autoQuality = lower;
    Trail.note('playback', 'quality lowered', {'from': stream.quality, 'to': lower, 'network': _network});
    _say('The connection is slow: switching to ${qualityLabel(lower)}.');
    unawaited(watch(stream.id, quality: lower, startAt: _positionOf(_player!)));
  }

  /// Opens the same video again at another quality, from where it is now.
  Future<void> changeQuality(String quality) async {
    final current = _stream;
    if (current == null || pending.value?.quality == quality || pending.value?.episode != null) return;
    // Another audio track or subtitles on their way finish first: they are converted at the quality playing now.
    if (pending.value case final track? when track.track) {
      if (quality != current.quality) _say('${_waitFor(track)}, then pick the quality.');
      return;
    }
    if (pending.value == null && quality == current.quality) return;
    final player = _player;
    // Where it stopped while stalled; the opening position until the player has said where it is.
    final position = _stalledAt ?? (player == null ? current.positionMs : _positionOf(player));
    // The next episode opens at the quality chosen here, once the PC has given it.
    if (await watch(current.id, quality: quality, startAt: position, offerConversion: true)) {
      _chosenQuality = quality;
      _chosenAnyway = false;
    }
  }

  /// Converts the video on screen at [quality] though the PC said the file is already as small: for a file the phone
  /// can't play itself. Its recoveries and other tracks stay converted.
  Future<void> convertAnyway(String quality) async {
    convertOffer.value = null;
    final current = _stream;
    if (current == null || current.hls) return;
    if (pending.value != null) {
      _say('Wait for the switch to finish, then pick ${qualityLabel(quality)} again.');
      return;
    }
    final player = _player;
    final position = _stalledAt ?? (player == null ? current.positionMs : _positionOf(player));
    if (await watch(current.id, quality: quality, startAt: position, convertAnyway: true)) {
      _chosenQuality = quality;
      _chosenAnyway = true;
    }
  }

  // The codec list again, just before a file opens: once media_kit's VideoController is attached, this waits for it,
  // so its own list can't land between this one and the decoder starting. And whether the file starts at the exact
  // picture ([exact]) or at the keyframe before it.
  static Future<void> _setBeforeOpen(Player player, {required bool exact}) async {
    final native = player.platform;
    if (native is! NativePlayer) return;
    await native.setProperty('hwdec-codecs', hardwareCodecs).catchError((_) {});
    await native.setProperty('hr-seek', exact ? 'yes' : 'no').catchError((_) {});
  }

  // Whether libmpv goes to the exact picture it is told to (media_kit's setting), rather than the keyframe before it;
  // where the player said it was first, since it opened at a keyframe; and what sets it back when the player doesn't
  // play on, as one that opened paused.
  bool _exactSeeks = true;
  Duration? _startedFrom;
  Timer? _exactTimer;

  void _restoreExactSeeks(Player player) {
    _exactTimer?.cancel();
    _exactTimer = null;
    if (_exactSeeks) return;
    _exactSeeks = true;
    final native = player.platform;
    if (native is NativePlayer) unawaited(native.setProperty('hr-seek', 'yes').catchError((Object _) {}));
  }

  /// Waits until the link is connected, or [limit] has passed.
  Future<void> _whenConnected(Duration limit) {
    if (link.status.isConnected) return Future.value();
    final done = Completer<void>();
    void check() {
      if (link.status.isConnected && !done.isCompleted) done.complete();
    }

    link.addListener(check);
    final timer = Timer(limit, () {
      if (!done.isCompleted) done.complete();
    });
    return done.future.whenComplete(() {
      timer.cancel();
      link.removeListener(check);
    });
  }

  void _say(String text) {
    notice.value = null;
    notice.value = text;
  }

  // Where the video stopped when the data ran out, while it waits to be fetched again; null while it plays. Until a new
  // stream plays, nothing is reported: a finished libmpv player starts again from 0:00 when Play is pressed.
  int? _stalledAt;
  Timer? _retryTimer, _giveUpTimer;
  bool _waitingForLink = false;

  /// The player ran out of video before its end: the PC gave the stream up (the phone was away longer than it waits)
  /// or the link failed. Ask for it again from where it stopped. While the link is down it waits for it to come back,
  /// for up to three minutes; a request that fails is tried again. After a few tries in a short while, it says so.
  Future<void> _recover() async {
    final stream = _stream;
    if (stream == null || _player == null || _stalledAt == null) return;
    _retryTimer?.cancel();
    // Three minutes from the stall at most, however the tries go.
    // In the background, where the link may stop altogether, the video waits for the app to come back and gets its three
    // minutes from then: it used them up and ended in an error, however briefly the user had looked away.
    if (!_inBackground) {
      _giveUpTimer ??= Timer(const Duration(minutes: 3), () => _giveUp(link.status.isConnected
          ? _lastRefusal ?? 'The video stopped coming from the PC. Check the connection and try again.'
          : 'Lost the connection to the PC. Open the video again from the Library to carry on where it stopped.'));
    }
    // One request at a time; another one (a quality change) in flight brings its own new stream, or tries again later.
    if (_recovering || _asking > 0) {
      _retryTimer?.cancel();
      _retryTimer = Timer(const Duration(seconds: 5), () => unawaited(_recover()));
      return;
    }
    if (!link.status.isConnected) {
      _waitForLink();
      return;
    }
    final now = DateTime.now();
    _recoveries.removeWhere((at) => now.difference(at) > const Duration(minutes: 2));
    if (_recoveries.length >= 3) {
      _giveUp(_lastRefusal ?? 'The video stopped coming from the PC. Check the connection and try again.');
      return;
    }
    _recoveries.add(now);
    _recovering = true;
    final bool ok;
    try {
      ok = await watch(stream.id, quality: _recoveryQuality(stream), startAt: _stalledAt);
    } finally {
      _recovering = false;
    }
    // Still the stalled stream: try again shortly (or once the link is back), within the same budget.
    if (!ok && identical(_stream, stream) && _stalledAt != null) {
      _retryTimer?.cancel();
      _retryTimer = Timer(const Duration(seconds: 5), () => unawaited(_recover()));
    }
  }

  void _giveUp(String message) {
    if (_stalledAt == null) return;
    _endRecovery();
    // A request still in flight is answered to nobody, and the PC lets the stream go now rather than when the error is
    // dismissed.
    _opening++;
    _fail(message);
    if (_stream != null) link.tell('stream-stop', {});
    _stream = null;
  }

  void _waitForLink() {
    if (_waitingForLink) return;
    _waitingForLink = true;
    link.addListener(_linkChanged);
  }

  void _linkChanged() {
    if (!link.status.isConnected) return;
    link.removeListener(_linkChanged);
    _waitingForLink = false;
    unawaited(_recover());
  }

  void _endRecovery() {
    _retryTimer?.cancel();
    _giveUpTimer?.cancel();
    _giveUpTimer = null;
    if (_waitingForLink) link.removeListener(_linkChanged);
    _waitingForLink = false;
    _stalledAt = null;
    _lastRefusal = null;
  }

  /// The proxy found the PC's stream gone, or the link down for too long: recover from where the player is.
  void _streamLost(StreamInfo lost) {
    final player = _player;
    // A read of a stream already replaced (another quality) failing is no news, nor is one while a new stream of the same
    // video is being asked for: the PC lets the old one go before it answers.
    if (!identical(lost, _stream) || player == null || _stalledAt != null || _phase != PhonePlaybackPhase.playing || _asking > 0 || _holdingFor != null || _handedOver) return;
    _stalledAt = _positionOf(player);
    _playedBeforeStall = player.state.playing;
    _lastRefusal = null;
    unawaited(_recover());
  }

  // Whether the video played when its stream stalled, rather than waited paused: the new stream does the same.
  bool _playedBeforeStall = true;

  // The file's tracks as libmpv last listed them. At the end of a file media_kit empties its list, and libmpv, which
  // keeps the file open, doesn't list them again when it plays on (Loop one, Previous, a seek back): the list stays here.
  Tracks _tracks = const Tracks();

  /// The tracks of the video on screen.
  Tracks get tracks => _tracks;

  /// Whether a position is the end of the video rather than where the data ran out.
  bool _atEnd(Player player) {
    var duration = player.state.duration.inMilliseconds;
    if (duration <= 0) duration = _stream?.durationMs ?? 0;
    return duration <= 0 || player.state.position.inMilliseconds >= duration - 15000;
  }

  void _listen(Player player) {
    _subscriptions.add(player.stream.position.listen((position) {
      // Not the old stream's, while another of this video opens: until the new one has said where it is, the player is at
      // the place it opened at (media_kit reports 0:00 meanwhile).
      if (position > Duration.zero && identical(player, _player) && !_switching) {
        _watchPosition(position);
        _newPosition(position);
        if (!_positionKnown) {
          final address = _address;
          if (address != null) proxy.playing(address);
        }
        _positionKnown = true;
        // Once it plays on from where it started, the player goes exactly where it is told again. (Not at its first
        // word: libmpv says where it will start before it has gone there.)
        if (!_exactSeeks) {
          final from = _startedFrom ??= position;
          if ((position - from).abs() >= const Duration(milliseconds: 300)) _restoreExactSeeks(player);
        }
        _syncAudio(moved: true);
        if (_awaitingPicture) {
          _awaitingPicture = _awaitingTracks = false;
          _openTrace?.opened(bytes: proxy.servedBytes - _servedBefore);
        }
      }
    }));
    _subscriptions.add(player.stream.buffering.listen((buffering) => _bufferingChanged(player, buffering)));
    _subscriptions.add(player.stream.videoParams.listen((params) {
      if ((params.dw ?? 0) <= 0 || heldPicture.value == null || _switching) return;
      // The same size as the held picture: nothing starts again.
      _sizedAt = (params.w, params.h) == _heldSize ? DateTime.now().subtract(const Duration(seconds: 1)) : DateTime.now();
    }));
    _subscriptions.add(player.stream.playing.listen((playing) {
      // A pause is a natural moment to save where the phone is.
      if (!playing) unawaited(_report());
      // Playing again, as after going back from the end, cancels the up-next countdown.
      if (playing && upNext.value != null) _endUpNext();
      notifyListeners();
    }));
    _subscriptions.add(player.stream.completed.listen((completed) {
      if (_stream == null || !identical(player, _player) || _switching || _handedOver) return;
      // Seeking back or playing again after the end: the next end counts again.
      if (!completed) {
        _ended = false;
        return;
      }
      // libmpv also says "completed" when the data runs out mid-video.
      final position = _positionOf(player);
      final shortFile = _endsAt != null && (position - _endsAt!).abs() < 3000;
      if (!_atEnd(player) && !shortFile) {
        if (_stalledAt == null) {
          _stalledAt = position;
          // It played up to where the data ran out.
          _playedBeforeStall = true;
          _lastRefusal = null;
        }
        unawaited(_recover());
        return;
      }
      if (_ended) return;
      _ended = true;
      unawaited(_report(final_: true));
      _videoEnded();
      notifyListeners();
    }));
    _subscriptions.add(player.stream.tracks.listen((tracks) {
      bool any(Iterable<String> ids) => ids.any((id) => id != 'auto' && id != 'no');
      final listed = any(tracks.video.map((t) => t.id)) || any(tracks.audio.map((t) => t.id)) || any(tracks.subtitle.map((t) => t.id));
      if (listed && identical(player, _player)) {
        _tracks = tracks;
        // libmpv has read what the file holds; its first picture is next.
        if (_awaitingTracks && !_switching) {
          _awaitingTracks = false;
          _openTrace?.stage('show');
        }
      }
      unawaited(_applyTrackPreferences());
    }));
    _subscriptions.add(player.stream.error.listen((message) {
      if (kDebugMode) debugPrint('player: $message');
    }));
  }

  // ---- Android's audio focus, headphones and media buttons ----

  @override
  void notifyListeners() {
    _syncAudio();
    super.notifyListeners();
  }

  // Tells [audio] whether the video plays, and what its media session shows: nothing while the app is in the
  // background without a picture-in-picture window, where the video waits. [moved]: only the position changed, which
  // happens several times a second; whether there is a next episode is worked out again only on other changes.
  bool _sessionHasNext = false;
  void _syncAudio({bool moved = false}) {
    final audio = this.audio;
    if (audio == null) return;
    final player = _player, stream = _stream;
    if (player == null && stream == null) {
      audio.done(this);
      return;
    }
    final playing = player?.state.playing ?? false;
    audio.playing(this, playing);
    if (stream == null || player == null || _inBackground) {
      audio.showVideo(this, null);
      return;
    }
    final duration = player.state.duration.inMilliseconds;
    if (!moved) _sessionHasNext = nextEpisode != null;
    audio.showVideo(
      this,
      SessionVideo(
        title: stream.title,
        detail: stream.detail ?? '',
        playing: playing,
        positionMs: _positionOf(player),
        durationMs: duration > 0 ? duration : stream.durationMs,
        hasNext: _sessionHasNext,
      ),
    );
  }

  // While the next episode opens, the last one's picture stays, but it doesn't play or seek any more (as in the player).
  bool get _switchingEpisode => pending.value?.episode != null;

  @override
  void interrupt(Interruption why) {
    final player = _player;
    if (player != null && player.state.playing) unawaited(player.pause());
  }

  @override
  void carryOn() {
    final player = _player;
    if (player == null || _switchingEpisode) return;
    // The call ended while the app was away: the video waits for it to come back, as it would have.
    if (_inBackground) {
      _resumeOnReturn = true;
      return;
    }
    unawaited(player.play());
  }

  @override
  void button(String action, int? value) {
    final player = _player;
    if (player == null || _stream == null) return;
    switch (action) {
      case 'next':
        unawaited(next());
      case 'previous':
        unawaited(previous());
      case _ when _switchingEpisode:
        return;
      case 'play':
        unawaited(player.play());
      case 'pause':
        unawaited(player.pause());
      case 'seek-by' || 'seek-to' when value != null:
        final duration = player.state.duration.inMilliseconds;
        var target = action == 'seek-to' ? value : _positionOf(player) + value;
        if (duration > 0 && target > duration) target = duration;
        unawaited(player.seek(Duration(milliseconds: target < 0 ? 0 : target)));
    }
  }

  // ---- Episodes, Loop and up next ----

  EpisodeStep? get previousEpisode => _shuffleReady ? _shuffledStep(forward: false) : _listSteps != null ? _listSteps!.previous : _stream?.previous;
  EpisodeStep? get nextEpisode => _shuffleReady ? _shuffledStep(forward: true) : _listSteps != null ? _listSteps!.next : _stream?.next;
  // Shuffle starts a new round with Loop all instead of going back to the first.
  EpisodeStep? get _firstEpisode => _shuffleReady ? null : _listSteps != null ? _listSteps!.first : _stream?.first;

  // ---- Shuffle ----

  bool _shuffle = false;

  /// Shuffle, as on the PC: Next, Previous and up next follow a random order of the show's regular episodes, or of the
  /// queue's videos, each once; Loop all then starts a new round. Needs a PC that lists its shows and queues.
  bool get shuffle => _shuffle;
  set shuffle(bool value) {
    if (value == _shuffle) return;
    _shuffle = value;
    _shuffleOrder.reset();
    // Turned on again, it asks for a list the PC couldn't give before.
    _shuffleFailed = null;
    _ensureShuffleList();
    notifyListeners();
  }

  /// Whether the PC can list what shuffle picks from (BrowseRequest.episodesOf and queue).
  bool get canShuffle => link.features.contains('queues');
  bool get _shuffling => _shuffle && canShuffle;

  // Shuffle steps once it has its list, or while it waits for one; a list the PC couldn't give leaves the usual order.
  bool get _shuffleReady => _shuffling && _shuffleFailed != _wantedShuffleList;
  String? _shuffleFailed;

  /// Whether the video is part of a show or a queue, so Previous and Next have somewhere to go.
  bool get inList => _followed != null || _stream?.previous != null || _stream?.next != null || _stream?.first != null;

  final ShuffleOrder _shuffleOrder;
  // The list shuffle picks from: a queue's videos, or a show's episodes, and which one it is.
  ({String scope, String? queueId, List<LibraryEntry> entries})? _shuffleList;
  String? _shuffleLoading;

  /// Whether shuffle still waits for the list it picks from.
  bool get shuffleLoading => _shuffling && _shuffleLoading != null;

  // The list the playing video shuffles in: the queue it plays from, or its show's episodes.
  String? get _wantedShuffleList {
    final stream = _stream;
    if (stream == null) return null;
    final followed = _followed;
    if (followed != null) return 'queue:${followed.id}';
    final list = _shuffleList;
    // Another episode of the show already listed keeps the list, and the order.
    if (list != null && list.queueId == null && list.entries.any((e) => e.id == stream.id)) return list.scope;
    return 'episodes:${stream.id}';
  }

  void _ensureShuffleList() {
    if (!_shuffling || !inList) return;
    final wanted = _wantedShuffleList;
    if (wanted == null || wanted == _shuffleList?.scope || wanted == _shuffleLoading || wanted == _shuffleFailed) return;
    unawaited(_loadShuffleList(wanted));
  }

  Future<void> _loadShuffleList(String wanted) async {
    final stream = _stream;
    if (stream == null) return;
    _shuffleLoading = wanted;
    final queueId = _followed?.id;
    var request = queueId != null ? BrowseRequest(queue: queueId) : BrowseRequest(episodesOf: stream.id);
    final entries = <LibraryEntry>[];
    try {
      // Every page: a long show is listed 40 episodes at a time.
      for (var pages = 0; pages < 200; pages++) {
        final page = LibraryPage.fromJson(await link.ask('browse', request.toJson()));
        entries.addAll(page.entries);
        if (!page.hasMore) break;
        request = request.nextPage();
      }
    } catch (_) {
      // Without the list, Next follows the usual order.
      if (_shuffleLoading == wanted) {
        _shuffleLoading = null;
        _shuffleFailed = wanted;
      }
      notifyListeners();
      return;
    }
    if (_shuffleLoading != wanted) return;
    _shuffleLoading = null;
    // A show's list is named by its first episode, so every episode of it shares one order.
    final scope = queueId != null ? wanted : 'show:${entries.isEmpty ? stream.id : entries.first.id}';
    _shuffleList = (scope: scope, queueId: queueId, entries: entries);
    notifyListeners();
  }

  // The step shuffle takes from the playing video: a random one this round hasn't played, or back to the one before.
  EpisodeStep? _shuffledStep({required bool forward}) {
    final stream = _stream;
    final list = _shuffleList;
    if (stream == null || list == null || _shuffleLoading != null) return null;
    if ((list.queueId != null) != (_followed != null)) return null;
    return shuffledStep(_shuffleOrder, scope: list.scope, entries: list.entries, inQueue: list.queueId != null, current: stream.id,
        place: stream.queue?.index, loop: loopMode == 'all', forward: forward);
  }

  /// Shuffle's step from [current] in [entries], a queue's videos or a show's episodes: forward, a random one this round
  /// hasn't played; back, the one that played before. A show shuffles its regular episodes; specials only when there is
  /// nothing else.
  @visibleForTesting
  static EpisodeStep? shuffledStep(ShuffleOrder order, {required String scope, required List<LibraryEntry> entries, required bool inQueue,
      required String current, int? place, required bool loop, required bool forward}) {
    var pool = entries.where((e) => e.playable || e.id == current).toList();
    if (!inQueue) {
      final regular = pool.where((e) => e.season != 0 || e.id == current).toList();
      if (regular.any((e) => e.id != current)) pool = regular;
    }
    final ids = [for (final e in pool) e.id];
    final id = forward ? order.next(scope, current, ids, loop: loop) : order.previous(scope, current, ids);
    if (id == null) return null;
    // A video queued twice plays from a place other than the current one.
    final entry = pool.firstWhere((e) => e.id == id && e.index != place, orElse: () => pool.firstWhere((e) => e.id == id));
    return EpisodeStep.ofEntry(entry, inQueue: inQueue);
  }

  // What Previous, Next and up next follow: the queue played from (null: the show's episodes), and, after the player
  // switched lists, the steps worked out from that list here.
  QueueRef? _followed;
  ({EpisodeStep? previous, EpisodeStep? next, EpisodeStep? first})? _listSteps;

  /// The saved queue Previous and Next follow, or null for the show's episodes.
  QueueRef? get followed => _followed;

  /// Follows [entries], a queue's videos ([queue]) or the show's episodes (null), from now on, as the PC's player does
  /// when another list is chosen: the video carries on, Previous and Next step through the list from its place, and in
  /// a queue that doesn't have it, Next starts the queue from its first video.
  void followList(QueueRef? queue, List<LibraryEntry> entries) {
    final stream = _stream;
    if (stream == null) return;
    // A queue may repeat a video. Preserve its position only when it still names this video in the selected list.
    final prior = queue != null && queue.id == stream.queue?.id ? stream.queue?.index : null;
    final place = queue == null
        ? null
        : prior != null && entries.any((e) => e.id == stream.id && e.index == prior)
        ? prior
        : entries.where((e) => e.id == stream.id).firstOrNull?.index;
    _followed = queue?.at(place);
    _listSteps = stepsIn(entries, stream.id, place, inQueue: queue != null);
    _ensureShuffleList();
    notifyListeners();
  }

  /// Previous, Next and Loop all's start in a list, from the video [id] (at [place] when it is there twice).
  @visibleForTesting
  static ({EpisodeStep? previous, EpisodeStep? next, EpisodeStep? first}) stepsIn(List<LibraryEntry> entries, String id, int? place, {required bool inQueue}) {
    var at = place == null ? -1 : entries.indexWhere((e) => e.id == id && e.index == place);
    if (at < 0) at = entries.indexWhere((e) => e.id == id);
    EpisodeStep step(LibraryEntry entry) => EpisodeStep.ofEntry(entry, inQueue: inQueue);
    if (at < 0) {
      // A queue without the video starts from its first one, as on the PC; a show's list without it has nothing to step to.
      final start = inQueue ? entries.where((e) => e.playable).firstOrNull : null;
      return (previous: null, next: start == null ? null : step(start), first: null);
    }
    LibraryEntry? previous, next, first;
    for (var i = at - 1; i >= 0 && previous == null; i--) {
      if (entries[i].playable) previous = entries[i];
    }
    for (var i = at + 1; i < entries.length && next == null; i++) {
      if (entries[i].playable) next = entries[i];
    }
    if (next == null) {
      for (var i = 0; i < entries.length && first == null; i++) {
        if (i != at && entries[i].playable) first = entries[i];
      }
    }
    return (previous: previous == null ? null : step(previous), next: next == null ? null : step(next), first: first == null ? null : step(first));
  }

  /// Plays a listed video: from a queue ([queue]) or the show's episodes. The player follows that list once the video
  /// has started, from the PC's answer, so a video that can't be had leaves the list it followed as it was.
  Future<bool> playListed(LibraryEntry entry, QueueRef? queue) async {
    final step = EpisodeStep.ofEntry(entry, inQueue: queue != null);
    if (pending.value?.episode?.id == step.id) return false;
    return watch(step.id, quality: _chosenQuality ?? _automaticQuality, convertAnyway: _chosenAnyway, step: step, queue: queue?.at(entry.index));
  }

  /// Whether Previous goes back to the start of this video rather than to the episode before: once it has played more
  /// than 3 seconds, or after it ended, as on the PC.
  bool get previousRestarts {
    final player = _player;
    if (player == null || _stream == null) return false;
    return _ended || _positionOf(player) > 3000;
  }

  /// Previous: back to the start of this video, or near the start, the episode before it.
  Future<void> previous() async {
    final player = _player;
    if (player == null) return;
    if (previousRestarts || previousEpisode == null) {
      _endUpNext();
      _ended = false;
      await player.seek(Duration.zero);
      await player.play();
      return;
    }
    final back = previousEpisode!;
    // Already on its way: a second press waits for it, and leaves its step back marked.
    if (pending.value?.episode?.id == back.id) return;
    // Back with Shuffle retraces what played.
    if (_shuffleReady) _shuffleOrder.goingBack(back.id);
    // Refused: a later pick of that video by hand is a new step, not this one back.
    if (!await playEpisode(back)) _shuffleOrder.goingBack(null);
  }

  /// Next: the episode after this one.
  Future<void> next() async {
    final step = nextEpisode;
    if (step != null) await playEpisode(step);
  }

  /// Plays another episode on the same player, with the quality and tracks chosen in this viewing.
  Future<bool> playEpisode(EpisodeStep step) async {
    if (pending.value?.episode?.id == step.id) return false;
    final followed = _followed;
    return watch(step.id, quality: _chosenQuality ?? _automaticQuality, convertAnyway: _chosenAnyway, step: step, queue: followed != null && step.queueIndex != null ? followed.at(step.queueIndex) : null);
  }

  /// The next episode, offered when this one ends.
  final ValueNotifier<UpNextOffer?> upNext = ValueNotifier(null);
  Timer? _upNextTimer;

  void _videoEnded() {
    final stream = _stream;
    final player = _player;
    if (stream == null || player == null) return;
    final (replay, step) = afterEnd(loopMode, nextEpisode, _firstEpisode);
    if (replay) {
      unawaited(_replay());
      return;
    }
    if (step == null) return;
    final offer = UpNextOffer(step: step, deadline: DateTime.now().add(upNextLength), length: upNextLength);
    upNext.value = offer;
    _upNextTimer?.cancel();
    _upNextTimer = Timer(upNextLength, () {
      if (identical(upNext.value, offer)) unawaited(playUpNext());
    });
  }

  /// What follows the end of [stream], as on the PC: Loop one replays it; otherwise the next episode is offered, or with
  /// Loop all the show's first; Loop all with nothing else to play replays it.
  @visibleForTesting
  static (bool replay, EpisodeStep? offer) afterEnd(String loopMode, EpisodeStep? next, EpisodeStep? first) {
    if (loopMode == 'one') return (true, null);
    final step = next ?? (loopMode == 'all' ? first : null);
    if (step == null) return (loopMode == 'all', null);
    return (false, step);
  }

  Future<void> _replay() async {
    final player = _player;
    if (player == null) return;
    _ended = false;
    await player.seek(Duration.zero);
    await player.play();
  }

  /// Plays the offered episode now.
  Future<void> playUpNext() async {
    final offer = upNext.value;
    _endUpNext();
    if (offer != null) await playEpisode(offer.step);
  }

  /// Stays on this episode.
  void cancelUpNext() => _endUpNext();

  void _endUpNext() {
    _upNextTimer?.cancel();
    _upNextTimer = null;
    upNext.value = null;
  }

  // ---- Tracks ----

  // What the user chose for this video, kept across another quality or a recovery of it: a language and title for
  // audio, and for subtitles also "off".
  // [index]: the track's place among the file's audio (or subtitle) tracks, from 0, as the PC and libmpv both order
  // them.
  ({String? language, String? title, int? index})? _chosenAudio;
  ({bool off, String? language, String? title, int? index})? _chosenSubtitle;
  bool _tracksApplied = false;
  String? _defaultSubtitle;
  // The video on screen is another episode, and [_chosenAudio] or [_chosenSubtitle] came with it from an earlier one.
  bool _tracksCarried = false;
  // The audio of such an episode was switched to the one picked; its subtitles follow once the new conversion is open.
  bool _subtitlesToFollow = false;

  // The track of another file that is the one picked, as the PC finds it from the language and title the phone sends
  // (SessionTracks.Match): one in the same language, the same title first, else the first in it. Titles compare without
  // case and without what isn't the track's own ([trackTitle]). With no language known, the same title only.
  static T? _matchPicked<T>(List<T> tracks, String? language, String? title, String? Function(T) languageOf, String? Function(T) titleOf) {
    final name = trackTitle(title)?.toLowerCase();
    bool sameName(T t) => name != null && trackTitle(titleOf(t))?.toLowerCase() == name;
    if (language == null) return tracks.where(sameName).firstOrNull;
    final inLanguage = tracks.where((t) => languageOf(t) == language).toList();
    return inLanguage.where(sameName).firstOrNull ?? inLanguage.firstOrNull;
  }

  /// A track's own title, as the PC reads it (ChosenTrack.Title): without the language a player appends
  /// ("Full - [English]") and never its number ("Track 3"), which another file gives to another track. Null for none.
  @visibleForTesting
  static String? trackTitle(String? name) {
    var title = (name ?? '').replaceFirst(RegExp(r'\s*-\s*\[[^\]]+\]$'), '').trim();
    title = title.replaceFirst(RegExp(r'\s*·\s*(detected|identifying language)$', caseSensitive: false), '').trim();
    return title.isEmpty || RegExp(r'^(Track\s*\d+|Track|Detected)$', caseSensitive: false).hasMatch(title) ? null : title;
  }

  static AudioTrack? _matchChosen(List<AudioTrack> tracks, ({String? language, String? title, int? index}) chosen) =>
      _matchPicked(tracks, chosen.language, chosen.title, (t) => TrackLanguages.languageOf(t.language, t.title), (t) => t.title);

  static SubtitleTrack? _matchChosenSubtitle(List<SubtitleTrack> tracks, ({bool off, String? language, String? title, int? index}) chosen) =>
      _matchPicked(tracks, chosen.language, chosen.title, (t) => TrackLanguages.languageOf(t.language, t.title), (t) => t.title);

  // A conversion of another episode that a PC before 0.3.171 started on its own preferences, as it didn't hear which
  // tracks were picked for the last one: the phone asks for them, audio first, as each takes the PC a moment.
  // Another audio track is another conversion, which brings the subtitles' turn with it ([_subtitlesToFollow]).
  // Subtitles the PC would have to draw into the picture are left as the PC started: drawing them in again can take it
  // long enough that it answers with none, which would turn the pick off for the episodes after.
  Future<void> _followCarried(({String? language, String? title, int? index})? audio, ({bool off, String? language, String? title, int? index})? subtitle) async {
    // Something the user asked for is on its way: it decides, and nothing is said about a pick they didn't make here.
    if (pending.value != null) return;
    final converted = _convertedAudio, stream = _stream;
    if (audio?.language != null && converted != null && stream?.audioTrack != null) {
      final want = _matchChosen(converted, audio!);
      if (want != null && want.id != '${stream!.audioTrack! + 1}') {
        _subtitlesToFollow = subtitle != null;
        await chooseAudio(want);
        // Refused, or not asked for after all: the subtitles follow on the conversion playing now, not on a later one.
        if (!identical(_stream, stream)) return;
        _subtitlesToFollow = false;
      }
    }
    final now = _stream, listed = _convertedSubtitles;
    if (subtitle == null || now == null || listed == null || pending.value != null) return;
    final shown = now.subtitleTrack == null ? null : '${now.subtitleTrack! + 1}';
    final burned = now.burnedSubtitle != null;
    if (subtitle.off) {
      if (shown != null && !burned) await chooseSubtitle(null);
    } else if (subtitle.language != null) {
      final want = _matchChosenSubtitle(listed, subtitle);
      final index = want == null ? null : int.tryParse(want.id);
      if (want != null && want.id != shown && !burned && index != null && now.sourceSubtitle(index - 1)?.burn == false) await chooseSubtitle(want);
    }
  }

  static List<AudioTrack> audioChoices(Tracks tracks) => tracks.audio.where((t) => t.id != 'auto' && t.id != 'no').toList();
  static List<SubtitleTrack> subtitleChoices(Tracks tracks) => tracks.subtitle.where((t) => t.id != 'auto' && t.id != 'no').toList();

  /// The audio tracks to offer: the file's, as the player lists them, or for a conversion, the file's as the PC lists
  /// them, of which the conversion carries one. Ids of a conversion's tracks count from 1, as libmpv's do.
  List<AudioTrack> get audioTracks {
    final listed = _convertedAudio;
    if (listed != null) return listed;
    return audioChoices(_tracks);
  }

  // A conversion's tracks as the PC lists them; null for the file itself and from PCs that don't list them.
  List<AudioTrack>? get _convertedAudio {
    final stream = _stream;
    final source = stream?.sourceAudio;
    if (stream == null || !stream.hls || source == null) return null;
    return [for (final a in source) AudioTrack('${a.index + 1}', a.title, a.language, codec: a.codec, channels: a.layout)];
  }

  /// The subtitles to offer: the file's, as the player lists them, or for a conversion, the file's as the PC lists
  /// them, each sent as a file or drawn into the picture. Ids of a conversion's tracks count from 1, as libmpv's do.
  List<SubtitleTrack> get subtitleTracks => _convertedSubtitles ?? subtitleChoices(_tracks);

  // A conversion's subtitles as the PC lists them; null for the file itself and from PCs that don't list them.
  List<SubtitleTrack>? get _convertedSubtitles {
    final stream = _stream;
    final source = stream?.sourceSubtitles;
    if (stream == null || !stream.hls || source == null) return null;
    return [for (final s in source) SubtitleTrack('${s.index + 1}', s.title, s.language, codec: s.codec, image: s.burn && _imageCodecs.contains(s.codec))];
  }

  static const _imageCodecs = {'hdmv_pgs_subtitle', 'dvd_subtitle', 'dvb_subtitle', 'xsub'};

  // A conversion's subtitle tracks sent as files and added to the stream open now: the file's index → libmpv's id for
  // it, once added (null: it couldn't be). Added the first time they are shown.
  final Map<int, Future<String?>> _subtitleFiles = {};
  final Map<int, String> _addedSubtitles = {};
  // Counts subtitle picks: a file that arrives after another pick isn't shown over it.
  int _subtitlePick = 0;

  // The id in [subtitleTracks] of a conversion's subtitles shown now: drawn into the picture, or the file libmpv shows
  // ([sid]).
  String? _shownConvertedSubtitle(StreamInfo stream, String? sid) {
    final burned = stream.burnedSubtitle;
    if (burned != null) return '${burned + 1}';
    if (sid == null) return null;
    final index = _addedSubtitles.entries.where((e) => e.value == sid).firstOrNull?.key;
    return index == null ? null : '${index + 1}';
  }

  /// Reads a conversion's subtitle track from the PC into libmpv, as a file beside the stream. libmpv takes a file's
  /// times as they are, from 0:00 at the start of the video, as the PC writes them (PHONE-REMOTE.md).
  Future<String?> _loadSubtitle(Player player, String resource, SourceSubtitle source) async {
    final custom = _loadSubtitleWith;
    if (custom != null) return custom(player, resource, source);
    final native = player.platform;
    if (native is! NativePlayer) return null;
    final File file;
    try {
      final bytes = await proxy.fetch(resource);
      if (bytes.isEmpty) return null;
      final styled = source.codec == 'ass' || source.codec == 'ssa';
      final folder = await _subtitleFolder();
      file = File('${folder.path}/${DateTime.now().microsecondsSinceEpoch}-${source.index}.${styled ? 'ass' : 'srt'}');
      _writtenSubtitles.add(file);
      await file.writeAsBytes(bytes, flush: true);
    } on MediaReadException {
      return null;
    } on FileSystemException {
      return null;
    }
    // libmpv names the track as told: a name of its own finds it in the list media_kit keeps of libmpv's tracks. (The
    // menus name a conversion's tracks from the PC's list.)
    final name = 'blackpearl-${file.uri.pathSegments.last}';
    String? added(Tracks tracks) => tracks.subtitle.where((t) => t.title == name).firstOrNull?.id;
    final listed = player.stream.tracks.map(added).firstWhere((id) => id != null).timeout(const Duration(seconds: 10), onTimeout: () => null).catchError((Object _) => null);
    await native.command(['sub-add', file.path, 'auto', name, source.language ?? '']);
    return added(player.state.tracks) ?? await listed;
  }

  // Subtitle files written for the streams opened so far: each goes once another stream opens (libmpv drops a stream's
  // files with it, and has read them by then), and when playback ends. Files a run that ended without that left behind
  // go the first time this run writes one.
  final List<File> _writtenSubtitles = [];
  // Named for this app: on Windows the temporary folder is shared with other programs.
  static Future<Directory>? _subtitleFolderReady;
  static Future<Directory> _subtitleFolder() => _subtitleFolderReady ??= () async {
    final folder = Directory('${Directory.systemTemp.path}/blackpearl-subtitles');
    try {
      if (await folder.exists()) await folder.delete(recursive: true);
    } on FileSystemException {
      // Left for the next run.
    }
    return folder.create(recursive: true);
  }();

  void _deleteSubtitleFiles() {
    for (final file in _writtenSubtitles) {
      unawaited(file.delete().then((_) {}, onError: (Object _) {}));
    }
    _writtenSubtitles.clear();
  }

  // Shows a conversion's subtitle track sent as a file, read from the PC the first time; true once shown. [pick]: the
  // pick it answers, which a later one overrides.
  Future<bool> _showSubtitleFile(Player player, StreamInfo stream, SourceSubtitle source, int pick) async {
    final address = _address;
    final adding = _subtitleFiles[source.index] ??= _loadSubtitle(player, stream.subtitleResource(source.index), source).then((id) {
      if (id != null && identical(address, _address)) _addedSubtitles[source.index] = id;
      return id;
    }, onError: (Object _) => null);
    // Read out of the whole video on the PC the first time, which takes a while.
    final slow = Timer(const Duration(milliseconds: 1500), () {
      if (pick == _subtitlePick) _say('Loading the subtitles from the PC…');
    });
    final String? id;
    try {
      id = await adding;
    } finally {
      slow.cancel();
    }
    // Another stream opened meanwhile, which shows its own; or another pick came after this one.
    if (!identical(address, _address) || !identical(player, _player) || pick != _subtitlePick) return false;
    if (id == null) {
      _subtitleFiles.remove(source.index);
      _say("The subtitles couldn't be loaded from the PC.");
      return false;
    }
    await player.setSubtitleTrack(SubtitleTrack(id, source.title, source.language));
    notifyListeners();
    return true;
  }

  String _waitFor(PendingSwitch track) => track.subtitle == 'no' ? 'Wait for the subtitles to turn off' : 'Wait for the switch to ${track.audioName} to finish';

  /// The audio and subtitle tracks playing now, by id; a null subtitle is none. media_kit reports `auto` until a track
  /// is chosen, so libmpv itself is asked, away from the screen's thread: a busy libmpv answers late.
  Future<({String? audio, String? subtitle})> selectedTracks() async {
    final player = _player;
    if (player == null) return (audio: null, subtitle: null);
    const within = Duration(seconds: 1);
    final (aid, sid) = await (
      MpvReads.instance.read(player, 'aid', within: within),
      MpvReads.instance.read(player, 'sid', within: within),
    ).wait;
    final audio = aid ?? player.state.track.audio.id, subtitle = sid ?? player.state.track.subtitle.id;
    String? id(String? value) => value == null || value == 'no' || value == 'auto' || value.isEmpty ? null : value;
    final stream = _stream;
    // A conversion's subtitles: drawn into the picture, or a file libmpv shows.
    final shown = stream != null && _convertedSubtitles != null ? _shownConvertedSubtitle(stream, id(subtitle)) : id(subtitle);
    // A conversion carries one of the file's tracks: the one the PC converted with.
    if (_convertedAudio != null) return (audio: stream!.audioTrack == null ? null : '${stream.audioTrack! + 1}', subtitle: shown);
    return (audio: id(audio), subtitle: shown);
  }

  // Which of the file's audio tracks plays now, counted from 0 as the PC counts them: the one a conversion carries, or
  // the file's track libmpv plays, once picked by hand (otherwise the PC's preferences pick the same one again).
  Future<int?> _playingAudioIndex() async {
    final stream = _stream;
    if (stream == null) return null;
    if (_convertedAudio != null) return stream.audioTrack;
    if (stream.hls || _chosenAudio == null) return null;
    final playing = (await selectedTracks()).audio;
    final at = audioChoices(_tracks).indexWhere((t) => t.id == playing);
    return at < 0 ? null : at;
  }

  /// The user picked an audio track. Subtitles not picked by hand follow the PC's rule for its language, as on the PC.
  /// A conversion carries one track, so the PC converts the video again with the one picked, from where it is.
  Future<void> chooseAudio(AudioTrack track) async {
    final player = _player;
    if (player == null) return;
    final stream = _stream;
    if (pending.value?.episode != null) return;
    // Another quality on its way carries the track playing when it was asked for: a pick now would be lost.
    void waitForQuality(String quality) => _say('Wait for the switch to ${qualityLabel(quality)} to finish, then pick the audio.');
    if (_convertedAudio != null && stream != null) {
      final index = int.tryParse(track.id);
      final pendingAudio = pending.value?.audio;
      if (index == null) return;
      if (pendingAudio == track.id || pendingAudio == null && index - 1 == stream.audioTrack) return;
      if (pending.value?.quality case final quality?) return waitForQuality(quality);
      if (pending.value case final other? when other.subtitle != null) return _say('${_waitFor(other)}, then pick the audio.');
      final labels = audioLabels(audioTracks);
      final at = audioTracks.indexWhere((t) => t.id == track.id);
      _setPending(PendingSwitch.audio(track.id, at < 0 ? 'another audio track' : '${labels[at].name} audio'));
      final position = _stalledAt ?? _positionOf(player);
      if (await watch(stream.id, quality: stream.quality, startAt: position, audio: index - 1)) {
        // Kept for the file itself, should the user switch to it; a refused switch leaves the track playing as it was.
        _chosenAudio = (language: TrackLanguages.languageOf(track.language, track.title), title: track.title, index: index - 1);
      } else if (pending.value?.audio == track.id) {
        _setPending(null);
      }
      return;
    }
    if (pending.value?.quality case final quality?) {
      if (track.id != (await selectedTracks()).audio) waitForQuality(quality);
      return;
    }
    final at = audioChoices(_tracks).indexWhere((t) => t.id == track.id);
    _chosenAudio = (language: TrackLanguages.languageOf(track.language, track.title), title: track.title, index: at < 0 ? null : at);
    await player.setAudioTrack(track);
    if (_chosenSubtitle == null) await _applySubtitlePreference(TrackLanguages.languageOf(track.language, track.title), restoreDefault: true);
    notifyListeners();
  }

  /// The user picked subtitles, or none ([track] null).
  Future<void> chooseSubtitle(SubtitleTrack? track) async {
    final player = _player;
    if (player == null) return;
    final stream = _stream;
    if (stream != null && _convertedSubtitles != null) return _chooseConvertedSubtitle(player, stream, track);
    _subtitlePick++;
    final at = track == null ? -1 : subtitleChoices(_tracks).indexWhere((t) => t.id == track.id);
    _chosenSubtitle = track == null
        ? (off: true, language: null, title: null, index: null)
        : (off: false, language: TrackLanguages.languageOf(track.language, track.title), title: track.title, index: at < 0 ? null : at);
    await player.setSubtitleTrack(track ?? SubtitleTrack.no());
    notifyListeners();
  }

  // A conversion's subtitles: a file is shown at once (read from the PC the first time). Subtitles drawn into the
  // picture, shown now or picked, take another conversion from where the video is, as another audio track does.
  Future<void> _chooseConvertedSubtitle(Player player, StreamInfo stream, SubtitleTrack? track) async {
    if (pending.value?.episode != null) return;
    final index = track == null ? null : int.tryParse(track.id);
    final source = stream.sourceSubtitle(index == null ? null : index - 1);
    if (track != null && source == null) return;
    final id = track?.id ?? 'no';
    final burned = stream.burnedSubtitle;
    final waiting = pending.value;
    if (waiting?.subtitle == id) return;
    if (waiting != null) {
      // Another quality or track on its way is converted with the subtitles shown when it was asked for.
      if (waiting.quality case final quality?) return _say('Wait for the switch to ${qualityLabel(quality)} to finish, then pick the subtitles.');
      return _say('${_waitFor(waiting)}, then pick the subtitles.');
    }
    final chosen = source == null
        ? (off: true, language: null, title: null, index: null)
        : (off: false, language: TrackLanguages.languageOf(source.language, source.title), title: source.title, index: source.index);
    if (source?.burn == true || burned != null) {
      if (source?.index == burned) return;
      _subtitlePick++;
      final labels = subtitleLabels(subtitleTracks);
      final at = subtitleTracks.indexWhere((t) => t.id == id);
      _setPending(PendingSwitch.subtitle(id, at < 0 ? 'other subtitles' : '${labels[at].name} subtitles'));
      final position = _stalledAt ?? _positionOf(player);
      if (await watch(stream.id, quality: stream.quality, startAt: position, subtitle: source?.index ?? -1)) {
        final now = _stream;
        // The PC answers none when it couldn't draw them in (they took it too long to prepare): none is what plays, and
        // what another stream of this video keeps.
        if (source != null && now != null && now.hls && now.subtitleTrack != source.index) {
          _say("The PC couldn't draw those subtitles into the picture, so they are off.");
          _chosenSubtitle = (off: true, language: null, title: null, index: null);
        } else {
          _chosenSubtitle = chosen;
        }
      } else if (pending.value?.subtitle == id) {
        _setPending(null);
      }
      return;
    }
    _subtitlePick++;
    _chosenSubtitle = chosen;
    if (source == null) {
      await player.setSubtitleTrack(SubtitleTrack.no());
      notifyListeners();
      return;
    }
    await _showSubtitleFile(player, stream, source, _subtitlePick);
  }

  // Once a video's tracks are known: the user's choices for it, or else the PC's preferences.
  Future<void> _applyTrackPreferences() async {
    final player = _player;
    final stream = _stream;
    if (player == null || stream == null || _tracksApplied || _switching) return;
    final audio = audioChoices(_tracks);
    if (stream.hls && (_convertedAudio != null || _convertedSubtitles != null)) {
      // A conversion carries the one audio track the PC converted with, and the subtitles to show: the PC drew them
      // into the picture, or the player shows them from a file, once libmpv has the stream open.
      if (audio.isEmpty && _tracks.video.every((t) => t.id == 'auto' || t.id == 'no')) return;
      _tracksApplied = true;
      final shown = stream.sourceSubtitle(stream.subtitleTrack);
      if (shown != null && !shown.burn) await _showSubtitleFile(player, stream, shown, _subtitlePick);
      // Picked for an earlier episode: what the PC converted with is checked against them, once.
      if (_tracksCarried || _subtitlesToFollow) {
        final carriedAudio = _tracksCarried ? _chosenAudio : null;
        _tracksCarried = _subtitlesToFollow = false;
        unawaited(_followCarried(carriedAudio, _chosenSubtitle));
      }
      return;
    }
    if (audio.isEmpty) return;
    _tracksApplied = true;
    _tracksCarried = _subtitlesToFollow = false;
    final selected = await selectedTracks();
    _defaultSubtitle = selected.subtitle;
    String? language(AudioTrack t) => TrackLanguages.languageOf(t.language, t.title);
    AudioTrack? pick;
    final chosen = _chosenAudio;
    if (chosen != null) {
      // A choice belongs to this video, whose file lists its tracks in the same order every time: the place picked is
      // the track, whatever language libmpv gives it (one the PC identified is untagged to libmpv).
      // Carried from an earlier episode, it has no place, and is found by its language and title.
      final place = chosen.index;
      pick = (place != null && place < audio.length ? audio[place] : null) ?? _matchChosen(audio, chosen);
      // None in that language: the PC's preferences pick, as for a video nothing was picked for.
      pick ??= place == null ? TrackLanguages.select(audio, stream.tracks.audio, language, named: (t) => (tag: t.language, title: t.title)) : null;
    } else {
      pick = TrackLanguages.select(audio, stream.tracks.audio, language, named: (t) => (tag: t.language, title: t.title));
    }
    if (pick != null && pick.id != selected.audio) await player.setAudioTrack(pick);
    final playing = pick ?? audio.where((t) => t.id == selected.audio).firstOrNull;
    final subtitle = _chosenSubtitle;
    if (subtitle != null) {
      final tracks = subtitleChoices(_tracks);
      // As for audio, the place picked is the track; the file lists them in the same order every time.
      final place = subtitle.index;
      final match = subtitle.off
          ? SubtitleTrack.no()
          : (place != null && place < tracks.length ? tracks[place] : null) ?? _matchChosenSubtitle(tracks, subtitle);
      if (match != null) {
        await player.setSubtitleTrack(match);
      } else {
        // Picked for an earlier episode, and this one has none in that language: the PC's preferences pick.
        await _applySubtitlePreference(playing == null ? null : language(playing));
      }
    } else {
      await _applySubtitlePreference(playing == null ? null : language(playing));
    }
    notifyListeners();
  }

  // The PC's subtitle priorities for audio in [audioLanguage]; with none that matches, the video's own default when
  // [restoreDefault] (after another audio track was picked), or else what libmpv chose.
  Future<void> _applySubtitlePreference(String? audioLanguage, {bool restoreDefault = false}) async {
    final player = _player;
    final stream = _stream;
    if (player == null || stream == null) return;
    final tracks = subtitleChoices(_tracks);
    final preferences = TrackLanguages.subtitlePreferences(audioLanguage, stream.tracks);
    final off = SubtitleTrack.no();
    final match = TrackLanguages.select<SubtitleTrack>(tracks, preferences, (t) => TrackLanguages.languageOf(t.language, t.title), off: off, named: (t) => (tag: t.language, title: t.title));
    if (match != null) {
      await player.setSubtitleTrack(match);
    } else if (restoreDefault) {
      final fallback = tracks.where((t) => t.id == _defaultSubtitle).firstOrNull;
      await player.setSubtitleTrack(fallback ?? off);
    }
  }

  /// Tells the PC how far the phone got. [final_]: the last report of this viewing.
  Future<void> _report({bool final_ = false}) async {
    final stream = _stream;
    final player = _player;
    if (stream == null || player == null || _stalledAt != null || !_positionKnown) return;
    // While the next episode opens, the last one has had its final report; nothing it does now replaces that.
    if (!final_ && pending.value?.episode != null) return;
    final position = player.state.position.inMilliseconds;
    var duration = player.state.duration.inMilliseconds;
    if (duration <= 0) duration = stream.durationMs;
    if (position <= 0 && !_ended) return;
    if (!final_ && !_ended && (position - _lastReported).abs() < 1000) return;
    _lastReported = position;
    link.tell('progress', {'id': stream.id, 'positionMs': position, 'durationMs': duration, 'ended': _ended, 'final': final_});
  }

  /// Continue on the PC: the phone pauses, and the PC plays the video from the same moment. The caller leaves the
  /// player and then calls [stop], which lets the phone's player go.
  Future<String?> continueOnPc() async {
    final stream = _stream;
    final player = _player;
    if (stream == null || player == null) return null;
    _endUpNext();
    // The PC plays it now: a call that paused it doesn't start it here again when it ends.
    audio?.stayPaused(this);
    await player.pause();
    // While stalled, where the video stopped: a stopped player may have gone back to 0:00.
    final position = _stalledAt ?? _positionOf(player);
    await _report(final_: true);
    try {
      if (!link.status.isConnected) await _whenConnected(const Duration(seconds: 20));
      // Left while it waited.
      if (!identical(_stream, stream)) return null;
      // The PC ends this stream before it answers: the reads that then fail are no stall to recover from (that asked the
      // PC for the video again, and it started converting it for nobody).
      _handedOver = true;
      await link.ask('play', {'id': stream.id, 'positionMs': position}, timeout: const Duration(seconds: 30));
    } on RemoteRequestException catch (e) {
      _handedOver = false;
      return e.message;
    }
    return null;
  }

  // Keep the phone player until the TV confirms its first frame. A failed request leaves it resumable.
  Future<void> continueOnTv() async {
    final item = _stream;
    final current = _player;
    final target = link.tv.target?['session'];
    if (item == null || current == null) throw const RemoteRequestException('loading', 'Wait for the video to start.');
    if (target == null) throw const RemoteRequestException('offline', 'Open BlackPearl on the TV first.');
    _endUpNext();
    audio?.stayPaused(this);
    await current.pause();
    if (_stream != item || link.tv.target?['session'] != target) {
      throw const RemoteRequestException('changed', 'Playback or TV changed. Try again.');
    }
    await link.tv.command('play', {
      'id': item.id,
      'positionMs': _stalledAt ?? _positionOf(current),
      if (_followed case final queue?) 'queue': {'id': queue.id, 'index': queue.index},
    });
    if (_stream == item) _handedOver = true;
  }

  bool _handedOver = false;

  /// Stops playing on the phone, saving where it got to. Call it once the player is off screen: libmpv's picture
  /// must not be in use when it goes. With [viewing], only that viewing stops; a newer one plays on.
  Future<void> stop({int? viewing}) async {
    if (viewing != null && viewing != _viewing) return;
    _resumeOnReturn = false;
    // A stall in progress: the PC keeps the position it last heard, not the stalled player's.
    final stalled = _stalledAt != null;
    _endRecovery();
    _endsAt = null;
    _opening++;
    _cancelOpenTrace();
    _recoveries.clear();
    // The PC plays it now and keeps its own position.
    if (!_handedOver && !stalled) await _report(final_: true);
    _handedOver = false;
    _endUpNext();
    _setPending(null, notify: false);
    _switching = false;
    _chosenQuality = null;
    _autoQuality = null;
    _stalls.clear();
    _chosenAnyway = false;
    _tracksCarried = _subtitlesToFollow = false;
    _chosenAudio = null;
    _chosenSubtitle = null;
    _followed = null;
    _listSteps = null;
    final previous = _detachPlayer();
    if (_stream != null) link.tell('stream-stop', {});
    _stream = null;
    _phase = PhonePlaybackPhase.idle;
    _error = null;
    _subtitleFiles.clear();
    _addedSubtitles.clear();
    _deleteSubtitleFiles();
    notifyListeners();
    if (previous != null) await _release(previous);
    if (_spareWanted) prepare();
  }

  // Whether the video was playing when the app went to the background, to carry on when it comes back.
  bool _resumeOnReturn = false;
  bool _inBackground = false;

  /// The app went to the background (and not to a small picture-in-picture window): the video waits, and the PC
  /// learns where it is.
  Future<void> background() async {
    // Already in the background (a second call, as when the background setting is turned off while the app is away):
    // what was playing then is still what to resume.
    if (_inBackground) return;
    _inBackground = true;
    // A player that waits for a video goes: the app may stay away for long.
    _dropSpare();
    // A video still opening waits, paused, for the app to come back: how long that takes isn't how long opening takes.
    _cancelOpenTrace();
    final player = _player;
    if (player == null) {
      // Still opening: it starts paused, and plays when the app is back.
      _resumeOnReturn = _phase == PhonePlaybackPhase.opening;
      return;
    }
    _resumeOnReturn = player.state.playing || _phase == PhonePlaybackPhase.opening;
    if (player.state.playing) await player.pause();
    // Headset buttons don't start a video no one sees; they go to whichever app plays next.
    _syncAudio();
    await _report(final_: true);
  }

  /// The app is back: a video that was playing carries on.
  Future<void> foreground() async {
    _inBackground = false;
    // A stall that waited in the background starts recovering now.
    if (_stalledAt != null) unawaited(_recover());
    // Once only: a video still opening plays as it opens now, and a later return to the app (the notification shade
    // closing counts) doesn't start a video the user paused since.
    final resume = _resumeOnReturn;
    _resumeOnReturn = false;
    final player = _player;
    _syncAudio();
    if (_spareWanted) prepare();
    if (resume && player != null) await player.play();
  }

  /// The picture-in-picture window is on screen (again, after the screen was off, or its button was used): the app
  /// isn't in the background, and what the user does in the window stands; nothing resumes later on its own.
  void pictureInPictureShown() {
    _inBackground = false;
    // A stall that waited in the background starts recovering now.
    if (_stalledAt != null) unawaited(_recover());
    _resumeOnReturn = false;
    _syncAudio();
  }

  @visibleForTesting
  bool get resumesOnReturn => _resumeOnReturn;

  /// Debug previews and tests only: shows [player], already opening a video of its own (or none), as this viewing's
  /// [stream].
  void debugShow(Player? player, StreamInfo stream) {
    _player = player;
    if (player != null) _listen(player);
    _stream = stream;
    _phase = PhonePlaybackPhase.playing;
    notifyListeners();
  }
  @visibleForTesting
  bool get inBackground => _inBackground;

  /// The small picture-in-picture window was closed: the video stops, and stays stopped when the app opens again.
  Future<void> pictureInPictureClosed() async {
    _resumeOnReturn = false;
    // Nor after a call that paused it: closed, it stays stopped.
    audio?.stayPaused(this);
    // Nor does the next episode start on its own: its countdown ran on while the app was away.
    _endUpNext();
    final player = _player;
    if (player == null) return;
    if (player.state.playing) await player.pause();
    await _report(final_: true);
  }

  void _fail(String message) {
    _awaitingPicture = false;
    _openTrace?.failed();
    _resumeOnReturn = false;
    _switching = false;
    _endUpNext();
    pending.value = null;
    // Whatever was playing stops: the error covers the screen.
    final previous = _detachPlayer();
    if (previous != null) unawaited(Future<void>.delayed(const Duration(milliseconds: 500), () => _release(previous)));
    _phase = PhonePlaybackPhase.failed;
    _error = message;
    notifyListeners();
  }

  /// Takes the player and its address off this object, to release once nothing shows it.
  (Player, Uri?)? _detachPlayer() {
    _dropHeldPicture();
    _progressTimer?.cancel();
    _progressTimer = null;
    // The tracks of a video no longer shown.
    _tracks = const Tracks();
    for (final subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    _subscriptions.clear();
    final player = _player;
    final address = _address;
    _exactTimer?.cancel();
    _exactTimer = null;
    _player = null;
    _address = null;
    return player == null ? null : (player, address);
  }

  Future<void> _release((Player, Uri?) previous) async {
    final (player, address) = previous;
    if (address != null) proxy.close(address);
    try {
      await MpvReads.instance.release(player);
      try {
        await releasePicture?.call(player);
      } finally {
        // An output that failed to initialize still has a player to free.
        await player.dispose();
      }
    } catch (_) {}
  }

  @override
  void dispose() {
    _disposed = true;
    _dropSpare();
    link.removeListener(_networkChanged);
    _stallTimer?.cancel();
    audio?.done(this);
    _endRecovery();
    _opening++;
    _cancelOpenTrace();
    final previous = _detachPlayer();
    if (_stream != null) link.tell('stream-stop', {});
    _stream = null;
    if (previous != null) unawaited(_release(previous));
    unawaited(proxy.dispose());
    _deleteSubtitleFiles();
    _upNextTimer?.cancel();
    notice.dispose();
    convertOffer.dispose();
    heldPicture.dispose();
    pending.dispose();
    upNext.dispose();
    super.dispose();
  }
}
