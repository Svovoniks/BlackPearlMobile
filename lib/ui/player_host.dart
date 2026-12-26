import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/physics.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
// media_kit_video 2.0.1: on an upgrade, check wid, widListener, videoParamsSubscription, rect, lock and
// VideoOutputManager.SetSurfaceSize against [sizePictureFor] and [releasePictureFor].
// ignore: implementation_imports
import 'package:media_kit_video/src/video_controller/android_video_controller/real.dart' show AndroidVideoController;

import '../connection/remote_link.dart';
import '../playback/phone_playback.dart';
import '../playback/picture_in_picture.dart';
import '../playback/video_shape.dart';
import '../storage/app_settings.dart';
import 'player_screen.dart';
import 'theme.dart';

/// How the player screen was left: swiped down to the small window, which plays on, or closed, which stops the video.
enum PlayerExit { minimize, close }

/// One controller per player: the player screen and the small window show the same picture.
final Expando<VideoController> _controllers = Expando('video controllers');
VideoController? videoControllerFor(Player player) =>
    debugNoPicture ? null : _controllers[player] ??= VideoController(player, configuration: VideoControllerConfiguration(vo: debugVideoOutput));

/// Stop the Android surface from using a player that is about to be disposed. Only look up an existing output:
/// creating one here would wait for another frame, possibly while the app is in the background.
Future<void> releasePictureFor(Player player) async {
  final controller = _controllers[player];
  if (controller == null) return;
  _controllers[player] = null;
  await drainPictureUpdates(controller.platform.future);
}

@visibleForTesting
Future<void> drainPictureUpdates(Future<PlatformVideoController> platform) async {
  final output = await platform;
  if (output is! AndroidVideoController) return;
  // media_kit marks the player disposed before it removes widListener. A surface change can still be setting
  // properties or seeking at that point. Stop both sources of work before waiting behind them on their own lock.
  // Do this outside Player.dispose: the seek needs the player lock that dispose takes.
  output.wid.removeListener(output.widListener);
  await output.videoParamsSubscription?.cancel();
  await output.lock.synchronized(() {});
}

/// Gives [player]'s video output the size of the picture it is about to show, before libmpv opens the file. media_kit
/// sizes the output (an Android surface) itself once libmpv has shown a first picture and so knows the size; libmpv
/// then starts the output and decodes that picture again. Asked for the same size ahead of that, through media_kit's
/// own channel, the output is there when the file opens, and media_kit finds nothing to change. A size that turns out
/// wrong costs what it cost before: media_kit sizes it again.
Future<void> sizePictureFor(Player player, int width, int height) async {
  // An opening can still be waiting for the previous resize when the player is released.
  final controller = _controllers[player];
  if (controller == null || width <= 0 || height <= 0) return;
  final output = await controller.platform.future;
  if (output is! AndroidVideoController) return;
  final rect = output.rect.value;
  if (rect != null && rect.width.toInt() == width && rect.height.toInt() == height) return;
  final handle = await player.handle;
  if (_controllers[player] != controller) return;
  final ready = Completer<void>();
  void listener() {
    if (!ready.isCompleted) ready.complete();
  }

  output.wid.addListener(listener);
  try {
    await _videoOutputs.invokeMethod<void>('VideoOutputManager.SetSurfaceSize', {'handle': handle.toString(), 'width': width.toString(), 'height': height.toString()});
    // The surface comes back through media_kit's channel, and media_kit hands it to libmpv under its lock.
    await ready.future.timeout(const Duration(seconds: 1), onTimeout: () {});
    await output.lock.synchronized(() {});
  } finally {
    output.wid.removeListener(listener);
  }
}

// media_kit_video's own channel to its Android side (AndroidVideoController).
const MethodChannel _videoOutputs = MethodChannel('com.alexmercerind/media_kit_video');

/// Debug builds: libmpv's video output in place of media_kit's own (`--vo=null`, for an emulator whose GPU libmpv can't
/// draw with: the player then opens and plays without a picture).
String? debugVideoOutput;

/// Tests: players get no video output (media_kit's needs a real libmpv), and show as still opening.
@visibleForTesting
bool debugNoPicture = false;

/// Notes whether a sheet or a dialog is on top of the pages, which the small window keeps out of the way of.
class PlayerRouteObserver extends NavigatorObserver {
  final List<Route<dynamic>> _routes = [];

  /// A sheet or a dialog is on top.
  final ValueNotifier<bool> popupOnTop = ValueNotifier(false);

  void _changed() {
    final popup = _routes.lastOrNull is PopupRoute;
    // Routes change while the navigator builds; the window follows right after.
    scheduleMicrotask(() => popupOnTop.value = popup);
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _routes.add(route);
    _changed();
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _routes.remove(route);
    _changed();
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _routes.remove(route);
    _changed();
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    final at = oldRoute == null ? -1 : _routes.indexOf(oldRoute);
    if (newRoute != null) {
      if (at < 0) {
        _routes.add(newRoute);
      } else {
        _routes[at] = newRoute;
      }
    } else if (at >= 0) {
      _routes.removeAt(at);
    }
    _changed();
  }
}

/// The phone's own player, above every page of the app (MaterialApp's builder). Opened, it fills the screen as a page
/// of its own (PlayerScreen); swiped down, or left with Back, it shrinks to a small window at a side that plays on
/// while the user browses, as YouTube's player does. A tap on the window opens the player again. As Android's picture in
/// picture does, it moves with a finger and, let go, goes to a side at that height (the one it was on, unless left past
/// the middle or thrown sideways); dropped on the ✕ that shows at the bottom while it moves, or with its own ✕, it
/// closes the video; a pinch makes it larger or smaller. Leaving the
/// app while the window plays moves the video to picture in picture, as from the player.
class PlayerHost extends StatefulWidget {
  const PlayerHost({super.key, required this.navigator, required this.observer, required this.child});
  final GlobalKey<NavigatorState> navigator;
  final PlayerRouteObserver observer;
  final Widget child;

  static PlayerHostState? maybeOf(BuildContext context) => context.getInheritedWidgetOfExactType<_HostScope>()?.host;

  @override
  State<PlayerHost> createState() => PlayerHostState();
}

class _HostScope extends InheritedWidget {
  const _HostScope({required this.host, required super.child});
  final PlayerHostState host;

  @override
  bool updateShouldNotify(_HostScope oldWidget) => false;
}

/// One video watched on the phone, from the time it is asked for until it is closed.
class _Session {
  _Session({
    required this.playback,
    required this.viewing,
    required this.opened,
    required this.pcName,
    this.settings,
    this.onHandedToPc,
    this.onClosed,
  });
  final PhonePlayback playback;
  final int viewing;
  final Future<void> opened;
  final String pcName;
  final AppSettings? settings;
  final VoidCallback? onHandedToPc;
  final VoidCallback? onClosed;

  /// The player screen, while it shows.
  TransitionRoute<PlayerExit>? route;
}

class PlayerHostState extends State<PlayerHost> with WidgetsBindingObserver, SingleTickerProviderStateMixin {
  _Session? _session;
  bool _mini = false;
  bool _starting = false;

  // Where the small window rests, how large it is, and where it is while a finger moves it. Bottom left at first: the
  // Library's section button and the play buttons at the ends of rows are on the right.
  MiniPlace _place = const MiniPlace(right: false);
  double _scale = 1;
  Rect? _dragged;
  // Let go, it flies on to its place from where it was and as fast as it was thrown, on a spring (see _settleMove).
  Rect? _flung;
  (SpringSimulation, SpringSimulation)? _flight;
  late final Ticker _flier = createTicker(_fly);

  // The window's buttons (Play/Pause and ✕), as the player's controls: there when it appears and after a tap, gone
  // 3 seconds after the last touch while the video plays (see _hideButtonsLater).
  bool _buttons = true;
  Timer? _buttonsOff;

  // The system bars' room, as last seen with the bars showing: the full-screen player hides them, and still needs to know
  // where the small window will be.
  EdgeInsets _bars = EdgeInsets.zero;

  // Whether the bar showing what the PC plays is at the bottom, which the window keeps above.
  RemoteLink? _barSource;
  bool _selector = false;
  bool Function()? _barShows;
  bool _bar = false;

  Player? _player;
  final List<StreamSubscription<Object?>> _subscriptions = [];
  // Back from picture in picture to the app (not closed): the player opens once the app shows.
  bool _expandOnReturn = false;

  PictureInPicture get pip => PictureInPicture.instance;

  /// The phone's video, while one is open (on the player screen or in the small window).
  PhonePlayback? get playback => _session?.playback;

  /// Whether the video shows in the small window.
  bool get minimized => _mini && _session != null;

  @override
  void initState() {
    super.initState();
    widget.observer.popupOnTop.addListener(_rebuild);
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed || !_expandOnReturn) return;
    _expandOnReturn = false;
    if (minimized && !pip.active.value) expand();
  }

  // While the tree is locked (a page going away calls close()), the change shows on the next frame.
  bool get _locked => SchedulerBinding.instance.schedulerPhase == SchedulerPhase.persistentCallbacks;

  Future<void> _unlocked() async {
    if (!_locked) return;
    final done = Completer<void>();
    SchedulerBinding.instance.addPostFrameCallback((_) => done.complete());
    SchedulerBinding.instance.scheduleFrame();
    await done.future;
  }

  /// The window keeps above the bar that shows what the PC plays, while [shows] says it is there; [source] says when
  /// that may have changed.
  void followBottomBar(RemoteLink source, bool Function() shows) {
    if (identical(source, _barSource)) return;
    _barSource?.removeListener(_barChanged);
    _barSource?.tv.removeListener(_barChanged);
    _barSource = source..addListener(_barChanged);
    source.tv.addListener(_barChanged);
    _barShows = shows;
    _barChanged();
  }

  /// The tabs that followed [source] went: no bar to keep above.
  void stopFollowingBottomBar(RemoteLink source) {
    if (!identical(source, _barSource)) return;
    source.removeListener(_barChanged);
    source.tv.removeListener(_barChanged);
    _barSource = null;
    _barShows = null;
    _barChanged();
  }

  void _barChanged() {
    final bar = _barShows?.call() ?? false;
    final tv = _barSource?.tv;
    final selector = tv != null && (tv.supported || tv.active);
    if (bar == _bar && selector == _selector) return;
    _selector = selector;
    _bar = bar;
    if (_mini) _rebuild();
  }

  @override
  void dispose() {
    _barSource?.removeListener(_barChanged);
    _barSource?.tv.removeListener(_barChanged);
    WidgetsBinding.instance.removeObserver(this);
    widget.observer.popupOnTop.removeListener(_rebuild);
    _leaveMini();
    _easing?.cancel();
    _flier.dispose();
    super.dispose();
  }

  void _rebuild() {
    if (mounted) setState(() {});
  }

  /// Starts a video on the phone with [start] and shows the player. A video open already, in the small window, stops
  /// first. [onClosed] is called once the video has stopped.
  Future<void> open({
    required PhonePlayback playback,
    required Future<void> Function(PhonePlayback playback) start,
    required String pcName,
    AppSettings? settings,
    VoidCallback? onHandedToPc,
    VoidCallback? onClosed,
  }) async {
    // A second tap while the first one starts.
    if (_starting || (_session != null && !_mini)) return;
    _starting = true;
    try {
      await close();
    } finally {
      _starting = false;
    }
    if (!mounted) return;
    final viewing = playback.startViewing();
    final session = _Session(
      playback: playback,
      viewing: viewing,
      // Its error, if it fails, is the player's to show; closing waits for it either way (_stop).
      opened: start(playback)..ignore(),
      pcName: pcName,
      settings: settings,
      onHandedToPc: onHandedToPc,
      onClosed: onClosed,
    );
    _session = session;
    unawaited(_show(session));
  }

  /// Opens the player screen again over the small window.
  void expand() {
    final session = _session;
    if (session == null || !_mini) return;
    unawaited(_show(session, from: _windowRect(MediaQuery.sizeOf(context))));
  }

  Future<void> _show(_Session session, {Rect? from}) async {
    final navigator = widget.navigator.currentState;
    if (navigator == null) return;
    _leaveMini();
    setState(() => _mini = false);
    final route = PageRouteBuilder<PlayerExit>(
      opaque: false,
      // The player draws its own way in and out: up from the bottom, out of the small window and back into it.
      transitionDuration: Duration.zero,
      reverseTransitionDuration: Duration.zero,
      pageBuilder: (context, _, _) => PlayerScreen(
        playback: session.playback,
        pcName: session.pcName,
        settings: session.settings,
        onHandedToPc: session.onHandedToPc,
        from: from,
        miniRect: miniRectFor,
      ),
    );
    session.route = route;
    final exit = await navigator.push(route);
    if (!identical(_session, session)) return;
    session.route = null;
    if (exit == PlayerExit.minimize && session.playback.active && mounted) {
      _enterMini(session);
      return;
    }
    _session = null;
    if (mounted) setState(() {});
    await route.completed;
    await _stop(session);
  }

  /// Closes the phone's video, on the player screen or in the small window: it stops once its picture is off screen,
  /// and the PC learns where it got to.
  Future<void> close() async {
    await _unlocked();
    final session = _session;
    if (session == null) return;
    _leaveMini();
    _session = null;
    _dragged = null;
    _land();
    if (mounted) setState(() => _mini = false);
    final route = session.route;
    session.route = null;
    if (route != null && route.isActive) {
      route.navigator?.removeRoute(route);
    }
    await _stop(session);
  }

  /// The phone's video is gone without being stopped here (its playback was let go with the PC's link): only the
  /// window and the player screen go.
  void drop(PhonePlayback playback) {
    final session = _session;
    if (session == null || !identical(session.playback, playback)) return;
    if (_locked) {
      SchedulerBinding.instance.addPostFrameCallback((_) => drop(playback));
      return;
    }
    _leaveMini();
    _session = null;
    final route = session.route;
    session.route = null;
    if (route != null && route.isActive) route.navigator?.removeRoute(route);
    if (mounted) setState(() => _mini = false);
  }

  Future<void> _stop(_Session session) async {
    // libmpv's picture must be off screen before the player goes.
    await WidgetsBinding.instance.endOfFrame;
    session.playback.cancelOpening(session.viewing);
    // A video that failed to open stops too: left as it was, the phone still counted it as open, out of sight.
    try {
      await session.opened;
    } catch (_) {}
    await session.playback.stop(viewing: session.viewing);
    session.onClosed?.call();
  }

  // ---- The small window ----

  void _enterMini(_Session session) {
    setState(() {
      _mini = true;
      _buttons = true;
    });
    session.playback.addListener(_playbackChanged);
    session.playback.notice.addListener(_notice);
    _follow(session.playback.player);
    pip.onToggle = _pipToggle;
    pip.onDismissed = _pipClosed;
    pip.onShown = _pipShown;
    pip.onReady = _syncPip;
    pip.active.addListener(_pipChanged);
    _syncPip();
    _hideButtonsLater();
  }

  void _leaveMini() {
    _buttonsOff?.cancel();
    _buttonsOff = null;
    // A throw still flying, or a move or a pinch under way, ends with the window.
    _land();
    _dragged = null;
    _liveScale = null;
    _pinching = false;
    _overDismiss = false;
    final session = _session;
    if (_player != null || _subscriptions.isNotEmpty) _follow(null);
    if (pip.onToggle == _pipToggle) pip.onToggle = null;
    if (pip.onDismissed == _pipClosed) pip.onDismissed = null;
    if (pip.onReady == _syncPip) pip.onReady = null;
    if (pip.onShown == _pipShown) pip.onShown = null;
    pip.active.removeListener(_pipChanged);
    _expandOnReturn = false;
    session?.playback.removeListener(_playbackChanged);
    session?.playback.notice.removeListener(_notice);
    if (_mini) unawaited(pip.update(wanted: false));
  }

  void _follow(Player? player) {
    for (final subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    _subscriptions.clear();
    _player = player;
    if (player == null) return;
    void sync(Object? _) {
      _syncPip();
      _rebuild();
    }

    _subscriptions
      ..add(
        player.stream.playing.listen((_) {
          _playingChanged();
          sync(null);
        }),
      )
      ..add(player.stream.width.listen(sync))
      ..add(player.stream.height.listen(sync))
      ..add(player.stream.tracks.listen(sync));
  }

  void _playbackChanged() {
    final session = _session;
    if (session == null || !_mini) return;
    // A video that failed, or stopped elsewhere, leaves nothing to show.
    if (!session.playback.active && session.playback.phase != PhonePlaybackPhase.failed) {
      unawaited(close());
      return;
    }
    if (!identical(session.playback.player, _player)) {
      _follow(session.playback.player);
      _playingChanged();
    }
    _syncPip();
    _rebuild();
  }

  // ---- The window's buttons ----

  bool get _playing => _session?.playback.player?.state.playing ?? false;

  // Gone 3 seconds after the last touch, as the player's controls go. They stay while the video is paused, or still
  // opening, and for a screen reader, which couldn't find them again.
  void _hideButtonsLater() {
    _buttonsOff?.cancel();
    _buttonsOff = null;
    if (!_mini || !_buttons || !_playing) return;
    _buttonsOff = Timer(const Duration(seconds: 3), () {
      _buttonsOff = null;
      // With a finger on the window they stay: its lifting counts the 3 seconds again (see _fingerUp).
      if (!mounted || !_mini || !_playing || _fingers > 0 || MediaQuery.accessibleNavigationOf(context)) return;
      setState(() => _buttons = false);
    });
  }

  // Paused, the buttons stay, and come back if they were gone; playing again, they go after a while.
  void _playingChanged() {
    if (!mounted || !_mini) return;
    if (_playing) return _hideButtonsLater();
    _buttonsOff?.cancel();
    _buttonsOff = null;
    if (!_buttons) setState(() => _buttons = true);
  }

  // A tap brings the buttons back; with them there, it opens the player.
  void _tapped() {
    if (_buttons) return expand();
    setState(() => _buttons = true);
    _hideButtonsLater();
  }

  void _notice() {
    final text = _session?.playback.notice.value;
    if (text == null || !mounted) return;
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text), duration: const Duration(seconds: 6)));
  }

  bool get _switchingEpisode => _session?.playback.pending.value?.episode != null;

  void _playOrPause() {
    if (_switchingEpisode) return;
    unawaited(_session?.playback.player?.playOrPause());
  }

  // ---- Picture in picture from the small window ----

  void _syncPip() {
    if (!_mini) return;
    final state = _session?.playback.player?.state;
    unawaited(
      pip.update(
        wanted: state?.playing ?? false,
        width: (state?.width ?? 0) > 0 ? state!.width! : 16,
        height: (state?.height ?? 0) > 0 ? state!.height! : 9,
        playing: state?.playing ?? false,
      ),
    );
  }

  // A handler of the window's own: the player screen, going away after the window took over, lets go of only its own.
  void _pipShown() => _session?.playback.pictureInPictureShown();

  void _pipToggle() {
    _session?.playback.pictureInPictureShown();
    _playOrPause();
  }

  void _pipClosed() {
    _expandOnReturn = false;
    unawaited(_session?.playback.pictureInPictureClosed());
  }

  // Back from picture in picture to the app, as with its expand button: the player opens, as YouTube's does, once the
  // app shows. Closed, the window says so separately, and the app doesn't show: nothing opens.
  void _pipChanged() {
    _rebuild();
    if (pip.active.value) {
      _expandOnReturn = false;
      return;
    }
    if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
      expand();
    } else {
      _expandOnReturn = true;
    }
  }

  // ---- Where the small window is ----

  /// Where the small window shows a video of [aspect] (width / height) on a screen of [screen], in the place it keeps to:
  /// for the player screen, which shrinks into it.
  Rect miniRectFor(Size screen, double aspect) =>
      miniWindowRect(screen, _bars, aspect, _place, pcBar: _bar, selector: _selector, scale: _scale);

  double get _aspect {
    final state = _session?.playback.player?.state;
    if (state == null) return 16 / 9;
    final (width, height) = shownSize(state.tracks.video, state.track.video.id, state.width, state.height);
    return width > 0 && height > 0 ? width / height : 16 / 9;
  }

  Rect _windowRect(Size screen) {
    final dragged = _dragged;
    // Over the ✕ at the bottom, it shows small on it, as it would go: within 96 dp each way, so a tall video's window
    // stays on the screen there too.
    if (dragged != null && _overDismiss) {
      final small = 96 / math.max(dragged.width, dragged.height);
      return Rect.fromCenter(center: miniDismissCenter(screen, _bars), width: dragged.width * small, height: dragged.height * small);
    }
    return dragged ?? _flung ?? miniRectFor(screen, _aspect);
  }

  // A move or a pinch: one finger moves the window, two also make it larger or smaller. Each time the fingers change, it
  // goes on from where the window is.
  void _moveStart(ScaleStartDetails details) {
    final screen = MediaQuery.sizeOf(context);
    // Caught in flight, it stays under the finger from where it is.
    final rect = _dragged ?? _windowRect(screen);
    _land();
    _caught = false;
    _moveFrom = rect;
    _fingerFrom = details.focalPoint;
    _scaleFrom = _liveScale ?? _scale;
    setState(() {
      _dragged = rect;
      _pinching = details.pointerCount > 1;
      // A second finger takes it off the ✕: two fingers resize it.
      if (_pinching) _overDismiss = false;
    });
  }

  Rect _moveFrom = Rect.zero;
  Offset _fingerFrom = Offset.zero;
  double _scaleFrom = 1;
  // The size a pinch has made the window so far, until it is let go.
  double? _liveScale;
  bool _pinching = false;
  bool _overDismiss = false;
  // The window easing onto the ✕ or off it, rather than jumping.
  Timer? _easing;

  void _moveUpdate(ScaleUpdateDetails details) {
    if (_dragged == null) return;
    final screen = MediaQuery.sizeOf(context);
    var size = _moveFrom.size;
    if (details.pointerCount > 1) {
      final scale = miniScaleWithin(screen, _scaleFrom * details.scale);
      _liveScale = scale;
      size = miniWindowRect(screen, _bars, _aspect, _place, scale: scale).size;
    }
    // Its middle moves as the fingers' middle does.
    final center = _moveFrom.center + (details.focalPoint - _fingerFrom);
    final rect = miniKeptOnScreen(Rect.fromCenter(center: center, width: size.width, height: size.height), screen, _bars);
    // Only with the finger on the ✕ itself: the window passes close to it on its way along the bottom.
    final over = !_pinching && details.pointerCount == 1 && miniOverDismiss(details.focalPoint, screen, _bars, held: _overDismiss);
    if (over != _overDismiss) {
      if (over) unawaited(HapticFeedback.lightImpact());
      _easing?.cancel();
      _easing = Timer(const Duration(milliseconds: 160), () {
        _easing = null;
        _rebuild();
      });
    }
    setState(() {
      _dragged = rect;
      _overDismiss = over;
    });
  }

  void _moveEnd(ScaleEndDetails details) {
    // Fingers still on it: the move goes on from here when they move (see _moveStart).
    if (details.pointerCount > 0) return;
    _settleMove(details.velocity.pixelsPerSecond);
  }

  // Let go: onto the ✕, or on to its place. Once the fingers that moved it are all up, also when the move had no end of
  // its own (fingers lifted one after another without moving in between, see _fingerUp).
  void _settleMove(Offset velocity) {
    final dragged = _dragged;
    if (dragged == null || !mounted) return;
    final screen = MediaQuery.sizeOf(context);
    final over = _overDismiss;
    _scale = _liveScale ?? _scale;
    _liveScale = null;
    _pinching = false;
    _overDismiss = false;
    if (over) {
      setState(() => _dragged = null);
      unawaited(close());
      return;
    }
    final place = miniPlaceFor(dragged, screen, _bars, velocity, wasRight: _place.right);
    final to = miniWindowRect(screen, _bars, dragged.width / dragged.height, place, pcBar: _bar, selector: _selector, scale: _scale);
    // As fast as the finger was going, within reason, and springing a little past its place before it settles.
    final thrown = Offset(velocity.dx.clamp(-6000.0, 6000.0), velocity.dy.clamp(-6000.0, 6000.0));
    _flight = (
      SpringSimulation(_spring, dragged.left, to.left, thrown.dx, tolerance: _settled),
      SpringSimulation(_spring, dragged.top, to.top, thrown.dy, tolerance: _settled),
    );
    _flier
      ..stop()
      ..start();
    setState(() {
      _dragged = null;
      _flung = Rect.fromLTWH(dragged.left, dragged.top, to.width, to.height);
      _place = place;
    });
  }

  static final _spring = SpringDescription.withDampingRatio(mass: 1, stiffness: 320, ratio: 0.8);
  // Within half a pixel and barely moving, it is there.
  static const _settled = Tolerance(distance: 0.5, velocity: 20);

  // A finger on the window as it flies holds it where it is: the move that follows starts from there, and a tap, or a
  // touch that comes to nothing, lets it go on to its place.
  bool _caught = false;

  void _catch() {
    if (_flight == null) return;
    _flier.stop();
    _flight = null;
    _caught = true;
  }

  // The fingers on the window. Once the last is up, and after the gestures have had it (a tap opening the player from
  // where the window is, or the move's end), a catch that came to nothing lets go, and a move still under way ends.
  int _fingers = 0;

  void _fingerDown() {
    _fingers++;
    _catch();
    // A second finger takes it off the ✕ at once: two fingers resize it.
    if (_fingers > 1 && _overDismiss) setState(() => _overDismiss = false);
  }

  void _fingerUp() {
    _fingers = math.max(0, _fingers - 1);
    if (_fingers > 0) return;
    _hideButtonsLater();
    scheduleMicrotask(() {
      if (!mounted || _fingers > 0) return;
      if (_dragged != null) return _settleMove(Offset.zero);
      if (!_caught) return;
      _caught = false;
      if (_flung != null) setState(_land);
    });
  }

  void _fly(Duration elapsed) {
    final flight = _flight;
    final flung = _flung;
    if (flight == null || flung == null || !mounted) return _land();
    final t = elapsed.inMicroseconds / Duration.microsecondsPerSecond;
    final (x, y) = flight;
    if (x.isDone(t) && y.isDone(t)) {
      setState(_land);
      return;
    }
    // Still on the screen, also as it springs past its place by the edge.
    setState(() => _flung = miniKeptOnScreen(Offset(x.x(t), y.x(t)) & flung.size, MediaQuery.sizeOf(context), _bars));
  }

  void _land() {
    _flier.stop();
    _flight = null;
    _flung = null;
  }

  @override
  Widget build(BuildContext context) {
    final view = MediaQuery.of(context);
    if (view.viewPadding.top > 0 || view.viewPadding.bottom > 0) _bars = view.viewPadding;
    final session = _session;
    final mini = _mini && session != null;
    final inPip = mini && pip.active.value;
    final player = session?.playback.player;
    final controller = player == null ? null : videoControllerFor(player);
    final hidden = widget.observer.popupOnTop.value;
    final moving = mini && !inPip && _dragged != null && !_pinching;
    return _HostScope(
      host: this,
      child: Stack(
        fit: StackFit.expand,
        children: [
          widget.child,
          // While the window moves, a ✕ at the bottom to drop it on, which closes the video.
          if (mini && !inPip)
            Positioned.fromRect(
              rect: Rect.fromCenter(center: miniDismissCenter(view.size, _bars), width: 72, height: 72),
              child: IgnorePointer(
                child: AnimatedOpacity(
                  opacity: moving ? 1 : 0,
                  duration: const Duration(milliseconds: 150),
                  child: AnimatedScale(
                    scale: !moving ? 0.6 : (_overDismiss ? 1 : 0.8),
                    duration: const Duration(milliseconds: 150),
                    curve: Curves.easeOutBack,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: _overDismiss ? Colors.white : const Color(0xCC1B1F1D),
                        boxShadow: const [BoxShadow(color: Color(0x66000000), blurRadius: 12)],
                      ),
                      child: Icon(Icons.close_rounded, size: 32, color: _overDismiss ? Colors.black : Colors.white),
                    ),
                  ),
                ),
              ),
            ),
          if (mini && !inPip)
            AnimatedPositioned.fromRect(
              rect: _windowRect(view.size),
              duration: _easing != null
                  ? const Duration(milliseconds: 150)
                  : _dragged != null || _flung != null
                  ? Duration.zero
                  : const Duration(milliseconds: 220),
              curve: Curves.easeOutCubic,
              child: IgnorePointer(
                ignoring: hidden,
                child: AnimatedOpacity(
                  // Out of the way of a sheet or a dialog, which may have buttons where it is.
                  opacity: hidden ? 0 : 1,
                  duration: const Duration(milliseconds: 150),
                  child: Listener(
                    onPointerDown: (_) => _fingerDown(),
                    onPointerUp: (_) => _fingerUp(),
                    onPointerCancel: (_) => _fingerUp(),
                    child: GestureDetector(
                      onTap: _tapped,
                      onScaleStart: _moveStart,
                      onScaleUpdate: _moveUpdate,
                      onScaleEnd: _moveEnd,
                      child: MiniPlayer(
                        playback: session.playback,
                        controller: controller,
                        buttons: _buttons,
                        onPlayPause: _playOrPause,
                        onClose: () => unawaited(close()),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          // Picture in picture shows the whole app in the small window: the video alone fills it.
          if (inPip)
            Positioned.fill(
              child: ColoredBox(
                color: Colors.black,
                child: controller == null ? null : Video(controller: controller, controls: NoVideoControls, fill: Colors.black),
              ),
            ),
        ],
      ),
    );
  }
}

/// How far the small window keeps from the screen's edges, and above the bottom: clear of the tab bar, and of the bar
/// showing what the PC plays when it is there.
const double displaySelectorHeight = 48;
const double _margin = 12, _tabBarRoom = 72, _pcBarRoom = 58, _topRoom = 56;

/// Where the small window rests, as in Android's picture in picture: against the left or the right side, at a height.
@immutable
class MiniPlace {
  const MiniPlace({required this.right, this.top = double.infinity});
  final bool right;

  /// Its top, kept clear of the status bar and of the tab bar (see [miniWindowRect]): infinity is as low as it goes.
  final double top;

  @override
  bool operator ==(Object other) => other is MiniPlace && other.right == right && other.top == top;

  @override
  int get hashCode => Object.hash(right, top);

  @override
  String toString() => 'MiniPlace(${right ? 'right' : 'left'}, $top)';
}

double _baseWidth(Size screen) => (screen.shortestSide * 0.46).clamp(140.0, 260.0);

/// The small window's place on a [screen] with [bars] (the system bars' room), for a video of [aspect], at [place],
/// [scale] times its usual size. Usually about as wide as YouTube's: under half the phone's width, a tall video narrower
/// and as high.
@visibleForTesting
Rect miniWindowRect(
  Size screen,
  EdgeInsets bars,
  double aspect,
  MiniPlace place, {
  bool pcBar = false,
  bool selector = false,
  double scale = 1,
}) {
  final base = _baseWidth(screen) * scale;
  final shape = aspect.clamp(0.56, 2.4);
  final width = shape >= 1 ? base : base * 0.75 * shape;
  final height = shape >= 1 ? base / shape : base * 0.75;
  final left = place.right ? screen.width - bars.right - _margin - width : bars.left + _margin;
  final highest = bars.top + _topRoom;
  final lowest =
      screen.height - bars.bottom - _tabBarRoom - (pcBar ? _pcBarRoom : 0) - (selector ? displaySelectorHeight : 0) - _margin - height;
  return Rect.fromLTWH(left, math.max(bars.top, place.top.clamp(highest, math.max(highest, lowest))), width, height);
}

/// How much larger or smaller than usual a pinch can make the small window on a [screen]: from about 120 dp wide to
/// most of the phone's width, as Android's picture in picture.
@visibleForTesting
double miniScaleWithin(Size screen, double scale) {
  final base = _baseWidth(screen);
  return scale.clamp(math.min(1.0, 120 / base), math.max(1.0, (screen.shortestSide - 2 * _margin) * 0.85 / base));
}

/// Where a small window let go at [rect] with [velocity] goes, from the side it was on ([wasRight]): at the height it would
/// coast to, as far as a fifth of a second at that speed takes it, and on the same side unless it was meant to change:
/// thrown sideways (fast, and more sideways than a throw up or down that drifts), or left well past the middle of its
/// way across. A move up or down a side doesn't take it across.
@visibleForTesting
MiniPlace miniPlaceFor(Rect rect, Size screen, EdgeInsets bars, Offset velocity, {required bool wasRight}) {
  final top = rect.top + velocity.dy * 0.2;
  if (velocity.dx.abs() >= 800 && velocity.dx.abs() >= velocity.dy.abs() * 0.7) return MiniPlace(right: velocity.dx > 0, top: top);
  final least = bars.left + _margin;
  final most = screen.width - bars.right - _margin - rect.width;
  if (most <= least) return MiniPlace(right: wasRight, top: top);
  // How far across it is, from 0 against the left side to 1 against the right: past 60% of the way to change sides.
  final across = (rect.left - least) / (most - least);
  return MiniPlace(right: wasRight ? across > 0.4 : across > 0.6, top: top);
}

/// The middle of the ✕ to drop the small window on at the bottom of a [screen] with [bars]: low over the tab bar, a
/// finger's reach below where the window rests (see [miniOverDismiss]).
@visibleForTesting
Offset miniDismissCenter(Size screen, EdgeInsets bars) => Offset(screen.width / 2, screen.height - bars.bottom - _dismissUp);

/// How far the ✕'s middle is above the bottom, and how near it a finger pulls the window in: on the ✕ itself, which is
/// 72 dp across. The window rests [_tabBarRoom] + [_margin] above the bottom at its lowest, so a finger holding it there,
/// even by its bottom edge, is not on the ✕ as it moves across.
const double _dismissUp = 48, _dismissReach = 36;

/// Whether a finger moving the small window at [finger] holds it over the ✕ at the bottom: the finger on the ✕ itself
/// pulls the window in, as Android's picture in picture does, and once [held] there it stays until the finger is well
/// away, so it doesn't flicker at the edge.
@visibleForTesting
bool miniOverDismiss(Offset finger, Size screen, EdgeInsets bars, {bool held = false}) =>
    (finger - miniDismissCenter(screen, bars)).distance < (held ? 84 : _dismissReach);

/// Where a small window dragged to [rect] shows on a [screen] with [bars]: there, moved back inside the screen and clear
/// of the system bars if any of it is past them, so it can't be dragged or thrown off the screen.
@visibleForTesting
Rect miniKeptOnScreen(Rect rect, Size screen, EdgeInsets bars) {
  final left = rect.left.clamp(bars.left, math.max(bars.left, screen.width - bars.right - rect.width)).toDouble();
  final top = rect.top.clamp(bars.top, math.max(bars.top, screen.height - bars.bottom - rect.height)).toDouble();
  return Offset(left, top) & rect.size;
}

/// The small window: the video with how far it got along the bottom and, while its [buttons] show, Play/Pause and ✕ to
/// close it. Without them it is the picture alone, and a touch where they were is a touch on the window.
class MiniPlayer extends StatelessWidget {
  const MiniPlayer({
    super.key,
    required this.playback,
    required this.controller,
    this.buttons = true,
    required this.onPlayPause,
    required this.onClose,
  });
  final PhonePlayback playback;
  final VideoController? controller;
  final bool buttons;
  final VoidCallback onPlayPause;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final player = playback.player;
    final controller = this.controller;
    final title = playback.stream?.title ?? 'Opening…';
    return Semantics(
      container: true,
      label: buttons ? '$title. Tap to open the player' : '$title. Tap for Play/Pause and Close',
      child: Material(
        color: Colors.black,
        elevation: 10,
        shadowColor: Colors.black,
        borderRadius: BorderRadius.circular(12),
        clipBehavior: Clip.antiAlias,
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (controller != null)
              Video(controller: controller, controls: NoVideoControls, fill: Colors.black)
            else if (playback.phase == PhonePlaybackPhase.failed)
              const Center(child: Icon(Icons.error_outline_rounded, color: Palette.danger, size: 26))
            else
              const Center(
                child: SizedBox(width: 22, height: 22, child: CircularProgressIndicator(color: Palette.accent, strokeWidth: 2.2)),
              ),
            // The buttons, and the shade under them, fade together; gone, they take no touches and aren't read out.
            IgnorePointer(
              ignoring: !buttons,
              child: AnimatedOpacity(
                opacity: buttons ? 1 : 0,
                duration: const Duration(milliseconds: 200),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    const IgnorePointer(child: ColoredBox(color: Color(0x29000000))),
                    if (player != null)
                      Center(
                        child: StreamBuilder<bool>(
                          stream: player.stream.playing,
                          initialData: player.state.playing,
                          builder: (context, playing) => _RoundButton(
                            icon: playing.data == true ? Icons.pause_rounded : Icons.play_arrow_rounded,
                            label: playing.data == true ? 'Pause' : 'Play',
                            size: 40,
                            onTap: onPlayPause,
                          ),
                        ),
                      ),
                    Positioned(
                      top: 0,
                      right: 0,
                      child: _RoundButton(icon: Icons.close_rounded, label: 'Close the video', size: 30, onTap: onClose),
                    ),
                  ],
                ),
              ),
            ),
            if (player != null)
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                height: 3,
                child: IgnorePointer(
                  child: StreamBuilder<Duration>(
                    stream: player.stream.position,
                    initialData: player.state.position,
                    builder: (context, position) {
                      final length = player.state.duration.inMilliseconds;
                      final at = length <= 0 ? 0.0 : ((position.data ?? Duration.zero).inMilliseconds / length).clamp(0.0, 1.0);
                      return Align(
                        alignment: Alignment.centerLeft,
                        child: FractionallySizedBox(widthFactor: at, heightFactor: 1, child: const ColoredBox(color: Palette.accent)),
                      );
                    },
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// A round button on the small window, taking touches around it.
class _RoundButton extends StatelessWidget {
  const _RoundButton({required this.icon, required this.label, required this.size, required this.onTap});
  final IconData icon;
  final String label;
  final double size;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    label: label,
    excludeSemantics: true,
    child: GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.all(6),
        child: Container(
          width: size,
          height: size,
          decoration: const BoxDecoration(color: Color(0x8C000000), shape: BoxShape.circle),
          child: Icon(icon, color: Colors.white, size: size * 0.62),
        ),
      ),
    ),
  );
}
