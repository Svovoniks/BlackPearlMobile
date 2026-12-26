import 'dart:async';

import 'package:blackpearl_mobile/connection/remote_link.dart';
import 'package:blackpearl_mobile/debug/preview.dart';
import 'package:blackpearl_mobile/playback/phone_playback.dart';
import 'package:blackpearl_mobile/playback/picture_in_picture.dart';
import 'package:blackpearl_mobile/protocol/library.dart';
import 'package:blackpearl_mobile/ui/home_shell.dart';
import 'package:blackpearl_mobile/ui/player_host.dart';
import 'package:blackpearl_mobile/ui/player_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';

void main() {
  const phone = Size(400, 800);
  const bars = EdgeInsets.only(top: 24, bottom: 16);

  group('the small window', () {
    test('sits at the bottom on the right, above the tab bar, under half the phone wide', () {
      final rect = miniWindowRect(phone, bars, 16 / 9, const MiniPlace(right: true));
      expect(rect.width, closeTo(400 * 0.46, 0.01));
      expect(rect.height, closeTo(rect.width * 9 / 16, 0.01));
      expect(rect.right, 400 - 12);
      // Clear of the navigation bar and the tab bar over it.
      expect(rect.bottom, lessThanOrEqualTo(800 - 16 - 72));
    });

    test('keeps above the bar that shows what the PC plays', () {
      final plain = miniWindowRect(phone, bars, 16 / 9, const MiniPlace(right: false));
      final above = miniWindowRect(phone, bars, 16 / 9, const MiniPlace(right: false), pcBar: true);
      expect(above.bottom, plain.bottom - 58);
      expect(above.left, 12);
    });

    test('keeps to the side and the height it was moved to, clear of the status bar and the tab bar', () {
      final rect = miniWindowRect(phone, bars, 16 / 9, const MiniPlace(right: false, top: 300));
      expect(rect.left, 12);
      expect(rect.top, 300);
      expect(miniWindowRect(phone, bars, 16 / 9, const MiniPlace(right: false, top: 0)).top, greaterThan(24));
      expect(miniWindowRect(phone, bars, 16 / 9, const MiniPlace(right: true, top: 790)), miniWindowRect(phone, bars, 16 / 9, const MiniPlace(right: true)));
    });

    test('a pinch makes it larger or smaller, within limits', () {
      final usual = miniWindowRect(phone, bars, 16 / 9, const MiniPlace(right: true));
      final larger = miniWindowRect(phone, bars, 16 / 9, const MiniPlace(right: true), scale: 1.5);
      expect(larger.width, closeTo(usual.width * 1.5, 0.01));
      expect(larger.right, usual.right);
      expect(miniScaleWithin(phone, 1.3), 1.3);
      expect(miniWindowRect(phone, bars, 16 / 9, const MiniPlace(right: true), scale: miniScaleWithin(phone, 0.1)).width, closeTo(120, 0.01));
      expect(miniWindowRect(phone, bars, 16 / 9, const MiniPlace(right: true), scale: miniScaleWithin(phone, 9)).width, lessThan(phone.width - 24));
    });

    test('a tall video is as high as a wide one is wide, but narrow', () {
      final tall = miniWindowRect(phone, bars, 9 / 16, const MiniPlace(right: true));
      expect(tall.height, greaterThan(tall.width));
      expect(tall.width / tall.height, closeTo(9 / 16, 0.01));
    });

    test('is no larger than 260 dp wide on a tablet', () {
      expect(miniWindowRect(const Size(1200, 1900), bars, 16 / 9, const MiniPlace(right: true)).width, 260);
    });

    test('let go, rests at its height, on the side it is well across to or was thrown to', () {
      final middle = Rect.fromCenter(center: const Offset(200, 400), width: 180, height: 100);
      MiniPlace from(Rect rect, Offset velocity, {required bool wasRight}) => miniPlaceFor(rect, phone, bars, velocity, wasRight: wasRight);
      expect(from(middle.shift(const Offset(-50, 200)), Offset.zero, wasRight: false), const MiniPlace(right: false, top: 550));
      expect(from(middle.shift(const Offset(80, -200)), Offset.zero, wasRight: false), const MiniPlace(right: true, top: 150));
      // Thrown up and to the right from the left, it goes up the right side.
      expect(from(middle.shift(const Offset(-50, 100)), const Offset(1500, -1000), wasRight: false), const MiniPlace(right: true, top: 250));
    });

    test('keeps its side unless it is left well past the middle or thrown sideways', () {
      // 180 wide on a 400 screen: its left goes from 12 to 208.
      Rect at(double left) => Rect.fromLTWH(left, 400, 180, 100);
      bool right(Rect rect, Offset velocity, {required bool wasRight}) => miniPlaceFor(rect, phone, bars, velocity, wasRight: wasRight).right;
      // Just past the middle isn't enough, either way.
      expect(right(at(120), Offset.zero, wasRight: false), isFalse);
      expect(right(at(100), Offset.zero, wasRight: true), isTrue);
      expect(right(at(140), Offset.zero, wasRight: false), isTrue);
      expect(right(at(80), Offset.zero, wasRight: true), isFalse);
      // A flick up or down a side that drifts sideways stays on its side.
      expect(right(at(12), const Offset(600, -2500), wasRight: false), isFalse);
      expect(right(at(30), const Offset(900, 3000), wasRight: false), isFalse);
      expect(right(at(208), const Offset(-600, 2000), wasRight: true), isTrue);
      // A throw sideways crosses, also from against its side.
      expect(right(at(12), const Offset(1200, -300), wasRight: false), isTrue);
      expect(right(at(208), const Offset(-1200, 900), wasRight: true), isFalse);
    });

    test('the ✕ at the bottom pulls the window in only with the finger on it, and holds it until well away', () {
      final target = miniDismissCenter(phone, bars);
      expect(target.dx, 200);
      expect(target.dy, greaterThan(800 - 16 - 72 - 12));
      // The finger on the ✕ itself, not just near it; once there, it holds until well away.
      expect(miniOverDismiss(target + const Offset(20, -20), phone, bars), isTrue);
      expect(miniOverDismiss(target + const Offset(30, -50), phone, bars), isFalse);
      expect(miniOverDismiss(target + const Offset(30, -50), phone, bars, held: true), isTrue);
      expect(miniOverDismiss(target + const Offset(0, -150), phone, bars, held: true), isFalse);
      // A finger anywhere on the window where it rests at the bottom, also on its bottom edge, is not on the ✕.
      final resting = miniWindowRect(phone, bars, 16 / 9, const MiniPlace(right: false));
      expect(miniOverDismiss(Offset(target.dx, resting.bottom), phone, bars), isFalse);
      expect(miniOverDismiss(Offset(target.dx, resting.bottom + 10), phone, bars), isTrue);
    });

    test('dragged past an edge, stays on screen and clear of the system bars', () {
      final rect = Rect.fromLTWH(200, 600, 180, 100);
      expect(miniKeptOnScreen(rect, phone, bars), rect);
      expect(miniKeptOnScreen(rect.shift(const Offset(300, 0)), phone, bars), Rect.fromLTWH(phone.width - 180, 600, 180, 100));
      expect(miniKeptOnScreen(rect.shift(const Offset(-400, 0)), phone, bars), Rect.fromLTWH(0, 600, 180, 100));
      expect(miniKeptOnScreen(rect.shift(const Offset(0, -700)), phone, bars).top, bars.top);
      expect(miniKeptOnScreen(rect.shift(const Offset(0, 900)), phone, bars).bottom, phone.height - bars.bottom);
    });
  });

  group('swipes on the picture', () {
    test('a swipe is down or up by how far or how fast it went', () {
      expect(swipeOf(80, 0), Swipe.down);
      expect(swipeOf(10, 900), Swipe.down);
      expect(swipeOf(-80, 0), Swipe.up);
      expect(swipeOf(-10, -900), Swipe.up);
      expect(swipeOf(20, 100), Swipe.none);
      // Dragged down, then flicked back up: neither.
      expect(swipeOf(80, -900), Swipe.none);
    });

    test('upright, down on the picture pulls it toward the small window; up goes full screen and down there comes back', () {
      expect(playerDrag(PlayerLayout.upright, down: true), PlayerDrag.pull);
      expect(playerDrag(PlayerLayout.upright, down: false), PlayerDrag.grow);
      expect(playerDrag(PlayerLayout.fullScreenOfUpright, down: true), PlayerDrag.shrink);
      expect(playerDrag(PlayerLayout.fullScreenOfUpright, down: false), PlayerDrag.upNext);
    });

    test('upright, below the picture down goes to portrait full screen (where up comes back and down shrinks the player) and up full screen', () {
      expect(playerDrag(PlayerLayout.upright, down: true, onPicture: false), PlayerDrag.center);
      expect(playerDrag(PlayerLayout.upright, down: false, onPicture: false), PlayerDrag.grow);
      expect(playerDrag(PlayerLayout.centered, down: false), PlayerDrag.uncenter);
      expect(playerDrag(PlayerLayout.centered, down: true), PlayerDrag.minimize);
    });

    test("full screen in the video's own shape, down shrinks the player and up lists what plays next", () {
      expect(playerDrag(PlayerLayout.fullScreen, down: true), PlayerDrag.minimize);
      expect(playerDrag(PlayerLayout.fullScreen, down: false), PlayerDrag.upNext);
    });
  });

  testWidgets('the small window keeps out of the way of a sheet or a dialog on top', (tester) async {
    final navigator = GlobalKey<NavigatorState>();
    final routes = PlayerRouteObserver();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigator,
        navigatorObservers: [routes],
        builder: (context, child) => PlayerHost(navigator: navigator, observer: routes, child: child!),
        home: Builder(
          builder: (context) {
            expect(PlayerHost.maybeOf(context), isNotNull);
            return const Scaffold(body: Text('Library'));
          },
        ),
      ),
    );
    expect(find.text('Library'), findsOneWidget);
    expect(routes.popupOnTop.value, isFalse);

    unawaited(showModalBottomSheet<void>(context: navigator.currentContext!, builder: (_) => const Text('Sheet')));
    await tester.pumpAndSettle();
    expect(routes.popupOnTop.value, isTrue);

    navigator.currentState!.pop();
    await tester.pumpAndSettle();
    expect(routes.popupOnTop.value, isFalse);

    unawaited(navigator.currentState!.push(MaterialPageRoute<void>(builder: (_) => const Scaffold(body: Text('Show')))));
    await tester.pumpAndSettle();
    expect(routes.popupOnTop.value, isFalse);
  });

  group("the phone's video, from the player to the small window and closed", () {
    setUp(() => debugNoPicture = true);
    tearDown(() {
      debugNoPicture = false;
      final pip = PictureInPicture.instance;
      pip.onToggle = pip.onDismissed = pip.onShown = pip.onReady = null;
      pip.active.value = false;
    });

    late FakeRemoteLink pc;
    late PhonePlayback playback;
    late PlayerHostState host;

    Future<void> pumpApp(WidgetTester tester, {VoidCallback? openSelector}) async {
      pc = FakeRemoteLink(pcName: 'Study', status: const LinkStatus(LinkPhase.connected))..offered = const {'watch'};
      playback = PhonePlayback(link: pc, createPlayer: () => throw StateError('no player'));
      final navigator = GlobalKey<NavigatorState>();
      final routes = PlayerRouteObserver();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navigator,
          navigatorObservers: [routes],
          builder: (context, child) => PlayerHost(navigator: navigator, observer: routes, child: child!),
          home: Scaffold(
            body: const Text('Library'),
            bottomNavigationBar: openSelector == null
                ? null
                : Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      DisplaySelector(link: pc, playOnPc: false, onPressed: openSelector),
                      AppTabBar(index: 0, onSelect: (_) {}),
                    ],
                  ),
          ),
        ),
      );
      host = tester.state<PlayerHostState>(find.byType(PlayerHost));
    }

    // The player and the window show spinners while there is no picture, which never settle: frames enough for the
    // player's way in and out (under 300 ms) and what follows.
    Future<void> settle(WidgetTester tester) async {
      for (var i = 0; i < 12; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    // Starts [id] on the phone, as Watch here does; [before] runs as it starts.
    Future<void> watch(WidgetTester tester, String id, _Player player, {void Function()? before, VoidCallback? onClosed}) async {
      unawaited(
        host.open(
          playback: playback,
          pcName: 'Study',
          onClosed: onClosed,
          start: (playback) async {
            before?.call();
            playback.debugShow(player, StreamInfo(id: id, title: 'Title $id', hls: false, quality: 'original', qualities: const ['original']));
          },
        ),
      );
      await settle(tester);
    }

    final player = find.text('Getting the video from the PC');
    final window = find.byType(MiniPlayer);
    Iterable<String> told() => pc.told.map((t) => t.$1);

    testWidgets('the minimized video clears Play on and its button still responds', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(360, 780);
      addTearDown(tester.view.reset);
      var pressed = false;
      await pumpApp(tester, openSelector: () => pressed = true);
      pc.offered = const {'watch', 'tv-targets-v1'};
      host.followBottomBar(pc, () => false);
      pc.setState(null);
      await watch(tester, 'a', _Player());
      await tester.binding.handlePopRoute();
      await settle(tester);
      final selector = find.byType(DisplaySelector);
      expect(tester.getRect(selector).height, 48);
      expect(tester.getRect(window).bottom, lessThanOrEqualTo(tester.getRect(selector).top));
      await tester.tap(find.text('Play on · This phone'));
      await tester.pump();
      expect(pressed, isTrue);
      await tester.tap(find.bySemanticsLabel('Close the video'));
      await settle(tester);
      playback.dispose();
    });

    testWidgets('Back shrinks the player into the small window, which plays on; ✕ stops it and the PC hears it', (tester) async {
      await pumpApp(tester);
      final video = _Player();
      var closed = 0;
      await watch(tester, 'a', video, onClosed: () => closed++);
      expect(player, findsOneWidget);

      await tester.binding.handlePopRoute();
      await settle(tester);
      expect(player, findsNothing);
      expect(window, findsOneWidget);
      expect(host.minimized, isTrue);
      expect(video.playing, isTrue);
      expect(told(), isNot(contains('stream-stop')));
      // The window's own handler, which the player screen going away left in place.
      expect(PictureInPicture.instance.onShown, isNotNull);

      await tester.tap(find.bySemanticsLabel('Close the video'));
      await settle(tester);
      expect(window, findsNothing);
      expect(told(), contains('stream-stop'));
      expect(closed, 1);
      expect(host.playback, isNull);
      playback.dispose();
    });

    testWidgets('a video whose opening failed with an error still stops when the player closes', (tester) async {
      await pumpApp(tester);
      unawaited(
        host.open(
          playback: playback,
          pcName: 'Study',
          start: (playback) async {
            playback.debugShow(_Player(), const StreamInfo(id: 'a', title: 'Title a', hls: false, quality: 'original', qualities: ['original']));
            throw StateError('the player could not open it');
          },
        ),
      );
      await settle(tester);
      unawaited(host.close());
      await settle(tester);
      expect(host.playback, isNull);
      expect(playback.active, isFalse, reason: 'left open, it counted as a video playing on the phone, out of sight');
      expect(told(), contains('stream-stop'));
      playback.dispose();
    });

    testWidgets('a tap opens the player again over the window', (tester) async {
      await pumpApp(tester);
      await watch(tester, 'a', _Player());
      await tester.binding.handlePopRoute();
      await settle(tester);
      // Beside Play/Pause, in the middle.
      await tester.tapAt(tester.getTopLeft(window) + const Offset(16, 50));
      await settle(tester);
      expect(player, findsOneWidget);
      expect(window, findsNothing);
      unawaited(host.close());
      await settle(tester);
      expect(told(), contains('stream-stop'));
      playback.dispose();
    });

    bool buttons(WidgetTester tester) => tester.widget<MiniPlayer>(window).buttons;

    testWidgets('the window\'s buttons go 3 seconds after the last touch while the video plays; a tap brings them back', (tester) async {
      await pumpApp(tester);
      final video = _Player();
      await watch(tester, 'a', video);
      await tester.binding.handlePopRoute();
      await settle(tester);
      expect(buttons(tester), isTrue);
      await tester.pump(const Duration(milliseconds: 2000));
      expect(buttons(tester), isTrue);
      await tester.pump(const Duration(milliseconds: 1000));
      await tester.pump(const Duration(milliseconds: 300));
      expect(buttons(tester), isFalse);

      // Gone, they take no touches: a tap where Pause was, or ✕, brings them back, and nothing else.
      await tester.tapAt(tester.getCenter(window));
      await settle(tester);
      expect(buttons(tester), isTrue);
      expect(video.playing, isTrue);
      expect(player, findsNothing);
      await tester.pump(const Duration(milliseconds: 3000));
      await tester.pump(const Duration(milliseconds: 300));
      expect(buttons(tester), isFalse);
      await tester.tapAt(tester.getRect(window).topRight + const Offset(-20, 20));
      await settle(tester);
      expect(buttons(tester), isTrue);
      expect(window, findsOneWidget);
      expect(told(), isNot(contains('stream-stop')));

      // Back, Pause pauses, and paused they stay.
      await tester.tapAt(tester.getCenter(window));
      await settle(tester);
      expect(video.playing, isFalse);
      await tester.pump(const Duration(seconds: 10));
      expect(buttons(tester), isTrue);
      // Playing again, they go after a while.
      await tester.tapAt(tester.getCenter(window));
      await tester.pump(const Duration(milliseconds: 100));
      expect(video.playing, isTrue);
      await tester.pump(const Duration(milliseconds: 3000));
      await tester.pump(const Duration(milliseconds: 300));
      expect(buttons(tester), isFalse);

      // A tap for the buttons, and one beside them for the player.
      await tester.tapAt(tester.getTopLeft(window) + const Offset(16, 50));
      await settle(tester);
      expect(buttons(tester), isTrue);
      expect(player, findsNothing);
      await tester.tapAt(tester.getTopLeft(window) + const Offset(16, 50));
      await settle(tester);
      expect(player, findsOneWidget);
      unawaited(host.close());
      await settle(tester);
      playback.dispose();
    });

    testWidgets('the window\'s buttons stay while a finger is on it, and come back when the video is paused elsewhere', (tester) async {
      await pumpApp(tester);
      final video = _Player();
      await watch(tester, 'a', video);
      await tester.binding.handlePopRoute();
      await settle(tester);
      // Held and moved for longer than they would take to go.
      final finger = await tester.startGesture(tester.getTopLeft(window) + const Offset(16, 50));
      for (var i = 0; i < 20; i++) {
        await finger.moveBy(const Offset(0, -6));
        await tester.pump(const Duration(milliseconds: 200));
      }
      expect(buttons(tester), isTrue);
      await finger.up();
      await tester.pump(const Duration(milliseconds: 2500));
      expect(buttons(tester), isTrue);
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump(const Duration(milliseconds: 300));
      expect(buttons(tester), isFalse);

      // Moved without them, it stays without them.
      await tester.dragFrom(tester.getCenter(window), const Offset(0, 80));
      await settle(tester);
      expect(buttons(tester), isFalse);
      expect(video.playing, isTrue);

      // Paused from elsewhere (the PC's sound taking over, headphones unplugged), Play shows.
      await video.pause();
      await settle(tester);
      expect(buttons(tester), isTrue);
      await tester.pump(const Duration(seconds: 10));
      expect(buttons(tester), isTrue);
      unawaited(host.close());
      await settle(tester);
      playback.dispose();
    });

    testWidgets('with a screen reader, the window\'s buttons stay', (tester) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(accessibleNavigation: true);
      addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
      await pumpApp(tester);
      await watch(tester, 'a', _Player());
      await tester.binding.handlePopRoute();
      await settle(tester);
      await tester.pump(const Duration(seconds: 10));
      expect(buttons(tester), isTrue);
      unawaited(host.close());
      await settle(tester);
      playback.dispose();
    });

    testWidgets('thrown, the window flies on from where it was let go into the corner it was thrown at, on the screen', (tester) async {
      await pumpApp(tester);
      await watch(tester, 'a', _Player());
      await tester.binding.handlePopRoute();
      await settle(tester);
      final screen = tester.view.physicalSize / tester.view.devicePixelRatio;
      final start = tester.getRect(window);
      expect(start.center.dx, lessThan(screen.width / 2), reason: 'bottom left at first');
      // A quick throw up and to the right, from beside Play/Pause.
      await tester.flingFrom(start.topLeft + const Offset(16, 50), const Offset(120, -160), 2500);
      final letGo = tester.getRect(window);
      await tester.pump(const Duration(milliseconds: 16));
      final next = tester.getRect(window);
      // It goes on the way it was thrown from where the finger left it, rather than jumping or stopping.
      expect(next.left, greaterThan(letGo.left));
      expect(next.top, lessThan(letGo.top));
      final seen = <Rect>[];
      for (var i = 0; i < 90; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        seen.add(tester.getRect(window));
      }
      for (final rect in seen) {
        expect(rect.left, greaterThanOrEqualTo(0));
        expect(rect.top, greaterThanOrEqualTo(0));
        expect(rect.right, lessThanOrEqualTo(screen.width));
        expect(rect.bottom, lessThanOrEqualTo(screen.height));
      }
      final end = seen.last;
      expect(end.center.dx, greaterThan(screen.width / 2));
      expect(end.center.dy, lessThan(screen.height / 2));
      expect(seen[seen.length - 2], end, reason: 'settled');
      unawaited(host.close());
      await settle(tester);
      playback.dispose();
    });

    testWidgets('caught as it flies, the window stops under the finger; let go without a move, it goes on to its corner', (tester) async {
      await pumpApp(tester);
      await watch(tester, 'a', _Player());
      await tester.binding.handlePopRoute();
      await settle(tester);
      final screen = tester.view.physicalSize / tester.view.devicePixelRatio;
      await tester.flingFrom(tester.getTopLeft(window) + const Offset(16, 50), const Offset(120, -160), 2500);
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      final caught = tester.getRect(window);
      final finger = await tester.startGesture(caught.topLeft + const Offset(16, 30));
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(tester.getRect(window), caught, reason: 'held where it was caught');
      await finger.cancel();
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      final end = tester.getRect(window);
      expect(end.center.dx, greaterThan(screen.width / 2));
      expect(end.center.dy, lessThan(screen.height / 2));
      unawaited(host.close());
      await settle(tester);
      playback.dispose();
    });

    testWidgets('let go, the window rests against its side at the height it was dropped', (tester) async {
      await pumpApp(tester);
      await watch(tester, 'a', _Player());
      await tester.binding.handlePopRoute();
      await settle(tester);
      final screen = tester.view.physicalSize / tester.view.devicePixelRatio;
      final start = tester.getRect(window);
      // Slowly up and a little to the right, still on the left half.
      final finger = await tester.startGesture(start.topLeft + const Offset(16, 30));
      for (var i = 1; i <= 20; i++) {
        await finger.moveBy(const Offset(4, -12));
        await tester.pump(const Duration(milliseconds: 50));
      }
      final dropped = tester.getRect(window);
      await finger.up();
      for (var i = 0; i < 60; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      final end = tester.getRect(window);
      expect(end.left, start.left, reason: 'against the left side');
      expect(end.top, closeTo(dropped.top, 4), reason: 'where it was dropped, not in a corner');
      expect(end.top, lessThan(start.top - 150));
      expect(end.center.dy, lessThan(screen.height));
      unawaited(host.close());
      await settle(tester);
      playback.dispose();
    });

    testWidgets('moved along the bottom to the other side, past the ✕, the window is not pulled onto it', (tester) async {
      await pumpApp(tester);
      await watch(tester, 'a', _Player());
      await tester.binding.handlePopRoute();
      await settle(tester);
      final screen = tester.view.physicalSize / tester.view.devicePixelRatio;
      final target = miniDismissCenter(screen, MediaQuery.of(tester.element(window)).viewPadding);
      final start = tester.getRect(window);
      final finger = await tester.startGesture(start.center);
      // A little lower than it rests, then across: its middle passes over the ✕, the finger (30 dp higher) not on it.
      await finger.moveBy(const Offset(0, -30));
      await tester.pump(const Duration(milliseconds: 50));
      await finger.moveBy(const Offset(0, 76));
      await tester.pump(const Duration(milliseconds: 50));
      var nearest = double.infinity;
      for (var i = 0; i < 30; i++) {
        await finger.moveBy(const Offset(16, 0));
        await tester.pump(const Duration(milliseconds: 30));
        final rect = tester.getRect(window);
        expect(rect.width, start.width, reason: 'not shrunk onto the ✕');
        final away = (rect.center - target).distance;
        if (away < nearest) nearest = away;
      }
      expect(nearest, lessThan(36));
      await tester.pump(const Duration(milliseconds: 200));
      await finger.up();
      for (var i = 0; i < 60; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(told(), isNot(contains('stream-stop')));
      expect(tester.getRect(window).right, screen.width - 12);
      unawaited(host.close());
      await settle(tester);
      playback.dispose();
    });

    testWidgets('held by its bottom edge and moved straight across from where it rests, the window is not pulled onto the ✕', (tester) async {
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await pumpApp(tester);
      await watch(tester, 'a', _Player());
      await tester.binding.handlePopRoute();
      await settle(tester);
      final start = tester.getRect(window);
      final finger = await tester.startGesture(start.bottomLeft + const Offset(20, -3));
      for (var i = 0; i < 40; i++) {
        await finger.moveBy(const Offset(8, 0));
        await tester.pump(const Duration(milliseconds: 30));
        expect(tester.getRect(window).width, start.width, reason: 'not shrunk onto the ✕ at step $i');
      }
      await tester.pump(const Duration(milliseconds: 200));
      await finger.up();
      for (var i = 0; i < 60; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(told(), isNot(contains('stream-stop')));
      expect(tester.getRect(window).right, 400 - 12);
      unawaited(host.close());
      await settle(tester);
      playback.dispose();
    });

    testWidgets('the video gone while the window is moved, the finger lifted after doesn\'t move where the window rests', (tester) async {
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await pumpApp(tester);
      await watch(tester, 'a', _Player());
      await tester.binding.handlePopRoute();
      await settle(tester);
      const screen = Size(400, 800);
      final rests = host.miniRectFor(screen, 16 / 9);
      final finger = await tester.startGesture(tester.getCenter(window));
      for (var i = 0; i < 12; i++) {
        await finger.moveBy(const Offset(18, -18));
        await tester.pump(const Duration(milliseconds: 30));
      }
      expect(tester.getRect(window).left, greaterThan(rests.left + 150));
      host.drop(playback);
      await settle(tester);
      expect(window, findsNothing);
      await finger.up();
      await settle(tester);
      expect(host.miniRectFor(screen, 16 / 9), rests);
      playback.dispose();
    });

    testWidgets('flicked up its side with a drift sideways, the window stays on that side', (tester) async {
      // A phone's width: the drift alone would carry its middle past the screen's.
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await pumpApp(tester);
      await watch(tester, 'a', _Player());
      await tester.binding.handlePopRoute();
      await settle(tester);
      final start = tester.getRect(window);
      await tester.flingFrom(start.topLeft + const Offset(16, 50), const Offset(60, -200), 2500);
      for (var i = 0; i < 90; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      final end = tester.getRect(window);
      expect(end.left, start.left);
      expect(end.top, lessThan(start.top - 200));
      unawaited(host.close());
      await settle(tester);
      playback.dispose();
    });

    testWidgets('dropped on the ✕ that shows at the bottom while it moves, the window closes the video', (tester) async {
      await pumpApp(tester);
      await watch(tester, 'a', _Player());
      await tester.binding.handlePopRoute();
      await settle(tester);
      final screen = tester.view.physicalSize / tester.view.devicePixelRatio;
      final target = miniDismissCenter(screen, MediaQuery.of(tester.element(window)).viewPadding);
      final start = tester.getRect(window);
      final finger = await tester.startGesture(start.center);
      await finger.moveBy(const Offset(0, -30));
      await tester.pump(const Duration(milliseconds: 50));
      await finger.moveTo(target);
      await tester.pump(const Duration(milliseconds: 200));
      // Small on the ✕, as it would go.
      expect(tester.getRect(window).center, target);
      expect(told(), isNot(contains('stream-stop')));
      await finger.up();
      await settle(tester);
      expect(window, findsNothing);
      expect(told(), contains('stream-stop'));
      expect(host.playback, isNull);
      playback.dispose();
    });

    testWidgets('a second finger on the window as it is held on the ✕ takes it off; both up, it rests at a side', (tester) async {
      await pumpApp(tester);
      await watch(tester, 'a', _Player());
      await tester.binding.handlePopRoute();
      await settle(tester);
      final screen = tester.view.physicalSize / tester.view.devicePixelRatio;
      final target = miniDismissCenter(screen, MediaQuery.of(tester.element(window)).viewPadding);
      final start = tester.getRect(window);
      final one = await tester.startGesture(start.center, pointer: 1);
      await one.moveBy(const Offset(0, -30));
      await tester.pump(const Duration(milliseconds: 50));
      await one.moveTo(target);
      await tester.pump(const Duration(milliseconds: 200));
      expect(tester.getRect(window).center, target);
      final two = await tester.startGesture(target + const Offset(30, -10), pointer: 2);
      await tester.pump(const Duration(milliseconds: 50));
      await two.up();
      await one.up();
      for (var i = 0; i < 60; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(told(), isNot(contains('stream-stop')));
      final end = tester.getRect(window);
      expect(end.left == 12 || end.right == screen.width - 12, isTrue, reason: '$end');
      expect(end.width, start.width);
      unawaited(host.close());
      await settle(tester);
      playback.dispose();
    });

    testWidgets('a pinch makes the window larger, and it stays that size', (tester) async {
      await pumpApp(tester);
      await watch(tester, 'a', _Player());
      await tester.binding.handlePopRoute();
      await settle(tester);
      final start = tester.getRect(window);
      final center = start.center;
      final one = await tester.startGesture(center - const Offset(20, 0), pointer: 1);
      final two = await tester.startGesture(center + const Offset(20, 0), pointer: 2);
      for (var i = 0; i < 10; i++) {
        await one.moveBy(const Offset(-4, 0));
        await two.moveBy(const Offset(4, 0));
        await tester.pump(const Duration(milliseconds: 30));
      }
      await one.up();
      await two.up();
      for (var i = 0; i < 60; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      final screen = tester.view.physicalSize / tester.view.devicePixelRatio;
      final end = tester.getRect(window);
      expect(end.width, greaterThan(start.width * 1.3));
      expect(end.width / end.height, closeTo(start.width / start.height, 0.01));
      // Both fingers up at once, it still goes on to rest against a side, at the size it was pinched to.
      expect(end.left == 12 || end.right == screen.width - 12, isTrue, reason: '$end');
      expect(host.miniRectFor(screen, end.width / end.height), end);
      // Into the player and back, it keeps that size.
      await tester.tapAt(end.topLeft + const Offset(16, 50));
      await settle(tester);
      await tester.binding.handlePopRoute();
      await settle(tester);
      expect(tester.getRect(window).width, closeTo(end.width, 0.5));
      unawaited(host.close());
      await settle(tester);
      playback.dispose();
    });

    testWidgets('another video started while one plays in the window stops that one first', (tester) async {
      await pumpApp(tester);
      await watch(tester, 'a', _Player());
      await tester.binding.handlePopRoute();
      await settle(tester);
      bool? stoppedFirst;
      await watch(tester, 'b', _Player(), before: () => stoppedFirst = told().contains('stream-stop'));
      await settle(tester);
      expect(stoppedFirst, isTrue);
      expect(playback.stream?.id, 'b');
      expect(player, findsOneWidget);
      unawaited(host.close());
      await settle(tester);
      playback.dispose();
    });

    testWidgets('a video let go with its link only takes the window away', (tester) async {
      await pumpApp(tester);
      await watch(tester, 'a', _Player());
      await tester.binding.handlePopRoute();
      await settle(tester);
      host.drop(playback);
      await settle(tester);
      expect(window, findsNothing);
      expect(told(), isNot(contains('stream-stop')));
      expect(host.playback, isNull);
      playback.dispose();
    });

    testWidgets('picture in picture closed from the window stays closed; one expanded back to the app opens the player', (tester) async {
      await pumpApp(tester);
      final video = _Player();
      await watch(tester, 'a', video);
      await tester.binding.handlePopRoute();
      await settle(tester);
      final pip = PictureInPicture.instance;

      // Home: the window moves to picture in picture; then its ✕. Android says the window is gone, then that it was
      // closed, with the app out of sight.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      pip.active.value = true;
      await tester.pump();
      pip.active.value = false;
      await tester.pump();
      pip.onDismissed?.call();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await settle(tester);
      expect(video.playing, isFalse);
      // Opened again later: the window, paused, and no player.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await settle(tester);
      expect(player, findsNothing);
      expect(window, findsOneWidget);

      // Picture in picture again, expanded back to the app this time.
      unawaited(video.play());
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      pip.active.value = true;
      await tester.pump();
      pip.active.value = false;
      await tester.pump();
      expect(player, findsNothing, reason: 'not until the app shows');
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await settle(tester);
      expect(player, findsOneWidget);
      expect(video.playing, isTrue);
      unawaited(host.close());
      await settle(tester);
      playback.dispose();
    });
  });
}

/// A player that plays nothing: the host and the player screen see it playing or paused.
class _Player extends Fake implements Player {
  bool _playing = true;
  final _played = StreamController<bool>.broadcast();

  bool get playing => _playing;
  set playing(bool value) {
    _playing = value;
    _played.add(value);
  }

  @override
  PlayerState get state => PlayerState(playing: playing, duration: const Duration(minutes: 20));

  @override
  late final PlayerStream stream = PlayerStream(
    const Stream.empty(), _played.stream, const Stream.empty(), const Stream.empty(), const Stream.empty(),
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
  Future<void> playOrPause() async => playing = !playing;

  @override
  Future<void> setRate(double rate) async {}

  @override
  Future<void> dispose() async {}
}
