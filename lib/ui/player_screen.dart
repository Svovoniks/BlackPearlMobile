import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show DisplayFeatureType;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../playback/phone_playback.dart';
import '../playback/picture_in_picture.dart';
import '../playback/track_languages.dart';
import '../playback/video_shape.dart';
import '../protocol/library.dart' show qualityLabel;
import '../storage/app_settings.dart';
import 'app_prompts.dart' show confirmConvertAnyway;
import 'pebbles.dart';
import 'player_dock.dart';
import 'player_host.dart' show PlayerExit, videoControllerFor;
import 'player_options.dart';
import 'theme.dart';

/// The phone's own player, full screen, or upright with the video at the top and its controls and what plays next
/// under it (a wide video while the player turns with the phone). Swiped down, or left with Back, it shrinks into the
/// small window ([PlayerHost]), which plays on; it pops with [PlayerExit.close] when the video should stop.
class PlayerScreen extends StatefulWidget {
  const PlayerScreen({super.key, required this.playback, required this.pcName, this.settings, this.onHandedToPc, this.from, this.miniRect});
  final PhonePlayback playback;
  final String pcName;

  /// Where the player grows from: the small window it was opened from. Null slides it up from the bottom.
  final Rect? from;

  /// Where the small window will be on a screen of a size, for a video of a shape (width / height). Null where there is
  /// none (the debug preview): swiping down then closes the player.
  final Rect Function(Size screen, double aspect)? miniRect;

  /// Where Loop is kept between videos.
  final AppSettings? settings;

  /// The PC took the video over; the app shows the Remote.
  final VoidCallback? onHandedToPc;

  @override
  State<PlayerScreen> createState() => _PlayerScreenState();
}

class _PlayerScreenState extends State<PlayerScreen> with WidgetsBindingObserver, TickerProviderStateMixin {
  static const MethodChannel _display = MethodChannel('blackpearl/display');

  // The camera cutout's safe insets from Android, in logical pixels.
  EdgeInsets _cutout = EdgeInsets.zero;

  Future<void> _readCutout() async {
    try {
      final values = await _display.invokeMapMethod<String, int>('cutout');
      if (values == null || !mounted) return;
      final ratio = MediaQuery.devicePixelRatioOf(context);
      double at(String side) => (values[side] ?? 0) / ratio;
      final cutout = EdgeInsets.fromLTRB(at('left'), at('top'), at('right'), at('bottom'));
      if (cutout != _cutout) setState(() => _cutout = cutout);
    } on PlatformException {
      // No window to ask.
    } on MissingPluginException {
      // Not on Android.
    }
  }

  // Turning the phone moves the cutout to another edge.
  @override
  void didChangeMetrics() => WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_readCutout()));

  VideoController? _controller;
  Player? _player;
  // While the picture held over another stream that opens is new, the spinner stays away: the new stream usually shows
  // its own picture before it would mean anything.
  bool _heldQuietly = false;
  Timer? _heldTimer;

  void _heldChanged() {
    _heldTimer?.cancel();
    _heldQuietly = playback.heldPicture.value != null;
    if (_heldQuietly) {
      _heldTimer = Timer(const Duration(milliseconds: 1500), () {
        if (!mounted) return;
        setState(() => _heldQuietly = false);
      });
    }
    if (mounted) setState(() {});
  }
  String? _noteShown;
  bool _handing = false;
  final List<StreamSubscription<Object?>> _playerSubscriptions = [];

  PhonePlayback get playback => widget.playback;
  PictureInPicture get pip => PictureInPicture.instance;

  @override
  void initState() {
    super.initState();
    playback.loopMode = widget.settings?.loopMode ?? playback.loopMode;
    playback.shuffle = widget.settings?.shuffle ?? playback.shuffle;
    playback.addListener(_changed);
    playback.notice.addListener(_notice);
    playback.convertOffer.addListener(_convertOffered);
    playback.pending.addListener(_rebuild);
    playback.heldPicture.addListener(_heldChanged);
    playback.upNext.addListener(_upNextChanged);
    widget.settings?.addListener(_syncShape);
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_readCutout()));
    pip.active.addListener(_pipChanged);
    pip.onToggle = _toggle;
    pip.onDismissed = _pipDismissed;
    pip.onShown = playback.pictureInPictureShown;
    pip.onReady = _activityAttached;
    // The app may have started without a window to ask whether picture in picture is there.
    unawaited(
      pip.refresh().then((_) {
        if (mounted) {
          _syncPip();
          setState(() {});
        }
      }),
    );
    unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky));
    _changed();
    // In from the small window it was opened from, or up from the bottom.
    _towardMini = widget.from != null;
    _away.addListener(_rebuild);
    _away.addListener(_syncOpaque);
    _morph.addListener(_rebuild);
    _listTimer = Timer.periodic(const Duration(seconds: 1), (_) => _checkListReady());
    unawaited(_away.animateTo(0, duration: const Duration(milliseconds: 280), curve: Curves.easeOutCubic).whenComplete(() => _growFrom = null));
  }

  @override
  void dispose() {
    for (final subscription in _playerSubscriptions) {
      unawaited(subscription.cancel());
    }
    WidgetsBinding.instance.removeObserver(this);
    pip.active.removeListener(_pipChanged);
    if (pip.onToggle == _toggle) pip.onToggle = null;
    if (pip.onDismissed == _pipDismissed) pip.onDismissed = null;
    if (pip.onShown == playback.pictureInPictureShown) pip.onShown = null;
    if (pip.onReady == _activityAttached) pip.onReady = null;
    // Leaving the player: leaving the app no longer moves anything to a small window, unless the video went to the app's
    // own small window, which says what it wants itself.
    if (!_minimizing) unawaited(pip.update(wanted: false));
    unawaited(pip.release());
    if (_fast) unawaited(_player?.setRate(1));
    _away.dispose();
    _morph.dispose();
    _morphTimer?.cancel();
    _flashTimer?.cancel();
    _listTimer?.cancel();
    playback.removeListener(_changed);
    playback.notice.removeListener(_notice);
    playback.convertOffer.removeListener(_convertOffered);
    playback.pending.removeListener(_rebuild);
    playback.heldPicture.removeListener(_heldChanged);
    _heldTimer?.cancel();
    playback.upNext.removeListener(_upNextChanged);
    widget.settings?.removeListener(_syncShape);
    unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
    unawaited(_applyOrientations(const []));
    _hideTimer?.cancel();
    _rippleTimer?.cancel();
    _tapWindow?.cancel();
    _showSoon?.cancel();
    super.dispose();
  }

  void _rebuild() {
    if (mounted) setState(() {});
  }

  // The up-next card takes the dock's place, chips and all: a menu open over the dock closes with it.
  void _upNextChanged() {
    if (playback.upNext.value != null) _menu = null;
    _rebuild();
  }

  void _changed() {
    final player = playback.player;
    if (!identical(player, _player)) {
      _player = player;
      _controller = player == null ? null : videoControllerFor(player);
      _fast = false;
      // A new player gets a new picture, whose subtitles start where they rest.
      _videoKey = GlobalKey<VideoState>();
      _subtitleLift = -1;
      for (final subscription in _playerSubscriptions) {
        unawaited(subscription.cancel());
      }
      _playerSubscriptions.clear();
      if (player != null) {
        void sync(Object? _) => _syncPip();
        void sized(Object? _) {
          _syncPip();
          _syncShape();
          _rebuild();
        }

        void tracks(Object? _) {
          unawaited(_readTracks());
          _syncShape();
          _rebuild();
        }

        _playerSubscriptions
          ..add(player.stream.playing.listen(sync))
          ..add(player.stream.playing.listen((_) => _playingChanged()))
          ..add(player.stream.width.listen(sized))
          ..add(player.stream.height.listen(sized))
          ..add(player.stream.tracks.listen(tracks))
          ..add(player.stream.track.listen(tracks));
        unawaited(_readTracks());
      }
      _syncPip();
      _syncShape();
    } else {
      // Another conversion of the same video, as after another audio track was picked, plays on the same player.
      unawaited(_readTracks());
    }
    final note = playback.stream?.note;
    if (note != null && note != _noteShown) {
      _noteShown = note;
      // A conversion declined for a quality picked here asks instead (_convertOffered), saying the same.
      if (playback.convertOffer.value == null) WidgetsBinding.instance.addPostFrameCallback((_) => _say(note));
    }
    if (mounted) setState(() {});
  }

  void _pipChanged() {
    // Back from the small window the picture is new, with its subtitles where they rest: place them again.
    _subtitleLift = -1;
    if (mounted) setState(() {});
  }

  // The window's button: the user is watching the window, so nothing waits to resume.
  void _toggle() {
    if (_switchingEpisode) return;
    playback.pictureInPictureShown();
    unawaited(_player?.playOrPause());
  }

  // Closing the small window stops the video; it doesn't start again by itself when the app is next opened.
  void _pipDismissed() => unawaited(playback.pictureInPictureClosed());

  // While a video plays, leaving the app moves it to a small window, shaped like the video.
  void _syncPip() {
    final player = _player;
    final state = player?.state;
    unawaited(
      pip.update(
        wanted: state?.playing ?? false,
        width: (state?.width ?? 0) > 0 ? state!.width! : 16,
        height: (state?.height ?? 0) > 0 ? state!.height! : 9,
        playing: state?.playing ?? false,
      ),
    );
  }

  // The ways up the player allows now; none means it turns with the phone, as everywhere else in the app.
  List<DeviceOrientation> _orientations = const [];

  // Each video opens in its own shape, sideways for a wide one and upright for a tall one, and keeps it however the
  // phone turns (either way up, as the phone allows). With Turn with the phone (Settings) on, it follows the
  // phone instead. Until a video's size is known, and for a square one, the player keeps the shape it has.
  void _syncShape() {
    final state = _player?.state;
    final size = state == null ? (0.0, 0.0) : shownSize(state.tracks.video, state.track.video.id, state.width, state.height);
    final wanted = playerOrientations(size, follows: widget.settings?.followPhoneRotation ?? false);
    if (wanted == null || listEquals(wanted, _orientations)) return;
    _orientations = wanted;
    // A shape held since the small window (the player had none of its own then) ends here, so letting go of it later
    // can't undo this one.
    if (wanted.isNotEmpty) unawaited(pip.release());
    unawaited(_applyOrientations(wanted));
  }

  // A wide video turns over when the phone is turned over, even with auto-rotate off: the app follows the phone's tilt
  // itself (LandscapeEitherWay.kt), where Flutter's landscape keeps to one side while the rotation is locked. Elsewhere,
  // as Flutter asks it. An activity that can't be asked now asks nothing of Flutter either; the next one asks again
  // (_activityAttached).
  Future<void> _applyOrientations(List<DeviceOrientation> wanted) async {
    if (listEquals(wanted, landscapeOrientations)) {
      try {
        await _display.invokeMethod<void>('landscapeEitherWay');
        return;
      } on PlatformException {
        // No window to ask.
        return;
      } on MissingPluginException {
        // Not on Android.
      }
    } else {
      // Following the phone's tilt ends now, not at its next reading, which a phone lying flat may never give. Not
      // awaited, so Flutter's shape is sent at once, before anything a player opened next asks.
      unawaited(_endLandscape());
    }
    await SystemChrome.setPreferredOrientations(wanted);
  }

  Future<void> _endLandscape() async {
    try {
      await _display.invokeMethod<void>('landscapeEnd');
    } on PlatformException {
      // No window to ask.
    } on MissingPluginException {
      // Not on Android.
    }
  }

  // A new activity (after the old one went away while the player stayed open, as when the small window is closed)
  // knows nothing of what the player asked of the last one: the player asks again.
  void _activityAttached() {
    _syncPip();
    _applySystemUi();
    if (_orientations.isNotEmpty) unawaited(_applyOrientations(_orientations));
  }

  bool _askingConvert = false;

  // The PC played the file for the quality picked, as it is already as small: ask whether to convert it anyway.
  void _convertOffered() {
    final offer = playback.convertOffer.value;
    if (offer == null || _askingConvert || !mounted) return;
    _askingConvert = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      final convert = mounted && await confirmConvertAnyway(context, qualityLabel(offer.quality), offer: playback.convertOffer);
      _askingConvert = false;
      // Another stream opened meanwhile, which ended the offer.
      if (!mounted || !identical(playback.convertOffer.value, offer)) return;
      if (convert) {
        unawaited(playback.convertAnyway(offer.quality));
      } else {
        playback.convertOffer.value = null;
      }
    });
  }

  void _notice() {
    final text = playback.notice.value;
    if (text != null) _say(text);
  }

  void _say(String text, {Duration duration = const Duration(seconds: 6)}) {
    if (!mounted) return;
    // Above the dock, so a message never covers its buttons.
    final stack = _stackKey.currentContext?.findRenderObject() as RenderBox?;
    final dock = _dockKey.currentContext?.findRenderObject() as RenderBox?;
    double? above;
    // Upright, the dock is under the video, and the message has the bottom of the screen.
    if (stack != null && dock != null && stack.hasSize && dock.hasSize && _uprightShown != true) {
      above = stack.size.height - dock.localToGlobal(Offset.zero, ancestor: stack).dy + 8;
    }
    final side = MediaQuery.sizeOf(context).width > 640 ? (MediaQuery.sizeOf(context).width - 560) / 2 : 16.0;
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(text),
          duration: duration,
          margin: above == null ? null : EdgeInsets.fromLTRB(side, 0, side, above),
        ),
      );
  }

  // ---- Leaving: to the small window, which plays on, or closed ----

  // 0 with the player on screen; 1 shrunk into the small window ([_towardMini]) or slid off the bottom of the screen, as
  // it opens and closes.
  late final AnimationController _away = AnimationController(vsync: this, value: 1);
  bool _towardMini = false;
  bool _leaving = false;
  // Left for the small window, which takes picture in picture over.
  bool _minimizing = false;

  // At rest, the player covers the pages under it, which then aren't drawn with every frame of the video; while it moves
  // (opening, closing, shrinking into the small window) they show around it.
  ModalRoute<Object?>? _route;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _route = ModalRoute.of(context);
  }

  void _syncOpaque() {
    final entry = _route?.overlayEntries.lastOrNull;
    final opaque = _away.value == 0;
    if (entry != null && entry.opaque != opaque) entry.opaque = opaque;
  }

  // The stream the upright layout's Up next list is for. Its requests hold back the video's reads while the PC answers
  // them, so it loads once the video is well under way: buffered 10 seconds ahead, or 15 seconds in.
  String? _listFor;
  Timer? _listTimer;

  void _checkListReady() {
    final id = playback.stream?.id;
    final player = _player;
    if (!mounted || id == null || id == _listFor || player == null || playback.pending.value != null) return;
    final state = player.state;
    if (state.buffer - state.position >= const Duration(seconds: 10) || state.position >= const Duration(seconds: 15)) {
      setState(() => _listFor = id);
    }
  }

  // Where the player grows from as it opens, out of the small window; then where the small window is now, which it shrinks
  // into (in the phone's shape now, which may have turned since).
  late Rect? _growFrom = widget.from;
  Rect _awayRect(Size size) => _growFrom ?? widget.miniRect?.call(size, _aspect) ?? (Offset(0, size.height) & size);

  /// Down into the small window, which plays on. Without one, the player closes.
  Future<void> _minimize() async {
    if (_leaving) return;
    if (widget.miniRect == null) return _close();
    _leaving = _minimizing = true;
    _growFrom = null;
    _hideTimer?.cancel();
    _holdEnded();
    setState(() {
      _menu = null;
      _towardMini = true;
    });
    if (_controller != null) {
      await _away.animateTo(1, duration: Duration(milliseconds: 60 + (200 * (1 - _away.value)).round()), curve: Curves.easeOutCubic);
    }
    if (mounted) Navigator.of(context).pop(PlayerExit.minimize);
  }

  /// Off the bottom of the screen; the video stops once it is gone.
  Future<void> _close() async {
    if (_leaving) return;
    _leaving = true;
    _holdEnded();
    // The video waits while the screen slides away.
    unawaited(_player?.pause());
    setState(() => _towardMini = false);
    await _away.animateTo(1, duration: const Duration(milliseconds: 240), curve: Curves.easeInCubic);
    if (mounted) Navigator.of(context).pop(PlayerExit.close);
  }

  // Back from the player: to the small window, as YouTube's does; a video that failed has nothing to keep.
  // In portrait full screen, Back first takes the video back to the top, as YouTube's does.
  void _back() {
    if (playback.phase == PhonePlaybackPhase.failed) return unawaited(_close());
    if (_centered && _morphing == null) {
      setState(() => _centered = false);
      _scheduleHide();
      return;
    }
    unawaited(_minimize());
  }

  Future<void> _continueOnPc() async {
    if (_handing) return;
    setState(() => _handing = true);
    final error = await playback.continueOnPc();
    if (!mounted) return;
    setState(() => _handing = false);
    if (error != null) {
      _say(error);
      return;
    }
    widget.onHandedToPc?.call();
    _leaving = true;
    Navigator.of(context).pop(PlayerExit.close);
  }

  void _options([PlayerOptionsTab tab = PlayerOptionsTab.audio]) {
    if (playback.player == null || playback.stream == null) return;
    unawaited(showPlayerOptions(context, playback, tab: tab, insets: controlInsets(MediaQuery.of(context), cutout: _cutout)));
  }

  // Loop cycles as on the PC: off, all, one.
  void _cycleLoop() {
    final next = switch (playback.loopMode) {
      'off' => 'all',
      'all' => 'one',
      _ => 'off',
    };
    playback.loopMode = next;
    setState(() {});
    unawaited(widget.settings?.setLoopMode(next));
    _say(switch (next) {
      'all' =>
        playback.shuffle && playback.inList
            ? 'Loop all: Shuffle starts a new round once every episode has played.'
            : playback.stream?.next != null || playback.stream?.first != null
            ? 'Loop all: the show starts again after its last episode.'
            : 'Loop all: the video plays again when it ends.',
      'one' => 'Loop one: this video plays again when it ends.',
      _ => 'Loop off.',
    }, duration: const Duration(seconds: 2));
  }

  // While the next episode opens, the last one's picture stays, but it doesn't play or seek any more: its final report is
  // made, and the PC would otherwise hear it again.
  bool get _switchingEpisode => playback.pending.value?.episode != null;

  void _seekBy(int seconds) {
    if (_switchingEpisode) return;
    final player = _player;
    if (player == null) return;
    final duration = player.state.duration;
    var target = player.state.position + Duration(seconds: seconds);
    if (target < Duration.zero) target = Duration.zero;
    if (duration > Duration.zero && target > duration) target = duration;
    unawaited(player.seek(target));
  }

  // ---- The controls: shown on a tap, hidden again 3 seconds after the last touch while the video plays ----

  bool _controlsShown = true;
  Timer? _hideTimer;
  DockMenu? _menu;
  bool _dragging = false;
  final Map<DockMenu, GlobalKey> _chipKeys = {for (final menu in DockMenu.values) menu: GlobalKey()};
  final GlobalKey _dockKey = GlobalKey();
  final GlobalKey _stackKey = GlobalKey();
  GlobalKey<VideoState> _videoKey = GlobalKey<VideoState>();

  // The tracks playing now, by id, read from libmpv when they change.
  String? _audioId, _subtitleId;

  Future<void> _readTracks() async {
    final selected = await playback.selectedTracks();
    if (!mounted) return;
    if (selected.audio != _audioId || selected.subtitle != _subtitleId) {
      setState(() {
        _audioId = selected.audio;
        _subtitleId = selected.subtitle;
      });
    }
  }

  bool get _playing => _player?.state.playing ?? false;

  void _showControls() {
    if (!_controlsShown) setState(() => _controlsShown = true);
    _scheduleHide();
  }

  void _scheduleHide() {
    _hideTimer?.cancel();
    // In portrait full screen, the controls stay on screen.
    if (!_playing || _menu != null || _dragging || _centered) return;
    _hideTimer = Timer(const Duration(seconds: 3), () {
      if (!mounted || !_playing || _menu != null || _dragging || _centered || playback.upNext.value != null) return;
      setState(() => _controlsShown = false);
    });
  }

  void _playingChanged() {
    if (!mounted) return;
    // Paused, the controls stay; playing again, they hide after a while.
    if (_playing) {
      _scheduleHide();
    } else {
      _hideTimer?.cancel();
      if (!_controlsShown) setState(() => _controlsShown = true);
    }
    _rebuild();
  }

  void _tapped() {
    if (_menu != null) {
      _closeMenu();
      return;
    }
    if (_controlsShown) {
      _hideTimer?.cancel();
      setState(() => _controlsShown = false);
    } else {
      _showControls();
    }
  }

  // A tap hides the controls at once. Showing them waits for the double tap window, so a double tap on the bare picture
  // never brings the dock up; waiting on every tap, as a detector listening for both does, made hiding late as well. A
  // second tap soon after on the same side is the double tap: it seeks, and puts the controls back as the first tap
  // found them. While the seek counter shows, each further tap seeks again, on either side, as in YouTube's player.
  static const _doubleTapWindow = Duration(milliseconds: 300);
  Timer? _tapWindow;
  bool _tapForward = false;
  // The controls about to show, unless the tap turns out to be a double tap's first.
  Timer? _showSoon;

  // Whether the controls showed before the tap that may be a double tap's first; null when there is nothing to put back.
  bool? _shownBeforeTap;

  void _tapUp(TapUpDetails details) {
    final forward = details.localPosition.dx > MediaQuery.sizeOf(context).width / 2;
    final second = (_tapWindow?.isActive ?? false) && forward == _tapForward;
    final seeking = _rippleSeconds != 0;
    _tapWindow?.cancel();
    _tapWindow = Timer(_doubleTapWindow, () {});
    _tapForward = forward;
    _showSoon?.cancel();
    _showSoon = null;
    if (!second && !seeking) {
      _shownBeforeTap = _menu == null ? _controlsShown : null;
      if (_menu == null && !_controlsShown) {
        _showSoon = Timer(_doubleTapWindow, () {
          _showSoon = null;
          if (mounted) _showControls();
        });
      } else {
        _tapped();
      }
      return;
    }
    final before = _shownBeforeTap;
    _shownBeforeTap = null;
    if (before == true) {
      _showControls();
    } else if (before == false && _controlsShown) {
      _hideTimer?.cancel();
      setState(() => _controlsShown = false);
    }
    _doubleTapped(forward);
  }

  // Double-tapping a side seeks 10 seconds that way; taps in a row add up.
  int _rippleSeconds = 0;
  Timer? _rippleTimer;

  void _doubleTapped(bool forward) {
    final seconds = forward ? 10 : -10;
    _seekBy(seconds);
    setState(() => _rippleSeconds = _rippleSeconds != 0 && (_rippleSeconds > 0) == forward ? _rippleSeconds + seconds : seconds);
    _rippleTimer?.cancel();
    _rippleTimer = Timer(const Duration(milliseconds: 800), () {
      if (mounted) setState(() => _rippleSeconds = 0);
    });
  }

  // ---- Swipes, pinches and holds on the picture, as in YouTube's player ----

  // How the picture fills the screen: whole (contain), or zoomed to fill it (cover), by a pinch.
  BoxFit _fit = BoxFit.contain;
  // Held down: the video plays at twice the speed until the finger lifts.
  bool _fast = false;
  // A word over the picture for a moment, such as "Zoomed to fill".
  String? _flashText;
  Timer? _flashTimer;

  double _dragDy = 0;
  bool _pinching = false;
  double _pinch = 1;
  // This drag shrinks the player toward the small window as it goes.
  bool _dragsAway = false;

  // The video's size as last known: while the next episode or another stream opens, the one before's, so the layout
  // doesn't jump between upright and full screen meanwhile.
  (double, double) _knownSize = (0.0, 0.0);
  (double, double) get _shownSize {
    final state = _player?.state;
    final size = state == null ? (0.0, 0.0) : shownSize(state.tracks.video, state.track.video.id, state.width, state.height);
    if (size.$1 > 0 && size.$2 > 0) _knownSize = size;
    return _knownSize;
  }

  bool get _wide {
    final (width, height) = _shownSize;
    return width > 0 && height > 0 && width > height;
  }

  double get _aspect {
    final (width, height) = _shownSize;
    return width > 0 && height > 0 ? width / height : 16 / 9;
  }

  bool get _follows => widget.settings?.followPhoneRotation ?? false;

  bool get _portrait {
    final size = MediaQuery.sizeOf(context);
    return size.height > size.width;
  }

  // Swiped down below the picture, upright: portrait full screen, the picture in the middle of a black screen with the
  // full-screen controls kept on it.
  bool _centered = false;

  /// How the player lays the video out now.
  PlayerLayout _layoutOf({required bool portrait}) {
    if (!_follows || !_wide) return PlayerLayout.fullScreen;
    if (!portrait) return PlayerLayout.fullScreenOfUpright;
    return _centered ? PlayerLayout.centered : PlayerLayout.upright;
  }

  PlayerLayout get _layout => _layoutOf(portrait: _portrait);

  void _flash(String text) {
    _flashTimer?.cancel();
    setState(() => _flashText = text);
    _flashTimer = Timer(const Duration(milliseconds: 1200), () {
      if (mounted) setState(() => _flashText = null);
    });
  }

  // What this drag does, set by which way it first moves.
  PlayerDrag? _dragAction;

  // A drag that moves the picture between layouts as the finger goes (see PlayerDrag), from 0 where it was to 1 where it
  // goes; null while none does. Once another layout shows (the phone turned), the move is over.
  PlayerDrag? _morphing;
  PlayerLayout? _morphFrom;
  late final AnimationController _morph = AnimationController(vsync: this);
  Timer? _morphTimer;
  // How far the picture at the top goes down to be in the middle of the screen (see PlayerDrag.pull), as last laid out.
  double _pullDistance = 1;
  // How far up the picture at the top is swiped to grow all the way (see PlayerDrag.grow): with room for the finger above it.
  double _growDistance = 1;

  void _scaleStart(ScaleStartDetails details) {
    _pinch = 1;
    _pinching = details.pointerCount > 1;
    _dragStarted();
  }

  void _dragStarted() {
    _showSoon?.cancel();
    _showSoon = null;
    _dragDy = 0;
    _dragsAway = false;
    _dragAction = null;
  }

  void _scaleUpdate(ScaleUpdateDetails details) {
    if (_leaving || _morphTimer != null) return;
    if (details.pointerCount > 1) {
      if (!_pinching) {
        _pinching = true;
        if (_dragsAway) _settleBack();
        if (_morphing != null) _settleMorph();
      }
      _pinch = details.scale;
      return;
    }
    if (_pinching) return;
    _dragBy(details.focalPointDelta.dy, onPicture: true);
  }

  // A finger dragged [dy] further, on the picture or below it (upright, on the title and the dock).
  void _dragBy(double dy, {required bool onPicture}) {
    if (_leaving || _morphTimer != null || _controller == null) return;
    _dragDy += dy;
    // Which way it goes is chosen once it has gone a little way, so a start the other way doesn't decide it.
    if (_dragAction == null && _dragDy.abs() < 8) return;
    final action = _dragAction ??= playerDrag(_layout, down: _dragDy > 0, onPicture: onPicture);
    final height = MediaQuery.sizeOf(context).height;
    switch (action) {
      // Down the player goes toward the small window, which it follows; let go, it goes there or comes back.
      case PlayerDrag.minimize:
        if (widget.miniRect == null) return;
        if (!_dragsAway && _dragDy > 0) {
          _dragsAway = true;
          _growFrom = null;
          _hideTimer?.cancel();
          setState(() {
            _towardMini = true;
            _menu = null;
          });
        }
        if (_dragsAway) _away.value = (_dragDy / (height * 0.55)).clamp(0.0, 1.0);
      // The picture goes down to the middle or back up, or grows toward full screen or shrinks back from it, with the
      // finger.
      case PlayerDrag.pull || PlayerDrag.center || PlayerDrag.uncenter || PlayerDrag.grow || PlayerDrag.shrink:
        // A move still springing back or finishing when this drag starts ends where it is: the drag starts its own.
        if (_morphing != null && (_morphing != action || _morph.isAnimating)) {
          _morph.stop();
          setState(_endMorph);
        }
        if (_morphing == null) {
          _hideTimer?.cancel();
          setState(() {
            _morphing = action;
            _morphFrom = _layout;
            _menu = null;
          });
        }
        // Pulled down, the picture stays under the finger until it is in the middle, and waits there.
        _morph.value = switch (action) {
          PlayerDrag.pull || PlayerDrag.center => _dragDy / _pullDistance,
          PlayerDrag.uncenter => -_dragDy / _pullDistance,
          PlayerDrag.grow => -_dragDy / _growDistance,
          _ => _dragDy / (height * 0.35),
        }.clamp(0.0, 1.0);
      case PlayerDrag.upNext:
        break;
    }
  }

  void _scaleEnd(ScaleEndDetails details) {
    if (_leaving) return;
    if (_pinching) {
      _pinching = false;
      // Upright, the picture already fills its strip; in portrait full screen, filling the tall screen would crop most of it.
      if (_pinch > 1.08 && _fit != BoxFit.cover && _uprightShown != true && !_centered) {
        setState(() => _fit = BoxFit.cover);
        _flash('Zoomed to fill');
      } else if (_pinch < 0.93 && _fit != BoxFit.contain) {
        setState(() => _fit = BoxFit.contain);
        _flash('Original size');
      }
      return;
    }
    _dragEnded(details.velocity.pixelsPerSecond.dy);
  }

  void _dragEnded(double velocity) {
    if (_leaving) return;
    final action = _dragAction;
    _dragAction = null;
    if (_dragsAway) {
      _dragsAway = false;
      if (_away.value > 0.2 || velocity > 700) {
        unawaited(_minimize());
      } else {
        _settleBack();
      }
      return;
    }
    if (_morphing case final morphing? when morphing == action) {
      if (_morphTimer != null) return;
      final along = morphing == PlayerDrag.uncenter || morphing == PlayerDrag.grow ? -velocity : velocity;
      // Far enough or thrown that way, it goes; thrown back, or let go early, it comes back.
      final goes = (_morph.value > (morphing == PlayerDrag.pull ? 0.25 : 0.35) || along > 700) && along > -300;
      if (!goes) {
        _settleMorph();
      } else if (morphing == PlayerDrag.pull) {
        // Pulled down, the player goes on from where the picture is into the small window, as in YouTube's.
        widget.miniRect == null ? _settleMorph() : unawaited(_minimize());
      } else {
        unawaited(_completeMorph(morphing));
      }
      return;
    }
    final swipe = swipeOf(_dragDy, velocity);
    if (action == PlayerDrag.upNext && swipe == Swipe.up && playback.link.features.contains('queues')) {
      _options(PlayerOptionsTab.upNext);
    }
  }

  void _settleBack() {
    _dragsAway = false;
    unawaited(_away.animateTo(0, duration: const Duration(milliseconds: 200), curve: Curves.easeOutCubic));
  }

  void _settleMorph() {
    final morphing = _morphing;
    unawaited(
      _morph.animateTo(0, duration: const Duration(milliseconds: 200), curve: Curves.easeOutCubic).orCancel.then(
        (_) {
          if (!mounted || !identical(_morphing, morphing)) return;
          setState(_endMorph);
          // Back where it was, the controls hide again after a while.
          _scheduleHide();
        },
        // Stopped by another drag, which took the move over.
        onError: (Object _) {},
      ),
    );
  }

  void _endMorph() {
    _morphTimer?.cancel();
    _morphTimer = null;
    _morphing = null;
    _morphFrom = null;
    _morph.value = 0;
  }

  Future<void> _completeMorph(PlayerDrag morphing) async {
    try {
      await _morph.animateTo(1, duration: Duration(milliseconds: 60 + (180 * (1 - _morph.value)).round()), curve: Curves.easeOutCubic).orCancel;
    } on TickerCanceled {
      // Another drag took the move over.
      return;
    }
    if (!mounted || _morphing != morphing) return;
    switch (morphing) {
      case PlayerDrag.center:
        setState(() {
          _centered = true;
          _endMorph();
        });
        // The controls stay on screen with the picture in the middle.
        _hideTimer?.cancel();
        if (!_controlsShown) setState(() => _controlsShown = true);
      case PlayerDrag.uncenter:
        setState(() {
          _centered = false;
          _endMorph();
        });
        // Back at the top, the controls hide again after a while.
        _scheduleHide();
      case PlayerDrag.grow || PlayerDrag.shrink:
        // The phone turns sideways, or back upright; the picture stays where the drag left it until it has. Should it not
        // turn (a phone that won't), the picture goes back.
        _fullScreen(morphing == PlayerDrag.grow);
        _morphTimer = Timer(const Duration(milliseconds: 1500), () {
          _morphTimer = null;
          if (mounted && _morphing == morphing) _settleMorph();
        });
      case PlayerDrag.minimize || PlayerDrag.pull || PlayerDrag.upNext:
        break;
    }
  }

  // Full screen, or back upright, for a player that turns with the phone: it keeps that shape until the phone is turned to
  // match, then turns with it again. Full screen turns over with the phone even while auto-rotate is off
  // (PictureInPicture.kt). Back upright, the video is at the top again.
  void _fullScreen(bool on) {
    if (!on) _centered = false;
    unawaited(pip.hold(landscape: on));
    _hideTimer?.cancel();
    if (_controlsShown) setState(() => _controlsShown = false);
  }

  void _holdStarted(LongPressStartDetails _) {
    final player = _player;
    if (player == null || _switchingEpisode || !_playing || _leaving) return;
    _showSoon?.cancel();
    _showSoon = null;
    unawaited(HapticFeedback.selectionClick());
    setState(() => _fast = true);
    unawaited(player.setRate(2));
  }

  void _holdEnded() {
    if (!_fast) return;
    _fast = false;
    unawaited(_player?.setRate(1));
    if (mounted) setState(() {});
  }

  // Upright with the status bar, full screen without the bars.
  bool? _uprightShown;

  void _noteLayout(bool upright) {
    if (_uprightShown == upright) return;
    final first = _uprightShown == null;
    _uprightShown = upright;
    // Another layout: subtitles rest elsewhere, and a zoom is for full screen only.
    _subtitleLift = -1;
    if (upright) _fit = BoxFit.contain;
    if (!first || upright) WidgetsBinding.instance.addPostFrameCallback((_) => _applySystemUi());
  }

  void _applySystemUi() {
    if (!mounted) return;
    unawaited(SystemChrome.setEnabledSystemUIMode(_uprightShown == true ? SystemUiMode.edgeToEdge : SystemUiMode.immersiveSticky));
  }

  void _openMenu(DockMenu menu) {
    _hideTimer?.cancel();
    setState(() {
      _menu = _menu == menu ? null : menu;
      _controlsShown = true;
    });
    if (_menu == null) _scheduleHide();
  }

  void _closeMenu() {
    if (_menu == null) return;
    setState(() => _menu = null);
    _scheduleHide();
  }

  void _toggleShuffle() {
    final on = !playback.shuffle;
    playback.shuffle = on;
    unawaited(widget.settings?.setShuffle(on));
    _say(on ? 'Shuffle on: every episode plays once, in a random order.' : 'Shuffle off: episodes play in order.', duration: const Duration(seconds: 2));
    _showControls();
  }

  // ---- What the chips show and their menus offer ----

  ({List<AudioTrack> tracks, List<TrackLabel> labels}) get _audio {
    final tracks = playback.audioTracks;
    return (tracks: tracks, labels: audioLabels(tracks));
  }

  // The audio track to tick: one a conversion is switching to, or the one playing.
  String? get _tickedAudio => playback.pending.value?.audio ?? _audioId;

  ({List<SubtitleTrack> tracks, List<TrackLabel> labels}) get _subtitles {
    final tracks = playback.subtitleTracks;
    return (tracks: tracks, labels: subtitleLabels(tracks));
  }

  // The subtitles to tick: ones a conversion is switching to (`no`: none), or the ones shown.
  String? get _tickedSubtitle => switch (playback.pending.value?.subtitle) {
    null => _subtitleId,
    'no' => null,
    final switching => switching,
  };

  // A chip names the track; two of the same name add what tells them apart, such as SDH, or their number.
  static String _chipName(TrackLabel label, List<TrackLabel> all) {
    final twins = all.where((other) => other.name == label.name && !identical(other, label)).toList();
    if (twins.isEmpty) return label.name;
    final parts = label.detail?.split(' · ') ?? const <String>[];
    // The first part of the detail no other one of that name has; the PC numbers twins whose details are the same.
    final telling = parts.where((part) => twins.every((twin) => !(twin.detail?.split(' · ').contains(part) ?? false))).firstOrNull;
    return telling == null ? label.name : '${label.name} $telling';
  }

  static String _shortQuality(String quality) => switch (quality) {
    'original' => 'Original',
    _ => qualityLabel(quality),
  };

  DockChipValue get _audioChip {
    final audio = _audio;
    if (audio.tracks.isEmpty) return const DockChipValue('Audio', off: true);
    final at = audio.tracks.length == 1 ? 0 : audio.tracks.indexWhere((t) => t.id == _tickedAudio);
    return at < 0
        ? const DockChipValue('Audio', off: true)
        : DockChipValue(_chipName(audio.labels[at], audio.labels), busy: playback.pending.value?.audio != null);
  }

  DockChipValue get _subtitleChip {
    final subtitles = _subtitles;
    final at = subtitles.tracks.indexWhere((t) => t.id == _tickedSubtitle);
    final busy = playback.pending.value?.subtitle != null;
    return at < 0 ? DockChipValue('Off', off: true, busy: busy) : DockChipValue(_chipName(subtitles.labels[at], subtitles.labels), busy: busy);
  }

  DockChipValue? get _qualityChip {
    final stream = playback.stream;
    if (stream == null || stream.qualities.length < 2) return null;
    final switching = playback.pending.value?.quality;
    return switching != null ? DockChipValue(_shortQuality(switching), busy: true) : DockChipValue(_shortQuality(stream.quality));
  }

  ChipMenuCard _menuCard(DockMenu menu, double maxHeight) {
    void pick(Future<void> Function() change) {
      _closeMenu();
      unawaited(change().then((_) => _readTracks()));
    }

    void all(PlayerOptionsTab tab) {
      _closeMenu();
      _options(tab);
    }

    switch (menu) {
      case DockMenu.audio:
        final audio = _audio;
        return ChipMenuCard(
          title: 'Audio',
          maxHeight: maxHeight,
          options: [
            for (var i = 0; i < audio.tracks.length; i++)
              ChipMenuOption(
                name: audio.labels[i].name,
                detail: audio.labels[i].detail,
                selected: audio.tracks[i].id == _tickedAudio || audio.tracks.length == 1,
                onTap: () => pick(() => playback.chooseAudio(audio.tracks[i])),
              ),
          ],
          onAllOptions: () => all(PlayerOptionsTab.audio),
        );
      case DockMenu.subtitles:
        final subtitles = _subtitles;
        return ChipMenuCard(
          title: 'Subtitles',
          maxHeight: maxHeight,
          options: [
            ChipMenuOption(name: 'Off', selected: _tickedSubtitle == null, onTap: () => pick(() => playback.chooseSubtitle(null))),
            for (var i = 0; i < subtitles.tracks.length; i++)
              ChipMenuOption(
                name: subtitles.labels[i].name,
                detail: subtitles.labels[i].detail,
                selected: subtitles.tracks[i].id == _tickedSubtitle,
                onTap: () => pick(() => playback.chooseSubtitle(subtitles.tracks[i])),
              ),
          ],
          onAllOptions: () => all(PlayerOptionsTab.subtitles),
        );
      case DockMenu.quality:
        final stream = playback.stream;
        final switching = playback.pending.value?.quality;
        return ChipMenuCard(
          title: 'Quality',
          maxHeight: maxHeight,
          options: [
            for (final quality in stream?.qualities ?? const <String>[])
              ChipMenuOption(
                name: qualityLabel(quality),
                selected: switching == null ? stream?.quality == quality : switching == quality,
                busy: switching == quality,
                onTap: () {
                  _closeMenu();
                  unawaited(playback.changeQuality(quality));
                },
              ),
          ],
          onAllOptions: () => all(PlayerOptionsTab.quality),
        );
    }
  }

  // Subtitles move up while the dock shows, rather than sit under it.
  double _subtitleLift = -1;

  void _placeSubtitles(bool shown, {bool upright = false}) {
    final stack = _stackKey.currentContext?.findRenderObject() as RenderBox?;
    final dock = _dockKey.currentContext?.findRenderObject() as RenderBox?;
    // Upright, the strip is short and has nothing over its bottom.
    var lift = upright ? 8.0 : 24.0;
    if (shown && stack != null && dock != null && stack.hasSize && dock.hasSize) {
      final top = dock.localToGlobal(Offset.zero, ancestor: stack).dy;
      lift = stack.size.height - top + 12;
    }
    if (lift == _subtitleLift) return;
    _subtitleLift = lift;
    _videoKey.currentState?.setSubtitleViewPadding(EdgeInsets.fromLTRB(16, 0, 16, lift), duration: const Duration(milliseconds: 150));
  }

  @override
  Widget build(BuildContext context) {
    final stream = playback.stream;
    final controller = _controller;
    final player = _player;
    final title = stream?.title ?? 'Opening…';
    final size = MediaQuery.sizeOf(context);
    final portrait = size.height > size.width;
    final narrow = size.width < 600;
    // The controls keep clear of the camera cutout and the rounded corners; the picture may go under them.
    final safe = controlInsets(MediaQuery.of(context), cutout: _cutout);
    final inPip = pip.active.value;
    final pending = playback.pending.value;
    final upNext = playback.upNext.value;
    // A wide video held upright, while the player turns with the phone: the video at the top, and the rest under it.
    // Sideways, the video is full screen; back upright, it is at the top again. So is a video that isn't wide, or once the
    // player no longer turns with the phone, full screen in its own shape. The controls kept on screen in portrait full
    // screen hide again after a while.
    if (_centered && (!portrait || !_follows || !_wide)) {
      _centered = false;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _scheduleHide();
      });
    }
    final layout = _layoutOf(portrait: portrait);
    final upright = layout == PlayerLayout.upright && controller != null && player != null;
    _noteLayout(upright);
    // A move between layouts the drag started is over once another layout shows, as when the phone has turned.
    final morphing = _morphing != null && _morphFrom == layout ? _morphing : null;
    if (_morphing != null && morphing == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _morphing != null && _morphFrom != _layout) setState(_endMorph);
      });
    }
    final morph = morphing == null ? 0.0 : _morph.value;
    final shown = _controlsShown || upNext != null || _menu != null;
    final side = portrait ? 14.0 : 22.0;
    final away = _away.value;
    final queues = playback.link.features.contains('queues');
    // Upright, what plays next is listed under the dock where there is room; on a short screen the dock keeps Up next.
    final stripHeight = portrait ? math.min(size.width / _aspect, size.height * 0.4) : 0.0;
    final listed = upright && queues && size.height - safe.top - stripHeight >= 440;

    Widget continueButton({required bool compact}) => Tooltip(
      message: 'Continue on ${widget.pcName}',
      child: Pebble(
        height: 44,
        width: compact ? 44 : null,
        enabled: !_handing && stream != null,
        onTap: _continueOnPc,
        semanticLabel: 'Continue on ${widget.pcName}',
        padding: compact ? EdgeInsets.zero : const EdgeInsets.symmetric(horizontal: 16),
        // In portrait the title needs the room; the button keeps its place as an icon.
        child: compact
            ? (_handing
                  ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: Palette.ink))
                  : const Icon(Icons.desktop_windows_outlined, size: 20))
            : Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.desktop_windows_outlined, size: 19),
                  const SizedBox(width: 8),
                  Text(_handing ? 'Starting…' : 'Continue on PC', style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
                ],
              ),
      ),
    );

    Widget pipButton({double extent = 44}) => Pebble(
      width: extent,
      height: extent,
      onTap: () => unawaited(pip.enter()),
      semanticLabel: 'Picture in picture',
      child: const Icon(Icons.picture_in_picture_alt_rounded, size: 21),
    );

    Widget minimizeButton({double extent = 44}) => Pebble(
      width: extent,
      height: extent,
      onTap: () => unawaited(_minimize()),
      semanticLabel: 'Minimize',
      child: const Icon(Icons.keyboard_arrow_down_rounded, size: 28),
    );

    Widget titleBlock(double size, {int lines = 1}) => Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title, maxLines: lines, overflow: TextOverflow.ellipsis, style: display(size)),
        if (stream?.detail != null)
          Text(
            stream!.detail!,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(color: Color(0xC7FFFFFF), fontSize: 12.5),
          ),
      ],
    );

    Widget body() {
      final topBar = Row(
        children: [
          minimizeButton(),
          const SizedBox(width: 12),
          Expanded(child: titleBlock(portrait ? 19 : 20)),
          // Back upright, for a wide video full screen in a player that turns with the phone.
          if (_follows && _wide && !portrait) ...[
            const SizedBox(width: 10),
            Pebble(
              width: 44,
              height: 44,
              onTap: () => _fullScreen(false),
              semanticLabel: 'Exit full screen',
              child: const Icon(Icons.fullscreen_exit_rounded, size: 24),
            ),
          ],
          if (pip.supported) ...[const SizedBox(width: 10), pipButton()],
          const SizedBox(width: 10),
          continueButton(compact: narrow),
        ],
      );

      Widget timeline() => _LiveTimeline(
        playback: playback,
        player: player!,
        portrait: portrait && upNext == null,
        onSeek: (to) {
          if (!_switchingEpisode) unawaited(player.seek(to));
        },
        onDragging: (dragging) {
          _dragging = dragging;
          if (dragging) {
            _hideTimer?.cancel();
          } else {
            _scheduleHide();
          }
        },
      );

      final Widget dock = upNext != null
          ? _UpNextLive(
              offer: upNext,
              portrait: portrait,
              timeline: timeline(),
              onPlay: () => unawaited(playback.playUpNext()),
              onCancel: () {
                playback.cancelUpNext();
                _showControls();
              },
            )
          : PlayerDock(
              portrait: portrait,
              timeline: timeline(),
              playing: _playing,
              onPlayPause: () {
                if (!_switchingEpisode) unawaited(player!.playOrPause());
                _showControls();
              },
              onBack10: () {
                _seekBy(-10);
                _showControls();
              },
              onForward10: () {
                _seekBy(10);
                _showControls();
              },
              // Previous and Next show for an episode or a queue, as on the PC: Previous goes back to the start after 3
              // seconds, and to the episode before near the start.
              showSteps: playback.inList || playback.previousEpisode != null || playback.nextEpisode != null,
              onPrevious: () => unawaited(playback.previous()),
              onNext: playback.nextEpisode == null ? null : () => unawaited(playback.next()),
              audio: _audioChip,
              subtitles: _subtitleChip,
              quality: _qualityChip,
              openMenu: _menu,
              onChip: _openMenu,
              onCloseMenu: _closeMenu,
              chipKeys: _chipKeys,
              loop: playback.loopMode,
              onLoop: () {
                _cycleLoop();
                _showControls();
              },
              // A film outside any queue has nothing to shuffle.
              shuffle: playback.canShuffle && playback.inList ? playback.shuffle : null,
              onShuffle: _toggleShuffle,
              // Upright, what plays next is listed under the dock already.
              onUpNext: queues && !listed ? () => _options(PlayerOptionsTab.upNext) : null,
            );

      // The open chip's menu sits above the dock, starting where its chip starts.
      Widget? menu;
      if (_menu case final open?) {
        final stack = _stackKey.currentContext?.findRenderObject() as RenderBox?;
        final chip = _chipKeys[open]!.currentContext?.findRenderObject() as RenderBox?;
        final dockBox = _dockKey.currentContext?.findRenderObject() as RenderBox?;
        if (stack != null && chip != null && dockBox != null && stack.hasSize && chip.hasSize && dockBox.hasSize) {
          final width = (size.width - 24 - safe.left - safe.right).clamp(200.0, 300.0);
          final chipLeft = chip.localToGlobal(Offset.zero, ancestor: stack).dx;
          final dockTop = dockBox.localToGlobal(Offset.zero, ancestor: stack).dy;
          final left = chipLeft.clamp(safe.left + 12, size.width - safe.right - 12 - width);
          menu = Positioned(left: left, width: width, bottom: size.height - dockTop + 8, child: _menuCard(open, (dockTop - safe.top - 20).clamp(120.0, 480.0)));
        }
      }

      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _placeSubtitles(shown && !upright, upright: upright);
      });

      // Where the picture is: the whole screen, or the strip at the top; on its way to the small window as it shrinks.
      final stripRect = Rect.fromLTWH(0, safe.top, size.width, stripHeight);
      final layoutRect = upright ? stripRect : Offset.zero & size;
      _pullDistance = math.max(1, size.height / 2 - stripRect.center.dy);
      _growDistance = math.max(1, stripRect.height * 0.6);
      // Moved by a drag: down to the middle of the screen or back up to the top, larger toward full screen sideways (up and
      // out from its bottom edge, which stays put), or down and a little smaller back from it, as in YouTube's player. In
      // portrait full screen the picture is centered in the whole screen.
      final morphTo = switch (morphing) {
        PlayerDrag.pull || PlayerDrag.center => stripRect.translate(0, _pullDistance),
        PlayerDrag.uncenter => stripRect,
        PlayerDrag.grow => Rect.fromLTRB(
          stripRect.center.dx - stripRect.width * 0.625,
          stripRect.bottom - stripRect.height * 1.25,
          stripRect.center.dx + stripRect.width * 0.625,
          stripRect.bottom,
        ),
        PlayerDrag.shrink => Rect.fromCenter(
          center: size.center(Offset(0, size.height * 0.35)),
          width: size.width * 0.85,
          height: size.height * 0.85,
        ),
        _ => layoutRect,
      };
      final videoRect = Rect.lerp(layoutRect, morphTo, morph)!;
      // Pulled down, what is under the picture goes down with it as it fades.
      final pulled = morphing == PlayerDrag.pull || morphing == PlayerDrag.center ? videoRect.top - layoutRect.top : 0.0;
      final shrink = _towardMini ? Curves.easeOut.transform(away) : 0.0;
      final pictureRect = _towardMini && away > 0 ? Rect.lerp(videoRect, _awayRect(size), shrink)! : videoRect;
      // Everything but the picture fades as it shrinks, quickly, so the small window is the picture alone.
      // So do the controls of the layout a drag leaves, the next layout's come in once it shows; pulled down, they go as the
      // picture reaches the middle.
      final rest =
          (_towardMini ? (1 - away * 3).clamp(0.0, 1.0) : 1.0) *
          (1 - morph * (morphing == PlayerDrag.pull || morphing == PlayerDrag.center ? 1.1 : 2)).clamp(0.0, 1.0);
      final moving = away > 0 || morphing != null;

      final picture = Stack(
        fit: StackFit.expand,
        children: [
          Video(key: _videoKey, controller: controller!, controls: NoVideoControls, fill: Colors.black, fit: _fit),
          if (playback.heldPicture.value case final held?)
            IgnorePointer(
              child: ColoredBox(
                color: Colors.black,
                child: FittedBox(
                  fit: _fit,
                  clipBehavior: Clip.hardEdge,
                  child: SizedBox(width: held.aspectRatio * 1000, height: 1000, child: RawImage(image: held.image, fit: BoxFit.fill)),
                ),
              ),
            ),
          // Taps show or hide the controls and double taps on a side seek (see _tapUp); swipes move the picture between
          // layouts or into the small window (see playerDrag), a pinch zooms, and holding plays at twice the speed.
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapUp: _tapUp,
              onLongPressStart: _holdStarted,
              onLongPressEnd: (_) => _holdEnded(),
              onScaleStart: _scaleStart,
              onScaleUpdate: _scaleUpdate,
              onScaleEnd: _scaleEnd,
            ),
          ),
          IgnorePointer(
            child: StreamBuilder<bool>(
              stream: player!.stream.buffering,
              initialData: player.state.buffering,
              builder: (context, buffering) => buffering.data == true && pending == null && !_heldQuietly && !_towardMini
                  ? const Center(
                      child: SizedBox(width: 36, height: 36, child: CircularProgressIndicator(color: Palette.accent, strokeWidth: 2.5)),
                    )
                  : const SizedBox.shrink(),
            ),
          ),
          if (_rippleSeconds != 0) _SeekRipple(seconds: _rippleSeconds),
          if (_fast || _flashText != null)
            Positioned(
              top: upright ? 12 : safe.top + 72,
              left: 0,
              right: 0,
              child: IgnorePointer(
                child: Center(child: _Flash(text: _fast ? '2× speed' : _flashText!, icon: _fast ? Icons.fast_forward_rounded : null)),
              ),
            ),
          // Upright, the picture's own buttons: down to the small window, picture in picture and full screen.
          if (upright)
            IgnorePointer(
              ignoring: !shown || moving,
              child: AnimatedOpacity(
                opacity: shown ? rest : 0,
                duration: const Duration(milliseconds: 180),
                child: Stack(
                  children: [
                    const Positioned(
                      left: 0,
                      right: 0,
                      top: 0,
                      height: 72,
                      child: IgnorePointer(
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.topCenter,
                              end: Alignment.bottomCenter,
                              colors: [Color(0x8A000000), Color(0x00000000)],
                            ),
                          ),
                        ),
                      ),
                    ),
                    Positioned(left: 8, top: 8, child: minimizeButton(extent: 40)),
                    if (pip.supported) Positioned(right: 8, top: 8, child: pipButton(extent: 40)),
                    Positioned(
                      right: 8,
                      bottom: 8,
                      child: Pebble(
                        width: 40,
                        height: 40,
                        onTap: () => _fullScreen(true),
                        semanticLabel: 'Full screen',
                        child: const Icon(Icons.fullscreen_rounded, size: 24),
                      ),
                    ),
                  ],
                ),
              ),
            ),
        ],
      );

      // Over the picture, the top bar and the dock take swipes as the picture does, whether or not the player turns with
      // the phone: they move it between layouts, into the small window, or open Up next. Their buttons still take taps,
      // and the timeline its sideways drags.
      Widget swipes(Widget child) => GestureDetector(
        onVerticalDragStart: (_) => _dragStarted(),
        onVerticalDragUpdate: (details) => _dragBy(details.delta.dy, onPicture: true),
        onVerticalDragEnd: (details) => _dragEnded(details.velocity.pixelsPerSecond.dy),
        child: child,
      );

      // Upright, under the picture: the title, the dock, and what plays next.
      Widget panel() => LayoutBuilder(
        builder: (context, constraints) {
          final header = Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 12, 0),
            child: Row(
              children: [
                Expanded(child: titleBlock(19, lines: 2)),
                const SizedBox(width: 10),
                continueButton(compact: true),
              ],
            ),
          );
          final controls = Padding(
            padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
            child: KeyedSubtree(key: _dockKey, child: dock),
          );
          // On a short screen the list has no room; the rest scrolls.
          if (!listed) {
            return SingleChildScrollView(
              padding: EdgeInsets.only(bottom: safe.bottom + 12),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [header, controls]),
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              header,
              controls,
              const SizedBox(height: 10),
              Expanded(
                child: MediaQuery.removePadding(
                  context: context,
                  removeTop: true,
                  child: Padding(
                    padding: EdgeInsets.only(bottom: safe.bottom),
                    child: _listFor == null ? null : UpNextList(key: ValueKey(_listFor), playback: playback, inSheet: false),
                  ),
                ),
              ),
            ],
          );
        },
      );

      return Stack(
        key: _stackKey,
        fit: StackFit.expand,
        children: [
          IgnorePointer(
            child: ColoredBox(
              color: Color.lerp(
                upright ? Palette.canvas : Colors.black,
                switch (morphing) {
                  PlayerDrag.pull || PlayerDrag.center || PlayerDrag.grow => Colors.black,
                  PlayerDrag.uncenter => Palette.canvas,
                  _ => upright ? Palette.canvas : Colors.black,
                },
                morph,
              )!.withValues(alpha: _towardMini ? 1 - away : 1),
            ),
          ),
          if (upright)
            Positioned(
              top: stripRect.bottom,
              left: safe.left,
              right: safe.right,
              bottom: 0,
              child: Transform.translate(
                offset: Offset(0, pulled),
                // A swipe down on the title or the dock takes the picture to portrait full screen, and up full screen
                // sideways, as on the picture; the list scrolls.
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onVerticalDragStart: (_) => _dragStarted(),
                  onVerticalDragUpdate: (details) => _dragBy(details.delta.dy, onPicture: false),
                  onVerticalDragEnd: (details) => _dragEnded(details.velocity.pixelsPerSecond.dy),
                  child: IgnorePointer(ignoring: moving, child: Opacity(opacity: rest, child: _FadeIn(child: panel()))),
                ),
              ),
            ),
          Positioned.fromRect(
            rect: pictureRect,
            child: ClipRRect(borderRadius: BorderRadius.circular(12 * shrink), child: picture),
          ),
          if (!upright)
            _FadeIn(
              child: IgnorePointer(
                ignoring: !shown || moving,
                child: Opacity(
                  opacity: rest,
                  child: AnimatedOpacity(
                    opacity: shown ? 1 : 0,
                    duration: const Duration(milliseconds: 180),
                    child: Stack(
                      children: [
                        // A menu dims the picture, and a tap on it closes the menu.
                        if (_menu != null)
                          Positioned.fill(
                            child: GestureDetector(
                              onTap: _closeMenu,
                              child: const ColoredBox(color: Color(0x52000000)),
                            ),
                          ),
                        AnimatedOpacity(
                          opacity: _menu == null ? 1 : 0,
                          duration: const Duration(milliseconds: 150),
                          child: IgnorePointer(
                            ignoring: _menu != null,
                            child: Stack(
                              children: [
                                const Positioned(
                                  left: 0,
                                  right: 0,
                                  top: 0,
                                  height: 130,
                                  child: IgnorePointer(
                                    child: DecoratedBox(
                                      decoration: BoxDecoration(
                                        gradient: LinearGradient(
                                          begin: Alignment.topCenter,
                                          end: Alignment.bottomCenter,
                                          colors: [Color(0x9E000000), Color(0x00000000)],
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                                Positioned(top: safe.top + 14, left: safe.left + side, right: safe.right + side, child: swipes(topBar)),
                              ],
                            ),
                          ),
                        ),
                        // As far from the bottom edge as the top bar is from the top (see controlInsets on the gesture strip).
                        // The up-next card's timeline is its last row, and takes touches down to 4 dp above the card's
                        // bottom: the card rises as far as it takes to keep that drag above the gesture strip.
                        Positioned(
                          left: safe.left + side,
                          right: safe.right + side,
                          bottom: upNext == null ? safe.bottom + 14 : [safe.bottom + 14, MediaQuery.systemGestureInsetsOf(context).bottom].reduce((a, b) => a > b ? a : b),
                          child: KeyedSubtree(key: _dockKey, child: swipes(dock)),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          // Upright, a menu dims everything else, and a tap anywhere closes it.
          if (upright && _menu != null)
            Positioned.fill(
              child: GestureDetector(
                onTap: _closeMenu,
                child: const ColoredBox(color: Color(0x52000000)),
              ),
            ),
          ?menu,
          if (pending?.episode != null)
            Positioned(
              top: upright ? stripRect.top + 12 : safe.top + 72,
              left: 0,
              right: 0,
              child: IgnorePointer(
                child: Opacity(opacity: rest, child: Center(child: _PendingChip(text: pending!.label))),
              ),
            ),
        ],
      );
    }

    final Widget content = switch (playback.phase) {
      // The small window shows the picture alone; its own buttons replace the controls.
      _ when inPip && controller != null => Video(key: ObjectKey(controller), controller: controller, controls: NoVideoControls, fill: Colors.black),
      PhonePlaybackPhase.failed => _Problem(message: playback.error ?? "The video didn't open.", onBack: () => unawaited(_close()), insets: safe),
      _ when controller == null || player == null => _Opening(title: title, onBack: () => unawaited(_minimize()), insets: safe),
      _ => body(),
    };
    final video = controller != null && player != null && !inPip && playback.phase != PhonePlaybackPhase.failed;
    return PopScope(
      // Back shrinks the player into the small window, as YouTube's does; the video plays on there.
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _back();
      },
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: video && _towardMini
            ? content
            // Sliding in from the bottom or out of it; and, with no picture to shrink, fading toward the small window.
            : _towardMini
            ? Opacity(opacity: 1 - _away.value, child: ColoredBox(color: Colors.black, child: content))
            : Transform.translate(
                offset: Offset(0, _away.value * size.height),
                child: ColoredBox(color: Colors.black, child: content),
              ),
      ),
    );
  }
}

/// A swipe on the picture, by how far ([dy], down positive) and how fast ([velocity]) it went.
enum Swipe { up, down, none }

@visibleForTesting
Swipe swipeOf(double dy, double velocity) {
  final down = dy > 50 || velocity > 600;
  final up = dy < -50 || velocity < -600;
  if (down == up) return Swipe.none;
  return down ? Swipe.down : Swipe.up;
}

/// How the player lays the video out.
enum PlayerLayout {
  /// A wide video held upright, while the player turns with the phone: at the top, with the rest under it.
  upright,

  /// The same in portrait full screen: in the middle of a black screen, with the full-screen controls on it.
  centered,

  /// The same video turned sideways, full screen.
  fullScreenOfUpright,

  /// Full screen in the video's own shape: any video while the player keeps it, or a tall one.
  fullScreen,
}

/// What a drag on the picture does.
enum PlayerDrag {
  /// Shrinks the player into the small window.
  minimize,

  /// Upright, on the picture: pulls it down toward the middle with what is under it; let go, the player goes on into the
  /// small window.
  pull,

  /// Upright, below the picture: moves it down to the middle with what is under it, into portrait full screen.
  center,

  /// Moves it back up (portrait full screen to upright).
  uncenter,

  /// Grows it toward full screen sideways, its bottom edge staying put (upright to full screen).
  grow,

  /// Shrinks it back from full screen to upright.
  shrink,

  /// Up next, once let go.
  upNext,
}

/// What a drag [down] (or up) does in [layout], [onPicture] or below it, as in YouTube's player. Upright, down on the
/// picture pulls it toward the small window and below it goes to portrait full screen, and up goes full screen
/// sideways. In portrait full screen, up goes back to the top and down shrinks the player; a wide video full screen
/// sideways goes back upright. In full screen in the video's own shape, down shrinks the player and up lists what plays
/// next.
@visibleForTesting
PlayerDrag playerDrag(PlayerLayout layout, {required bool down, bool onPicture = true}) => switch ((layout, down)) {
  (PlayerLayout.upright, true) => onPicture ? PlayerDrag.pull : PlayerDrag.center,
  (PlayerLayout.upright, false) => PlayerDrag.grow,
  (PlayerLayout.centered, false) => PlayerDrag.uncenter,
  (PlayerLayout.fullScreenOfUpright, true) => PlayerDrag.shrink,
  (_, true) => PlayerDrag.minimize,
  (_, false) => PlayerDrag.upNext,
};

/// Controls that come in with a layout fade in, rather than appear at once.
class _FadeIn extends StatelessWidget {
  const _FadeIn({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => TweenAnimationBuilder<double>(
    tween: Tween(begin: 0, end: 1),
    duration: const Duration(milliseconds: 220),
    curve: Curves.easeOut,
    builder: (context, opacity, child) => Opacity(opacity: opacity, child: child),
    child: child,
  );
}

/// A word over the picture for a moment: the speed while it is held, or the zoom a pinch chose.
class _Flash extends StatelessWidget {
  const _Flash({required this.text, this.icon});
  final String text;
  final IconData? icon;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: const ShapeDecoration(color: Color(0xCC000000), shape: StadiumBorder()),
    child: Padding(
      padding: const EdgeInsets.fromLTRB(14, 7, 14, 7),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(text, style: const TextStyle(color: Colors.white, fontSize: 13.5, fontWeight: FontWeight.w600)),
          if (icon != null) ...[const SizedBox(width: 6), Icon(icon, color: Colors.white, size: 18)],
        ],
      ),
    ),
  );
}

/// The timeline, following the player's position, length and buffer.
class _LiveTimeline extends StatelessWidget {
  const _LiveTimeline({required this.player, required this.playback, required this.portrait, required this.onSeek, required this.onDragging});
  final Player player;
  final PhonePlayback playback;
  final bool portrait;
  final ValueChanged<Duration> onSeek;
  final ValueChanged<bool> onDragging;

  @override
  Widget build(BuildContext context) => StreamBuilder<Duration>(
    stream: player.stream.duration,
    initialData: player.state.duration,
    builder: (context, duration) => StreamBuilder<Duration>(
      stream: player.stream.buffer,
      initialData: player.state.buffer,
      builder: (context, buffer) => StreamBuilder<Duration>(
        stream: player.stream.position,
        initialData: player.state.position,
        builder: (context, position) => DockTimeline(
          portrait: portrait,
          // Just opened at a place (another quality, a recovery), media_kit says 0:00 until libmpv has gone there.
          position: playback.positionKnown ? position.data ?? Duration.zero : Duration(milliseconds: playback.openedAtMs),
          duration: (duration.data ?? Duration.zero) > Duration.zero ? duration.data! : Duration(milliseconds: playback.stream?.durationMs ?? 0),
          buffered: buffer.data ?? Duration.zero,
          onSeek: onSeek,
          onDragging: onDragging,
        ),
      ),
    ),
  );
}

/// The up-next dock, counting down, as on the PC.
class _UpNextLive extends StatefulWidget {
  const _UpNextLive({required this.offer, required this.portrait, required this.timeline, required this.onPlay, required this.onCancel});
  final UpNextOffer offer;
  final bool portrait;
  final Widget timeline;
  final VoidCallback onPlay;
  final VoidCallback onCancel;

  @override
  State<_UpNextLive> createState() => _UpNextLiveState();
}

class _UpNextLiveState extends State<_UpNextLive> {
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(milliseconds: 100), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final offer = widget.offer;
    final left = offer.deadline.difference(DateTime.now());
    return UpNextDock(
      title: offer.step.title,
      detail: offer.step.detail,
      secondsLeft: (left.inMilliseconds / 1000).ceil().clamp(0, 999),
      progress: (1 - left.inMilliseconds / offer.length.inMilliseconds).clamp(0.0, 1.0),
      timeline: widget.timeline,
      onPlay: widget.onPlay,
      onCancel: widget.onCancel,
      portrait: widget.portrait,
    );
  }
}

/// How far a double tap seeked, over the side it was tapped on.
/// A double tap's seek over its side of the picture: an arrow that slides off toward that edge on every tap, over how far
/// the taps in a row have gone, with nothing behind them.
class _SeekRipple extends StatefulWidget {
  const _SeekRipple({required this.seconds});
  final int seconds;

  @override
  State<_SeekRipple> createState() => _SeekRippleState();
}

class _SeekRippleState extends State<_SeekRipple> with SingleTickerProviderStateMixin {
  late final AnimationController _slide = AnimationController(vsync: this, duration: const Duration(milliseconds: 550))..forward();

  static const _shadows = [Shadow(color: Color(0x99000000), blurRadius: 8)];

  @override
  void didUpdateWidget(_SeekRipple old) {
    super.didUpdateWidget(old);
    // Each tap sends another arrow.
    if (widget.seconds != old.seconds) _slide.forward(from: 0);
  }

  @override
  void dispose() {
    _slide.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final forward = widget.seconds > 0;
    final edge = forward ? 1.0 : -1.0;
    return IgnorePointer(
      child: Align(
        alignment: Alignment(edge, 0),
        child: FractionallySizedBox(
          widthFactor: 0.42,
          heightFactor: 1,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              SizedBox(
                height: 40,
                child: AnimatedBuilder(
                  animation: _slide,
                  builder: (context, child) {
                    final t = _slide.value;
                    // From just inside the middle of the side toward its edge, quickly in and fading out as it nears it.
                    final x = Curves.easeOutCubic.transform(t);
                    final opacity = t < 0.15 ? t / 0.15 : (1 - (t - 0.55) / 0.45).clamp(0.0, 1.0);
                    return Align(
                      alignment: Alignment(edge * (-0.15 + x * 0.95), 0),
                      child: Opacity(opacity: opacity, child: child),
                    );
                  },
                  child: Icon(
                    forward ? Icons.fast_forward_rounded : Icons.fast_rewind_rounded,
                    color: Colors.white,
                    size: 36,
                    shadows: _shadows,
                  ),
                ),
              ),
              const SizedBox(height: 2),
              Text(
                '${forward ? '+' : '−'}${widget.seconds.abs()} s',
                style: const TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w700, shadows: _shadows),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// What the player waits on, over the picture: the next episode.
class _PendingChip extends StatelessWidget {
  const _PendingChip({required this.text});
  final String text;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: const ShapeDecoration(color: Color(0xE6151A17), shape: StadiumBorder()),
    child: Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 16, 8),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: Palette.accent)),
          const SizedBox(width: 10),
          Flexible(
            child: Text(
              text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Palette.ink, fontSize: 13.5, fontWeight: FontWeight.w500),
            ),
          ),
        ],
      ),
    ),
  );
}

class _Opening extends StatelessWidget {
  const _Opening({required this.title, required this.onBack, required this.insets});
  final String title;
  final VoidCallback onBack;

  /// As _Problem's.
  final EdgeInsets insets;
  @override
  Widget build(BuildContext context) => Padding(
    padding: insets,
    child: Stack(
      children: [
        Positioned(
          left: 4,
          top: 4,
          child: IconButton(
            tooltip: 'Back',
            onPressed: onBack,
            icon: const Icon(Icons.arrow_back_rounded, color: Colors.white),
          ),
        ),
        Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const CircularProgressIndicator(color: Palette.accent, strokeWidth: 2.5),
              const SizedBox(height: 16),
              Text(title, style: const TextStyle(color: Colors.white, fontSize: 15)),
              const SizedBox(height: 4),
              const Text('Getting the video from the PC', style: TextStyle(color: Color(0x99FFFFFF), fontSize: 13)),
            ],
          ),
        ),
      ],
    ),
  );
}

class _Problem extends StatelessWidget {
  const _Problem({required this.message, required this.onBack, required this.insets});
  final String message;
  final VoidCallback onBack;

  /// Clear of the cutout and the bars, which Flutter doesn't report while the player hides the bars (see controlInsets).
  final EdgeInsets insets;
  @override
  Widget build(BuildContext context) => Padding(
    padding: insets,
    child: Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.error_outline_rounded, color: Palette.danger, size: 34),
            const SizedBox(height: 12),
            Text(
              message,
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white, fontSize: 15, height: 1.35),
            ),
            const SizedBox(height: 18),
            PebbleButton(label: 'Back', onTap: onBack),
          ],
        ),
      ),
    ),
  );
}

/// How far the player's controls keep from the screen's edges: clear of the camera cutout and of any bars showing.
/// With the system bars hidden, Android reports no cutout in the padding, so it comes from [cutout] (asked of Android)
/// or the display features. The gesture strip along the bottom doesn't count: it takes only drags, with the bars hidden
/// a swipe there shows them rather than going home, and the dock's one drag, the timeline, sits far above it. (The
/// up-next card, whose timeline is at its bottom, rises above the strip on its own.)
@visibleForTesting
EdgeInsets controlInsets(MediaQueryData view, {EdgeInsets cutout = EdgeInsets.zero}) {
  final reported = cutout;
  double most(Iterable<double> values) => values.fold(0, (a, b) => a > b ? a : b);
  cutout = EdgeInsets.zero;
  final size = view.size;
  for (final feature in view.displayFeatures.where((f) => f.type == DisplayFeatureType.cutout)) {
    final b = feature.bounds;
    // The cutout belongs to the edge it is nearest; the controls stay past its far side. A camera in a corner touches two
    // edges: it belongs to the screen's short edge, as Android reports it, so turned sideways it moves the controls in
    // from the side rather than lifting the dock.
    final top = {'top': b.top, 'bottom': size.height - b.bottom};
    final sides = {'left': b.left, 'right': size.width - b.right};
    final distances = size.height >= size.width ? {...top, ...sides} : {...sides, ...top};
    final edge = distances.entries.reduce((a, b) => a.value <= b.value ? a : b).key;
    cutout = switch (edge) {
      'top' => cutout.copyWith(top: most([cutout.top, b.bottom])),
      'bottom' => cutout.copyWith(bottom: most([cutout.bottom, size.height - b.top])),
      'left' => cutout.copyWith(left: most([cutout.left, b.right])),
      _ => cutout.copyWith(right: most([cutout.right, size.width - b.left])),
    };
  }
  return EdgeInsets.fromLTRB(
    most([view.viewPadding.left, view.padding.left, cutout.left, reported.left]),
    most([view.viewPadding.top, view.padding.top, cutout.top, reported.top]),
    most([view.viewPadding.right, view.padding.right, cutout.right, reported.right]),
    most([view.viewPadding.bottom, view.padding.bottom, cutout.bottom, reported.bottom]),
  );
}
