import 'dart:async';

import 'package:blackpearl_mobile/ui/player_host.dart';
import 'package:blackpearl_mobile/ui/player_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  const phone = Size(400, 800);
  const bars = EdgeInsets.only(top: 24, bottom: 16);

  group('the small window', () {
    test('sits in the bottom right corner, above the tab bar, under half the phone wide', () {
      final rect = miniWindowRect(phone, bars, 16 / 9, Alignment.bottomRight);
      expect(rect.width, closeTo(400 * 0.46, 0.01));
      expect(rect.height, closeTo(rect.width * 9 / 16, 0.01));
      expect(rect.right, 400 - 12);
      // Clear of the navigation bar and the tab bar over it.
      expect(rect.bottom, lessThanOrEqualTo(800 - 16 - 72));
    });

    test('keeps above the bar that shows what the PC plays', () {
      final plain = miniWindowRect(phone, bars, 16 / 9, Alignment.bottomLeft);
      final above = miniWindowRect(phone, bars, 16 / 9, Alignment.bottomLeft, pcBar: true);
      expect(above.bottom, plain.bottom - 58);
      expect(above.left, 12);
    });

    test('keeps to the corner it was moved to, clear of the status bar at the top', () {
      final rect = miniWindowRect(phone, bars, 16 / 9, Alignment.topLeft);
      expect(rect.left, 12);
      expect(rect.top, greaterThan(24));
    });

    test('a tall video is as high as a wide one is wide, but narrow', () {
      final tall = miniWindowRect(phone, bars, 9 / 16, Alignment.bottomRight);
      expect(tall.height, greaterThan(tall.width));
      expect(tall.width / tall.height, closeTo(9 / 16, 0.01));
    });

    test('is no larger than 260 dp wide on a tablet', () {
      expect(miniWindowRect(const Size(1200, 1900), bars, 16 / 9, Alignment.bottomRight).width, 260);
    });

    test('let go, goes to the corner nearest where it was thrown', () {
      final middle = Rect.fromCenter(center: const Offset(200, 400), width: 180, height: 100);
      expect(miniCorner(middle.shift(const Offset(-50, 200)), phone, Offset.zero), Alignment.bottomLeft);
      expect(miniCorner(middle.shift(const Offset(50, -200)), phone, Offset.zero), Alignment.topRight);
      // Thrown up from the bottom left, it goes to the top.
      expect(miniCorner(middle.shift(const Offset(-50, 100)), phone, const Offset(0, -3000)), Alignment.topLeft);
    });

    test('thrown off a side, or mostly past one, closes the video; otherwise it stays', () {
      final rect = Rect.fromLTWH(200, 600, 180, 100);
      expect(miniThrownAway(rect, phone, Offset.zero), isNull);
      expect(miniThrownAway(rect.shift(const Offset(100, 0)), phone, Offset.zero), isTrue);
      expect(miniThrownAway(rect.shift(const Offset(-280, 0)), phone, Offset.zero), isFalse);
      expect(miniThrownAway(rect, phone, const Offset(2400, 200)), isTrue);
      expect(miniThrownAway(rect, phone, const Offset(-2400, 0)), isFalse);
      // A fast throw mostly up or down moves it to another corner instead.
      expect(miniThrownAway(rect, phone, const Offset(1800, -2600)), isNull);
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

    test('down shrinks the player, except a wide video full screen in a player that turns with the phone, which goes back upright', () {
      expect(swipeDownMinimizes(fullScreenOfUpright: false), isTrue);
      expect(swipeDownMinimizes(fullScreenOfUpright: true), isFalse);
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
}
