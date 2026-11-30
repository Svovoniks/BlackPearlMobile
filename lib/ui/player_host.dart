import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/physics.dart';
import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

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
VideoController? videoControllerFor(Player player) => debugNoPicture ? null : _controllers[player] ??= VideoController(player);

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
/// of its own (PlayerScreen); swiped down, or left with Back, it shrinks to a small window in a corner that plays on
/// while the user browses, as YouTube's player does. A tap on the window opens the player again; dragged, it moves to
/// another corner, staying on screen; its ✕ closes the video. Leaving the app while the window plays moves the video to
/// picture in picture, as from the player.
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

  // The corner the small window keeps to, and where it is while a finger drags it. Bottom left at first: the Library's
  // section button and the play buttons at the ends of rows are on the right.
  Alignment _corner = Alignment.bottomLeft;
  Rect? _dragged;
  // Let go, it flies on to its corner from where it was and as fast as it was thrown, on a spring (see _dragEnd).
  Rect? _flung;
  (SpringSimulation, SpringSimulation)? _flight;
  late final Ticker _flier = createTicker(_fly);

  // The system bars' room, as last seen with the bars showing: the full-screen player hides them, and still needs to know
  // where the small window will be.
  EdgeInsets _bars = EdgeInsets.zero;

  // Whether the bar showing what the PC plays is at the bottom, which the window keeps above.
  Listenable? _barSource;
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
  void followBottomBar(Listenable source, bool Function() shows) {
    if (identical(source, _barSource)) return;
    _barSource?.removeListener(_barChanged);
    _barSource = source..addListener(_barChanged);
    _barShows = shows;
    _barChanged();
  }

  /// The tabs that followed [source] went: no bar to keep above.
  void stopFollowingBottomBar(Listenable source) {
    if (!identical(source, _barSource)) return;
    source.removeListener(_barChanged);
    _barSource = null;
    _barShows = null;
    _barChanged();
  }

  void _barChanged() {
    final bar = _barShows?.call() ?? false;
    if (bar == _bar) return;
    _bar = bar;
    if (_mini) _rebuild();
  }

  @override
  void dispose() {
    _barSource?.removeListener(_barChanged);
    WidgetsBinding.instance.removeObserver(this);
    widget.observer.popupOnTop.removeListener(_rebuild);
    _leaveMini();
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
      opened: start(playback),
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
    await session.opened;
    await session.playback.stop(viewing: session.viewing);
    session.onClosed?.call();
  }

  // ---- The small window ----

  void _enterMini(_Session session) {
    setState(() => _mini = true);
    session.playback.addListener(_playbackChanged);
    session.playback.notice.addListener(_notice);
    _follow(session.playback.player);
    pip.onToggle = _pipToggle;
    pip.onDismissed = _pipClosed;
    pip.onShown = _pipShown;
    pip.onReady = _syncPip;
    pip.active.addListener(_pipChanged);
    _syncPip();
  }

  void _leaveMini() {
    // A throw still flying ends with the window.
    _land();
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
      ..add(player.stream.playing.listen(sync))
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
    if (!identical(session.playback.player, _player)) _follow(session.playback.player);
    _syncPip();
    _rebuild();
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

  /// Where the small window shows a video of [aspect] (width / height) on a screen of [screen], in the corner it keeps
  /// to: for the player screen, which shrinks into it.
  Rect miniRectFor(Size screen, double aspect) => miniWindowRect(screen, _bars, aspect, _corner, pcBar: _bar);

  double get _aspect {
    final state = _session?.playback.player?.state;
    if (state == null) return 16 / 9;
    final (width, height) = shownSize(state.tracks.video, state.track.video.id, state.width, state.height);
    return width > 0 && height > 0 ? width / height : 16 / 9;
  }

  Rect _windowRect(Size screen) => _dragged ?? _flung ?? miniRectFor(screen, _aspect);

  void _dragStart(DragStartDetails details) {
    final screen = MediaQuery.sizeOf(context);
    // Caught in flight, it stays under the finger from where it is.
    final rect = _windowRect(screen);
    _land();
    _held = details.globalPosition - rect.topLeft;
    setState(() => _dragged = rect);
  }

  // Where the finger holds the window, from its top left: it moves with the finger, but not off the screen.
  Offset _held = Offset.zero;

  void _dragUpdate(DragUpdateDetails details) {
    final dragged = _dragged;
    if (dragged == null) return;
    final place = (details.globalPosition - _held) & dragged.size;
    setState(() => _dragged = miniKeptOnScreen(place, MediaQuery.sizeOf(context), _bars));
  }

  void _dragEnd(DragEndDetails details) {
    final dragged = _dragged;
    if (dragged == null) return;
    final screen = MediaQuery.sizeOf(context);
    final velocity = details.velocity.pixelsPerSecond;
    final corner = miniCorner(dragged, screen, velocity);
    final to = miniWindowRect(screen, _bars, dragged.width / dragged.height, corner, pcBar: _bar);
    // As fast as the finger was going, within reason, and springing a little past the corner before it settles.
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
      _flung = dragged;
      _corner = corner;
    });
  }

  static final _spring = SpringDescription.withDampingRatio(mass: 1, stiffness: 320, ratio: 0.8);
  // Within half a pixel and barely moving, it is there.
  static const _settled = Tolerance(distance: 0.5, velocity: 20);

  // A finger on the window as it flies holds it where it is: the drag that follows starts from there, and a tap, or a
  // touch that comes to nothing, lets it go on into its corner.
  void _catch() {
    if (_flight == null) return;
    _flier.stop();
    _flight = null;
  }

  void _uncaught() {
    if (_flung == null || _dragged != null) return;
    setState(_land);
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
    // Still on the screen, also as it springs past a corner by the edge.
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
    return _HostScope(
      host: this,
      child: Stack(
        fit: StackFit.expand,
        children: [
          widget.child,
          if (mini && !inPip)
            AnimatedPositioned.fromRect(
              rect: _windowRect(view.size),
              duration: _dragged != null || _flung != null ? Duration.zero : const Duration(milliseconds: 220),
              curve: Curves.easeOutCubic,
              child: IgnorePointer(
                ignoring: hidden,
                child: AnimatedOpacity(
                  // Out of the way of a sheet or a dialog, which may have buttons where it is.
                  opacity: hidden ? 0 : 1,
                  duration: const Duration(milliseconds: 150),
                  child: GestureDetector(
                    onTap: expand,
                    onPanDown: (_) => _catch(),
                    onPanCancel: _uncaught,
                    onPanStart: _dragStart,
                    onPanUpdate: _dragUpdate,
                    onPanEnd: _dragEnd,
                    child: MiniPlayer(
                      playback: session.playback,
                      controller: controller,
                      onPlayPause: _playOrPause,
                      onClose: () => unawaited(close()),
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
const double _margin = 12, _tabBarRoom = 72, _pcBarRoom = 58, _topRoom = 56;

/// The small window's place on a [screen] with [bars] (the system bars' room), for a video of [aspect], in [corner].
/// About as wide as YouTube's: under half the phone's width, a tall video narrower and as high.
@visibleForTesting
Rect miniWindowRect(Size screen, EdgeInsets bars, double aspect, Alignment corner, {bool pcBar = false}) {
  final base = (screen.shortestSide * 0.46).clamp(140.0, 260.0);
  final shape = aspect.clamp(0.56, 2.4);
  final width = shape >= 1 ? base : base * 0.75 * shape;
  final height = shape >= 1 ? base / shape : base * 0.75;
  final left = corner.x < 0 ? bars.left + _margin : screen.width - bars.right - _margin - width;
  final top = corner.y < 0 ? bars.top + _topRoom : screen.height - bars.bottom - _tabBarRoom - (pcBar ? _pcBarRoom : 0) - _margin - height;
  return Rect.fromLTWH(left, math.max(bars.top, top), width, height);
}

/// Where a small window let go at [rect] with [velocity] goes: the corner nearest where it would coast to, as far as a
/// fifth of a second at that speed takes it.
@visibleForTesting
Alignment miniCorner(Rect rect, Size screen, Offset velocity) {
  final aim = rect.center + velocity * 0.2;
  return Alignment(aim.dx < screen.width / 2 ? -1 : 1, aim.dy < screen.height / 2 ? -1 : 1);
}

/// Where a small window dragged to [rect] shows on a [screen] with [bars]: there, moved back inside the screen and clear
/// of the system bars if any of it is past them, so it can't be dragged or thrown off the screen.
@visibleForTesting
Rect miniKeptOnScreen(Rect rect, Size screen, EdgeInsets bars) {
  final left = rect.left.clamp(bars.left, math.max(bars.left, screen.width - bars.right - rect.width)).toDouble();
  final top = rect.top.clamp(bars.top, math.max(bars.top, screen.height - bars.bottom - rect.height)).toDouble();
  return Offset(left, top) & rect.size;
}

/// The small window: the video with Play/Pause, ✕ to close it, and how far it got along the bottom.
class MiniPlayer extends StatelessWidget {
  const MiniPlayer({super.key, required this.playback, required this.controller, required this.onPlayPause, required this.onClose});
  final PhonePlayback playback;
  final VideoController? controller;
  final VoidCallback onPlayPause;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final player = playback.player;
    final controller = this.controller;
    final title = playback.stream?.title ?? 'Opening…';
    return Semantics(
      container: true,
      label: '$title. Tap to open the player',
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
            Positioned(top: 0, right: 0, child: _RoundButton(icon: Icons.close_rounded, label: 'Close the video', size: 30, onTap: onClose)),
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
