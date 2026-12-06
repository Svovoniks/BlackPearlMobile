import 'dart:async';

import 'package:blackpearl_mobile/app_model.dart';
import 'package:blackpearl_mobile/connection/remote_link.dart';
import 'package:blackpearl_mobile/connection/transport.dart';
import 'package:blackpearl_mobile/debug/preview.dart';
import 'package:blackpearl_mobile/storage/app_settings.dart';
import 'package:blackpearl_mobile/storage/paired_pcs.dart';
import 'package:blackpearl_mobile/ui/settings_screen.dart';
import 'package:blackpearl_mobile/ui/theme.dart';
import 'package:blackpearl_mobile/update/app_update.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// GitHub answering when [answer] completes.
class _Releases implements UpdatePlatform {
  Completer<Object?> answer = Completer();

  @override
  Future<Object?> latestRelease() => answer.future;
  @override
  Future<void> download(Uri url, String path, void Function(int received) progress) async {}
  @override
  Future<String> updateFolder() async => '';
  @override
  Future<bool> canInstall() async => true;
  @override
  Future<void> allowInstalls() async {}
  @override
  Future<void> install(String path) async {}
}

const _newer = {
  'tag_name': 'v0.4.1',
  'assets': [
    {
      'name': 'BlackPearl-v0.4.1.apk',
      'size': 1000,
      'browser_download_url': 'https://github.com/Svovoniks/BlackPearlMobile/releases/download/v0.4.1/BlackPearl-v0.4.1.apk',
      'state': 'uploaded',
    },
  ],
};

Future<void> pump(WidgetTester tester, AppUpdater? updater, {AppSettings? settings}) async {
  tester.view.physicalSize = const Size(1080, 2340);
  tester.view.devicePixelRatio = 2.75;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildTheme(),
      home: SettingsScreen(
        model: AppModel(
          store: PairedPcStore(MemorySecretStore()),
          connect: (_, {onPaired, onPcName}) => throw UnsupportedError('test'),
          settings: settings,
        ),
        link: FakeRemoteLink(
          pcName: 'Living room PC',
          status: const LinkStatus(LinkPhase.connected, path: NetworkPath.home),
        ),
        onChoosePc: () {},
        updater: updater,
      ),
    ),
  );
}

void main() {
  testWidgets('Settings checks for updates and says what it found', (tester) async {
    final releases = _Releases();
    final updater = AppUpdater(platform: releases, currentVersion: '0.4.0');
    await pump(tester, updater);
    final button = find.text('Check');
    await tester.ensureVisible(button);
    await tester.pumpAndSettle();
    expect(find.text('BlackPearl Mobile 0.4.0'), findsOneWidget);

    await tester.tap(button);
    await tester.pump();
    expect(find.text('Checking…'), findsOneWidget);
    expect(updater.checking, isTrue);
    // A second tap while it checks does nothing.
    await tester.tap(button);
    releases.answer.complete({'tag_name': 'v0.4.0', 'assets': const []});
    await tester.pumpAndSettle();
    expect(find.text('BlackPearl Mobile 0.4.0 is the latest version.'), findsOneWidget);

    releases.answer = Completer();
    await tester.tap(button);
    await tester.pump();
    releases.answer.completeError(Exception('offline'));
    await tester.pumpAndSettle();
    expect(find.text("Couldn't check for updates. Check the connection and try again."), findsOneWidget);

    // Hours later an automatic check finds a newer version: the answer under the button is out of date, so it goes.
    await tester.pump(const Duration(hours: 7));
    releases.answer = Completer();
    unawaited(updater.check());
    await tester.pump();
    releases.answer.complete(_newer);
    await tester.pumpAndSettle();
    expect(updater.release?.version, '0.4.1');
    expect(find.text("Couldn't check for updates. Check the connection and try again."), findsNothing);
    expect(find.textContaining('BlackPearl Mobile 0.4.1'), findsNothing);

    // Asked again, it says so, and that answer stays.
    releases.answer = Completer()..complete(_newer);
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(find.text('BlackPearl Mobile 0.4.1 is available.'), findsOneWidget);
  });

  testWidgets('Settings has no update check where the app does not update itself', (tester) async {
    await pump(tester, null);
    await tester.pumpAndSettle();
    expect(find.text('Check'), findsNothing);
    expect(find.textContaining('BlackPearl Mobile'), findsNothing);
  });

  testWidgets('Settings shows the PC in use, and Change opens the PCs', (tester) async {
    var chose = 0;
    tester.view.physicalSize = const Size(1080, 2340);
    tester.view.devicePixelRatio = 2.75;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: SettingsScreen(
          model: AppModel(store: PairedPcStore(MemorySecretStore()), connect: (_, {onPaired, onPcName}) => throw UnsupportedError('test')),
          link: FakeRemoteLink(pcName: 'Living room PC', status: const LinkStatus(LinkPhase.connected, path: NetworkPath.home)),
          onChoosePc: () => chose++,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Living room PC'), findsOneWidget);
    await tester.tap(find.text('Change'));
    expect(chose, 1);
  });

  testWidgets('Settings says what a setting does only when its ⓘ is tapped, in a sheet', (tester) async {
    await pump(tester, null);
    await tester.pumpAndSettle();
    expect(find.textContaining('Off, each video opens in its own shape'), findsNothing);

    await tester.tap(find.byTooltip('About Turn with the phone'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Off, each video opens in its own shape'), findsOneWidget);
    await tester.tap(find.text('Got it'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Off, each video opens in its own shape'), findsNothing);
  });

  testWidgets('Settings picks the quality away from home from four, with no Automatic', (tester) async {
    final store = MemorySettingsStore();
    final settings = AppSettings(store);
    await settings.load();
    await pump(tester, null, settings: settings);
    await tester.pumpAndSettle();
    expect(settings.awayQuality, '720p');
    for (final label in ['Original', '1080p', '720p', '480p']) {
      expect(find.text(label), findsOneWidget);
    }
    expect(find.textContaining('Automatic'), findsNothing);

    await tester.tap(find.text('480p'));
    await tester.pumpAndSettle();
    expect(settings.awayQuality, '480p');
    final again = AppSettings(store);
    await again.load();
    expect(again.awayQuality, '480p');
    await tester.tap(find.text('Original'));
    await tester.pumpAndSettle();
    expect(settings.awayQuality, 'original');
  });

  testWidgets('Settings turns following the phone in the player on and off, and keeps it', (tester) async {
    final store = MemorySettingsStore();
    final settings = AppSettings(store);
    await settings.load();
    expect(settings.followPhoneRotation, isFalse);
    await pump(tester, null, settings: settings);
    final toggle = find.text('Turn with the phone');
    await tester.ensureVisible(toggle);
    await tester.pumpAndSettle();
    final where = tester.getCenter(toggle);

    // The whole row flips it.
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(settings.followPhoneRotation, isTrue);
    // Nothing moves under the finger.
    expect(tester.getCenter(toggle), where);
    final again = AppSettings(store);
    await again.load();
    expect(again.followPhoneRotation, isTrue);

    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(settings.followPhoneRotation, isFalse);
    expect(tester.getCenter(toggle), where);
  });

  testWidgets("Settings turns the app's log on and off, and only while crash reports are on", (tester) async {
    final store = MemorySettingsStore();
    final settings = AppSettings(store);
    await settings.load();
    await pump(tester, null, settings: settings);
    final log = find.byKey(const ValueKey('app-log'));
    await tester.ensureVisible(log);
    await tester.pumpAndSettle();
    Switch tile() => tester.widget<Switch>(find.descendant(of: log, matching: find.byType(Switch)));
    expect(find.text("Send the app's log"), findsOneWidget);
    // What it sends is behind its ⓘ, not under it.
    expect(find.textContaining('never titles, names or addresses'), findsNothing);
    expect(tile().value, isTrue);
    final where = tester.getCenter(log);

    await tester.tap(log);
    await tester.pumpAndSettle();
    expect(settings.appLog, isFalse);
    expect(tile().value, isFalse);
    expect(tester.getCenter(log), where);
    final again = AppSettings(store);
    await again.load();
    expect(again.appLog, isFalse);

    await tester.tap(log);
    await tester.pumpAndSettle();
    expect(settings.appLog, isTrue);

    // Crash reports off: the log shows off and doesn't turn on, and comes back as it was with them.
    await tester.tap(find.text('Send crash reports'));
    await tester.pumpAndSettle();
    expect(settings.crashReports, isFalse);
    expect(tile().value, isFalse);
    expect(tile().onChanged, isNull);
    await tester.tap(log);
    await tester.pumpAndSettle();
    expect(settings.appLog, isTrue, reason: 'unchanged underneath');
    await tester.tap(find.text('Send crash reports'));
    await tester.pumpAndSettle();
    expect(tile().value, isTrue);
    expect(tester.getCenter(log), where);
  });

  testWidgets('Settings fits a small phone with large text without overflowing', (tester) async {
    tester.view.physicalSize = const Size(720, 1280);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    tester.platformDispatcher.textScaleFactorTestValue = 1.6;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: SettingsScreen(
          model: AppModel(store: PairedPcStore(MemorySecretStore()), connect: (_, {onPaired, onPcName}) => throw UnsupportedError('test')),
          link: FakeRemoteLink(pcName: 'A PC with a rather long name in the study', status: const LinkStatus(LinkPhase.connected, path: NetworkPath.home)),
          onChoosePc: () {},
          updater: AppUpdater(platform: _Releases(), currentVersion: '0.12.36'),
        ),
      ),
    );
    expect(MediaQuery.textScalerOf(tester.element(find.byType(SettingsScreen))).scale(10), 16);
    await tester.pumpAndSettle();
    await tester.drag(find.byType(ListView), const Offset(0, -3000));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
