import 'dart:async';

import 'package:flutter/foundation.dart';

import 'background/background_link.dart';
import 'connection/remote_connection.dart';
import 'connection/remote_link.dart';
import 'connection/transport.dart';
import 'playback/phone_playback.dart';
import 'playback/phone_sound.dart';
import 'protocol/pair_link.dart';
import 'storage/app_settings.dart';
import 'storage/paired_pcs.dart';

typedef ConnectionFactory = RemoteConnection Function(
  LinkTarget target, {
  void Function(PairedPc pc)? onPaired,
  void Function(String pcId, String name)? onPcName,
});

/// The app's state: the paired PCs, which one the remote is using, its connection, the phone's own player, and the
/// background service that keeps the connection while the app is closed.
class AppModel extends ChangeNotifier {
  AppModel({required this.store, required this.connect, AppSettings? settings, this.background, this.createPlayback, this.createSound})
    : settings = settings ?? AppSettings(MemorySettingsStore()) {
    this.settings.addListener(_settingsChanged);
    background?.listen(_backgroundAction);
  }

  final PairedPcStore store;
  final ConnectionFactory connect;
  final AppSettings settings;

  /// The Android foreground service; null where there is none.
  final BackgroundLink? background;

  /// Makes the phone's player for a connection; null leaves the phone without one (tests).
  final PhonePlayback Function(RemoteConnection connection)? createPlayback;

  PhonePlayback? _playback;
  PhonePlayback? get playback => _playback;

  /// Makes Sound on the phone for a connection; null leaves the phone without it (tests).
  final PhoneSound Function(RemoteConnection connection, AppSettings settings, BackgroundLink? background)? createSound;
  PhoneSound? _sound;
  PhoneSound? get sound => _sound;
  bool _foreground = true;

  List<PairedPc> _pcs = [];
  List<PairedPc> get pcs => List.unmodifiable(_pcs);

  RemoteConnection? _connection;
  RemoteConnection? get connection => _connection;

  bool _loaded = false;
  bool get loaded => _loaded;

  /// Set when the paired PCs couldn't be read; [load] tries again.
  String? _loadError;
  String? get loadError => _loadError;
  bool _loading = false;
  bool get loading => _loading;

  /// A short message about a save that failed, for a snack bar.
  final ValueNotifier<String?> notice = ValueNotifier(null);

  /// Showing the pairing screen even though PCs are paired ("Pair another PC", or a failed code).
  bool _pairingRequested = false;
  bool get showPairing => _loaded && (_pcs.isEmpty && _connection == null || _pairingRequested);

  String? _pairingError;
  String? get pairingError => _pairingError;

  Timer? _backgroundTimer;

  // The notification's Disconnect was pressed while the app showed.
  bool _disconnectedHere = false;

  Future<void> load() async {
    if (_loading) return;
    _loading = true;
    notifyListeners();
    try {
      _pcs = await store.load();
    } catch (_) {
      _loading = false;
      _loadError = "This phone's secure storage didn't open, so the paired PCs can't be read.";
      notifyListeners();
      return;
    }
    String? last;
    try {
      last = await store.lastUsed();
    } catch (_) {}
    _loading = false;
    _loadError = null;
    _loaded = true;
    final pc = _pcs.where((p) => p.pcId == last).firstOrNull ?? _pcs.firstOrNull;
    if (pc != null && _connection == null) _use(LinkTarget.paired(pc));
    // A service Android started again by itself is stopped here when nothing needs it.
    _syncBackground();
    notifyListeners();
  }

  String? get currentPcId => _connection?.target.isPairing == true ? null : _connection?.target.pcId;

  void select(PairedPc pc) {
    _pairingRequested = false;
    _pairingError = null;
    unawaited(_quietly(store.setLastUsed(pc.pcId)));
    _use(LinkTarget.paired(pc));
    notifyListeners();
  }

  /// Starts pairing with a scanned or pasted link (or one the system opened the app with). The PC in use stays
  /// connected meanwhile: a code that doesn't work (used, expired, replaced, or its server out of reach) brings it back,
  /// with the pairing screen saying why.
  void pair(PairLink link) {
    _pairingRequested = false;
    _pairingError = null;
    _use(LinkTarget.pairing(link), hold: true);
    // A code tried while another PC is kept gets a while to pair, and no more: that PC must not stay connected out of
    // sight behind an attempt that neither pairs nor fails.
    _attemptTimer?.cancel();
    if (_held != null) {
      final trial = _connection!;
      _attemptTimer = Timer(pairingAttemptLimit, () {
        final held = _held;
        if (held != null && identical(_connection, trial)) {
          _endAttempt(trial, held, "${trial.pcName} didn't finish pairing this phone. Show the code on the PC again and scan it.");
        }
      });
    }
    notifyListeners();
  }

  /// How long a pairing code is tried while the PC in use is kept, before that PC comes back.
  static const pairingAttemptLimit = Duration(seconds: 45);

  // The working link to the PC in use, kept while a pairing code is tried.
  RemoteConnection? _held;
  Timer? _attemptTimer;

  void _pairingChanged() {
    final trial = _connection;
    final held = _held;
    if (trial == null || held == null || !trial.target.isPairing) return;
    final phase = trial.status.phase;
    // The user has just shown the code on the PC: one that isn't online is a code that won't work, not one to wait for.
    if (phase != LinkPhase.failed && phase != LinkPhase.waitingForPc) return;
    final message = phase == LinkPhase.waitingForPc
        ? "${trial.pcName} isn't online. Open BlackPearl on it, show the code again and scan it."
        : trial.status.message;
    // Not from inside the failing connection's own notification.
    scheduleMicrotask(() => _endAttempt(trial, held, message));
  }

  /// Ends the pairing attempt [trial] and goes back to the PC kept for it, [held]. With [message], the pairing screen
  /// says why; without, the app simply shows that PC again.
  void _endAttempt(RemoteConnection trial, RemoteConnection held, String? message) {
    if (!identical(_connection, trial) || !identical(_held, held)) return;
    _attemptTimer?.cancel();
    _attemptTimer = null;
    _held = null;
    _disposeConnection(sync: false);
    _adopt(held);
    if (message != null) {
      requestPairing(error: message);
    } else {
      notifyListeners();
    }
  }

  /// Leaving the app or the notification's Disconnect drops the link the app stands on: during a pairing attempt that is
  /// the PC kept for it, which the attempt gives way to.
  void _abandonAttempt() {
    final trial = _connection, held = _held;
    if (trial != null && held != null && trial.target.isPairing) _endAttempt(trial, held, null);
  }

  void requestPairing({String? error}) {
    _pairingRequested = true;
    _pairingError = error;
    notifyListeners();
  }

  void cancelPairing() {
    _pairingRequested = false;
    _pairingError = null;
    notifyListeners();
  }

  Future<void> forget(PairedPc pc) async {
    _pcs = _pcs.where((p) => p.pcId != pc.pcId).toList();
    // Kept for a pairing attempt: it goes now, and an attempt that fails then has no PC to go back to.
    if (_held?.target.pcId == pc.pcId) {
      _held!.dispose();
      _held = null;
      _syncBackground();
    }
    final saved = _save("Couldn't save on this phone. ${pc.name} will be back the next time the app starts.");
    if (_connection?.target.pcId == pc.pcId) {
      final next = _pcs.firstOrNull;
      // Straight to the next PC: the service carries on with it rather than stopping and starting at once.
      if (next != null) {
        _use(LinkTarget.paired(next));
      } else {
        _disposeConnection();
      }
      await _quietly(store.setLastUsed(next?.pcId));
    }
    await saved;
    notifyListeners();
  }

  /// Connects to [target]. [hold]: a pairing code is tried, and the working link it replaces is kept until it pairs.
  void _use(LinkTarget target, {bool hold = false}) {
    // The service is set for the new link once, rather than stopped for the old one and started again in the same turn.
    _disposeConnection(hold: hold && target.isPairing, sync: false);
    _adopt(connect(target, onPaired: _paired, onPcName: _renamed), start: true);
  }

  void _adopt(RemoteConnection connection, {bool start = false}) {
    _connection = connection;
    _playback = createPlayback?.call(connection)?..awayQuality = settings.awayQuality;
    _playback?.addListener(_playbackChanged);
    _sound = createSound?.call(connection, settings, background)?..addListener(_soundChanged);
    connection.addListener(_syncBackground);
    connection.addListener(_pairingChanged);
    connection.addListener(_lanLearned);
    if (start) connection.start();
    _syncBackground();
  }

  void _disposeConnection({bool hold = false, bool sync = true}) {
    final connection = _connection;
    connection?.removeListener(_syncBackground);
    connection?.removeListener(_pairingChanged);
    connection?.removeListener(_lanLearned);
    // Before the connection goes: it tells the PC to play its sound again.
    _sound?.removeListener(_soundChanged);
    _sound?.dispose();
    _sound = null;
    _playback?.removeListener(_playbackChanged);
    _playback?.dispose();
    _playback = null;
    _soundWasOn = _phoneWasPlaying = false;
    _connection = null;
    if (hold && connection != null && !connection.target.isPairing) {
      // Kept as it is, connected or trying, in case the code doesn't work.
      _held?.dispose();
      _held = connection;
    } else {
      connection?.dispose();
      if (!hold) {
        _attemptTimer?.cancel();
        _attemptTimer = null;
        _held?.dispose();
        _held = null;
      }
    }
    if (sync) _syncBackground();
  }

  // ---- the background service ----

  /// A stopped connection (the notification's Disconnect, or the app closed without the service) needs no service; it
  /// comes back with the connection when the app is opened again. While the phone plays the PC's sound the service runs
  /// even with the setting off: without it the sound would stop soon after the screen turns off.
  /// A connection halted by a failure only the user can fix (the phone was removed from the PC, say) needs none either:
  /// it tries nothing more until the app is opened. While a pairing code is tried, the PC in use keeps it.
  RemoteConnection? get _linkKept => _held ?? (_connection?.target.isPairing == false ? _connection : null);
  bool get _keepsLink =>
      background != null &&
      (settings.backgroundLink || (_sound?.on ?? false)) &&
      _linkKept != null &&
      _linkKept!.running &&
      !_linkKept!.halted;

  void _soundChanged() {
    // The PC's sound asked for while a video plays on the phone: the phone's video pauses, rather than both playing at
    // once or the PC's sound going straight back.
    final on = _sound?.on ?? false;
    if (on && !_soundWasOn && _phonePlays) unawaited(_playback!.player!.pause().catchError((Object _) {}));
    _soundWasOn = on;
    _syncBackground();
    // The sound kept the link up in the background with the setting off; once it stops, the link goes as it would have.
    if (!_foreground && !settings.backgroundLink && !(_sound?.on ?? false) && _backgroundTimer == null) paused();
  }

  bool _soundWasOn = false;
  bool _phoneWasPlaying = false;
  bool get _phonePlays => _playback?.player?.state.playing ?? false;

  // A video starting to play on the phone plays its own sound: the PC's goes back to the PC. Only a start counts: a
  // video merely open on the phone, paused or left over out of sight, took the PC's sound back a moment after every
  // try to have it.
  void _playbackChanged() {
    final plays = _phonePlays;
    final started = plays && !_phoneWasPlaying;
    _phoneWasPlaying = plays;
    if (started && (_sound?.on ?? false)) {
      unawaited(_sound!.turnOff(message: 'The sound went back to the PC while this phone plays a video.'));
    }
    // The media controls are the PC's only while the phone plays nothing itself.
    if ((_playback?.active ?? false) != _watching) {
      _watching = _playback?.active ?? false;
      _syncBackground();
    }
  }

  bool _watching = false;

  void _settingsChanged() {
    _playback?.awayQuality = settings.awayQuality;
    _syncBackground();
    // Turned off while the app isn't showing: let the link go, as it would have without the service.
    if (!settings.backgroundLink && !_foreground && !(_sound?.on ?? false)) paused();
    notifyListeners();
  }

  /// Starts, updates or stops the service to match the setting and the link.
  void _syncBackground() {
    final service = background;
    if (service == null) return;
    if (!_keepsLink) {
      // Also one Android started again by itself after it stopped the app, which this side never started; only once the
      // paired PCs are read, though, as a link to one of them may want it.
      if (service.running || service.mayBeRunning && _loaded) unawaited(service.stop());
      return;
    }
    // Android starts a foreground service only while the app is showing; one already running can be updated any time.
    if (!service.running && !_foreground) return;
    final connection = _linkKept!;
    final state = connection.state;
    final status = connection.status;
    final String text;
    bool? playing;
    NowPlaying? media;
    if (connection.tv.active) {
      text = 'TV remote · ${connection.tv.name}';
    } else if (status.isConnected) {
      final listening = _sound?.on ?? false;
      if (state != null && state.media && listening) {
        text = '${state.title.isEmpty ? 'Video' : state.title} · sound on this phone';
        if (state.canControl) playing = state.playing;
      } else if (state != null && state.media) {
        text = '${state.title.isEmpty ? 'Video' : state.title} · ${state.playing ? 'playing' : 'paused'} on the PC';
        if (state.canControl) playing = state.playing;
      } else {
        text = 'Connected. Nothing is playing on the PC.';
      }
      // A video the phone can control shows as Android's media controls: on the lock screen, with a timeline and play
      // buttons, and for headset buttons. Not while the phone plays a video of its own, whose buttons those then are.
      if (state != null && state.media && state.canControl && !(_playback?.active ?? false)) {
        media = NowPlaying(
          title: state.title.isEmpty ? 'Video' : state.title,
          detail: listening ? (state.detail.isEmpty ? 'Sound on this phone' : '${state.detail} · sound on this phone') : state.detail,
          playing: state.playing,
          positionMs: connection.currentPositionMs(),
          durationMs: state.durationMs,
          hasNext: state.hasNext,
          // The volume buttons set the PC's volume, unless its sound plays on this phone: then they are the phone's.
          volume: settings.volumeKeys && !listening ? state.volume : null,
        );
      }
    } else if (status.phase == LinkPhase.waitingForPc) {
      text = "Waiting for the PC to come online";
    } else {
      text = 'Reconnecting to the PC';
    }
    final first = !service.running;
    unawaited(service.show(BackgroundNotice(title: connection.pcName, text: text, playing: playing, media: media)).then((started) {
      if (started && first && !settings.askedNotifications) {
        unawaited(settings.markAskedNotifications());
        unawaited(service.askForNotifications());
      }
    }));
  }

  void tvTargetChanged() {
    _volumeWaiting = null;
    _volumeTimer?.cancel();
    _volumeTimer = null;
    _syncBackground();
    notifyListeners();
  }

  void _backgroundAction(String action, [int? value]) {
    if (_linkKept?.tv.active == true && action != 'disconnect') return;
    switch (action) {
      case 'toggle' || 'play' || 'pause' || 'next' || 'previous':
        // The PC the notification names: during a pairing attempt, the one kept for it.
        _linkKept?.command(action);
      case 'seek-by' || 'seek-to' when value != null:
        _linkKept?.command(action, value);
      case 'volume' when value != null:
        _setPcVolume(value);
      case 'disconnect':
        // Drops the link now and leaves the setting alone. The service stops as the connection does.
        _disconnectedHere = _foreground;
        _backgroundTimer?.cancel();
        _backgroundTimer = null;
        _abandonAttempt();
        // A connection halted by a failure says nothing when it stops, so look again once it has.
        unawaited(_connection?.stop().then((_) => _syncBackground()));
    }
  }

  // A volume button held down asks many times a second: the PC gets the first value at once, then the latest one
  // every 100 ms.
  int? _volumeWaiting;
  Timer? _volumeTimer;

  void _setPcVolume(int value) {
    final level = value.clamp(0, 100);
    if (_volumeTimer != null) {
      _volumeWaiting = level;
      return;
    }
    _linkKept?.command('volume', level);
    _volumeTimer = Timer(const Duration(milliseconds: 100), () {
      _volumeTimer = null;
      final waiting = _volumeWaiting;
      _volumeWaiting = null;
      if (waiting != null) _setPcVolume(waiting);
    });
  }

  void _paired(PairedPc pc) {
    // The code worked: the link to the PC used until now goes.
    _attemptTimer?.cancel();
    _attemptTimer = null;
    _held?.dispose();
    _held = null;
    _pcs = [..._pcs.where((p) => p.pcId != pc.pcId), pc];
    unawaited(_save("Paired with ${pc.name}, but this phone couldn't save it. The remote works until the app closes; then pair again."));
    unawaited(_quietly(store.setLastUsed(pc.pcId)));
    notifyListeners();
  }

  void _renamed(String pcId, String name) {
    final index = _pcs.indexWhere((p) => p.pcId == pcId);
    if (index < 0) return;
    _pcs = [..._pcs]..[index] = _pcs[index].withName(name);
    // The new name comes again on the next connection; a failed save here isn't worth a message.
    unawaited(_quietly(_write()));
    notifyListeners();
  }

  /// The PC said where it listens on its home network (PHONE-REMOTE.md, "On the home network"): kept with it, for when
  /// the room server can't introduce the two. A pairing session's comes with the paired PC instead.
  void _lanLearned() {
    final connection = _connection;
    final lan = connection?.learnedLan;
    if (connection == null || lan == null || connection.target.isPairing) return;
    final index = _pcs.indexWhere((p) => p.pcId == connection.target.pcId);
    if (index < 0 || _pcs[index].lan == lan) return;
    _pcs = [..._pcs]..[index] = _pcs[index].withLan(lan);
    // It comes again on the next connection; a failed save here isn't worth a message.
    unawaited(_quietly(_write()));
  }

  /// Writes the paired PCs. While the stored list couldn't be read, nothing is written: the list in memory then holds only
  /// what was paired since, and writing it would replace the PCs still on the phone.
  Future<void> _write() {
    if (!_loaded || _loadError != null) return Future.error(StateError('The paired PCs were not read'));
    return store.save(_pcs);
  }

  /// Saves the paired PCs, and reports [failure] if that fails.
  Future<void> _save(String failure) async {
    try {
      await _write();
    } catch (_) {
      notice.value = null;
      notice.value = failure;
    }
  }

  /// Which PC was used last only picks the one to open next time; losing it is harmless.
  static Future<void> _quietly(Future<void> future) => future.catchError((Object _) {});

  // ---- app lifecycle and network ----

  /// The app went to the background: the phone's video pauses. With the background service the link stays;
  /// without it, it stays a little while (a quick look at another app), then goes.
  void paused() {
    _foreground = false;
    unawaited(_playback?.background());
    _backgroundTimer?.cancel();
    _backgroundTimer = null;
    if (_keepsLink && (background?.running ?? false)) return;
    _backgroundTimer = Timer(const Duration(seconds: 30), () {
      _abandonAttempt();
      unawaited(_connection?.stop());
    });
  }

  void resumed() {
    final wasAway = !_foreground;
    _foreground = true;
    _backgroundTimer?.cancel();
    _backgroundTimer = null;
    // Disconnect pressed in the notification shade pulled down over the app: the shade closing is no return to the app,
    // and the link stays dropped until the app is left and opened again.
    if (!_disconnectedHere || wasAway) {
      _disconnectedHere = false;
      _connection?.resume();
    }
    unawaited(_playback?.foreground());
    _syncBackground();
  }

  void networkChanged() {
    _connection?.networkChanged();
    _held?.networkChanged();
  }

  @override
  void dispose() {
    _backgroundTimer?.cancel();
    _volumeTimer?.cancel();
    settings.removeListener(_settingsChanged);
    _disposeConnection();
    notice.dispose();
    super.dispose();
  }
}

/// Describes the path for the chooser.
String describePath(NetworkPath path) => switch (path) {
  NetworkPath.home => 'Connected on your home network',
  NetworkPath.away => 'Connected over the internet',
  NetworkPath.relayed => 'Connected over the internet, through the relay',
  NetworkPath.unknown => 'Connected',
};
