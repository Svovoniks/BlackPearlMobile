import 'dart:async';

import 'package:blackpearl_mobile/app_model.dart';
import 'package:blackpearl_mobile/background/background_link.dart';
import 'package:blackpearl_mobile/connection/remote_connection.dart';
import 'package:blackpearl_mobile/connection/transport.dart';
import 'package:blackpearl_mobile/storage/app_settings.dart';
import 'package:blackpearl_mobile/storage/paired_pcs.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

/// The background service, as the app sees it: what it was asked to show, and the buttons on its notification.
class FakeBackground extends BackgroundLink {
  final List<BackgroundNotice> shown = [];
  int stops = 0, asked = 0;
  bool _on = false;
  BackgroundAction? press;

  @override
  bool get running => _on;

  /// Started by Android on its own, before the app said anything.
  bool unsettled = false;
  @override
  bool get mayBeRunning => _on || unsettled;
  @override
  void listen(BackgroundAction onAction) => press = onAction;
  @override
  Future<bool> show(BackgroundNotice notice) async {
    _on = true;
    unsettled = false;
    shown.add(notice);
    return true;
  }

  @override
  Future<void> stop() async {
    _on = false;
    unsettled = false;
    stops++;
  }

  @override
  Future<void> askForNotifications() async => asked++;
}

final pc = PairedPc(pcId: '0123456789ABCDEF0123456789ABCDEF', name: 'Study', server: 'https://rooms.example.com', phoneId: 'a' * 32, secret: 'b' * 64);

AppModel model(FakeBackground background, AppSettings settings) => AppModel(
  store: PairedPcStore(MemorySecretStore()),
  settings: settings,
  background: background,
  connect: (target, {onPaired, onPcName}) => RemoteConnection(
    target: target,
    identity: const PhoneIdentity(appVersion: '1.0.0', device: 'Test phone'),
    connectSocket: (_) => Completer<SignalingSocket>().future,
    createPeer: (_, _) => Completer<PeerLink>().future,
  ),
);

void main() {
  test('with a paired PC the service starts, names the PC, and asks once to show its notification', () async {
    final background = FakeBackground();
    final app = model(background, AppSettings(MemorySettingsStore()));
    await app.store.save([pc]);
    await app.load();
    await pumpEventQueue();
    expect(background.running, isTrue);
    expect(background.shown.last.title, 'Study');
    expect(background.shown.last.text, 'Reconnecting to the PC');
    expect(background.asked, 1);
    app.dispose();
  });

  test('closing the app keeps the link while the service runs, and lets it go once the setting is off', () {
    fakeAsync((async) {
      final background = FakeBackground();
      final settings = AppSettings(MemorySettingsStore());
      final app = model(background, settings);
      unawaited(app.store.save([pc]).then((_) => app.load()));
      async.flushMicrotasks();
      final connection = app.connection!;
      app.paused();
      async.elapse(const Duration(minutes: 5));
      expect(connection.running, isTrue);
      // Turned off in Settings while the app is away.
      unawaited(settings.setBackgroundLink(false));
      async.flushMicrotasks();
      expect(background.running, isFalse);
      async.elapse(const Duration(seconds: 31));
      expect(connection.running, isFalse);
      app.dispose();
    });
  });

  test("the notification's Disconnect drops the link at once, keeps the setting, and opening the app reconnects", () {
    fakeAsync((async) {
      final background = FakeBackground();
      final settings = AppSettings(MemorySettingsStore());
      final app = model(background, settings);
      unawaited(app.store.save([pc]).then((_) => app.load()));
      async.flushMicrotasks();
      final connection = app.connection!;
      app.paused();
      async.elapse(const Duration(minutes: 5));
      expect(connection.running, isTrue);
      expect(background.running, isTrue);

      background.press!('disconnect');
      async.flushMicrotasks();
      expect(connection.running, isFalse);
      expect(background.running, isFalse);
      expect(settings.backgroundLink, isTrue);
      // Nothing brings it back while the app stays closed.
      async.elapse(const Duration(minutes: 5));
      expect(connection.running, isFalse);
      expect(background.running, isFalse);

      app.resumed();
      async.flushMicrotasks();
      expect(app.connection, same(connection));
      expect(connection.running, isTrue);
      expect(background.running, isTrue);
      app.dispose();
    });
  });

  test('a connection halted by a failure only the user can fix keeps no service, and no stale notification', () {
    fakeAsync((async) {
      final background = FakeBackground();
      final app = model(background, AppSettings(MemorySettingsStore()));
      unawaited(app.store.save([pc]).then((_) => app.load()));
      async.flushMicrotasks();
      expect(background.running, isTrue);
      final connection = app.connection!;
      // The PC removed this phone: nothing retries until the user pairs again.
      final broken = PairedPc(pcId: pc.pcId, name: pc.name, server: 'ftp://rooms.example.com', phoneId: pc.phoneId, secret: pc.secret);
      app.select(broken);
      async.flushMicrotasks();
      expect(app.connection, isNot(same(connection)));
      expect(app.connection!.halted, isTrue);
      expect(background.running, isFalse, reason: 'its notification said "Reconnecting to the PC" for good');
      app.paused();
      async.flushMicrotasks();
      expect(background.running, isFalse);
      app.dispose();
    });
  });

  test('switching PCs keeps the service running rather than stopping and starting it in one go', () {
    fakeAsync((async) {
      final background = FakeBackground();
      final app = model(background, AppSettings(MemorySettingsStore()));
      final other = PairedPc(pcId: 'F' * 32, name: 'Den', server: 'https://rooms.example.com', phoneId: 'c' * 32, secret: 'd' * 64);
      unawaited(app.store.save([pc, other]).then((_) => app.load()));
      async.flushMicrotasks();
      expect(background.running, isTrue);
      final stops = background.stops;
      app.select(other);
      async.flushMicrotasks();
      expect(background.stops, stops);
      expect(background.shown.last.title, 'Den');
      unawaited(app.forget(other));
      async.flushMicrotasks();
      expect(background.stops, stops);
      expect(background.shown.last.title, 'Study');
      app.dispose();
    });
  });

  test('a service Android started again by itself stops once the app finds nothing needs it', () async {
    final background = FakeBackground()..unsettled = true;
    final app = model(background, AppSettings(MemorySettingsStore()));
    await app.load();
    await pumpEventQueue();
    expect(background.stops, 1);
    app.dispose();
  });

  test("Disconnect in the shade pulled over the app stays when the shade closes; leaving and opening the app reconnects", () {
    fakeAsync((async) {
      final background = FakeBackground();
      final app = model(background, AppSettings(MemorySettingsStore()));
      unawaited(app.store.save([pc]).then((_) => app.load()));
      async.flushMicrotasks();
      final connection = app.connection!;
      background.press!('disconnect');
      async.flushMicrotasks();
      // The shade closes: Android says the app is resumed, without it having been away.
      app.resumed();
      async.flushMicrotasks();
      expect(connection.running, isFalse);
      app.paused();
      app.resumed();
      async.flushMicrotasks();
      expect(connection.running, isTrue);
      app.dispose();
    });
  });

  test('turning the setting off stops the service; on again starts it', () async {
    final background = FakeBackground();
    final settings = AppSettings(MemorySettingsStore());
    final app = model(background, settings);
    await app.store.save([pc]);
    await app.load();
    await pumpEventQueue();
    await settings.setBackgroundLink(false);
    expect(background.running, isFalse);
    expect(background.stops, greaterThan(0));
    await settings.setBackgroundLink(true);
    await pumpEventQueue();
    expect(background.running, isTrue);
    app.dispose();
  });

  test('a pairing link never starts the service', () async {
    final background = FakeBackground();
    final app = model(background, AppSettings(MemorySettingsStore()));
    await app.load();
    await pumpEventQueue();
    expect(background.shown, isEmpty);
    app.dispose();
  });

  test('settings remember their values', () async {
    final store = MemorySettingsStore();
    final settings = AppSettings(store);
    await settings.setBackgroundLink(false);
    await settings.setAwayQuality('480p');
    await settings.setAwayQuality('8k');
    final again = AppSettings(store);
    await again.load();
    expect(again.backgroundLink, isFalse);
    expect(again.awayQuality, '480p');
  });

  test('the Automatic quality an earlier version saved reads as 720p, its same conversion', () async {
    final store = MemorySettingsStore();
    await store.writeString('awayQuality', 'auto');
    final settings = AppSettings(store);
    await settings.load();
    expect(settings.awayQuality, '720p');
    expect(AppSettings.qualities, isNot(contains('auto')));
    expect(AppSettings(MemorySettingsStore()).awayQuality, '720p');
  });
}
