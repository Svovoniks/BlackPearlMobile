import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show WidgetsFlutterBinding;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:sentry_flutter/sentry_flutter.dart';

import '../connection/remote_link.dart' show RemoteRequestException;
import '../storage/app_settings.dart';
import 'link_reports.dart';
import 'report_text.dart';
import 'trail.dart';

/// Errors, crashes, how long startup and opening videos take, how fast the link to the PC is, and sessions that count
/// how many people use the app, sent to BlackPearl's developer through Sentry unless Settings › Send crash reports is off. Nothing names the user: file paths, titles, network and web addresses, names
/// and ids are removed first, and there are no screenshots or replays. The only breadcrumbs are the app's own notes
/// ([Trail]), and only while Settings › Send the app's log is on as well.
///
/// A build without `--dart-define=SENTRY_DSN=…` (a local build, the tests) sends nothing and doesn't start Sentry.
abstract final class CrashReports {
  static const dsn = String.fromEnvironment('SENTRY_DSN');
  static const environment = String.fromEnvironment('SENTRY_ENVIRONMENT', defaultValue: 'production');

  /// Whether this build has somewhere to send reports.
  static bool get configured => dsn.isNotEmpty;

  static AppSettings? _settings;
  static bool _running = false;
  static String? _version;
  // Turning the setting off and on again quickly: each change waits for the one before.
  static Future<void> _switching = Future.value();

  /// The first thing in `main`: Flutter's binding, with Sentry's timing of frames and of startup where this build sends
  /// reports.
  static void ensureBinding() {
    if (configured) {
      SentryWidgetsFlutterBinding.ensureInitialized();
    } else {
      WidgetsFlutterBinding.ensureInitialized();
    }
  }

  /// Starts Sentry, unless this build has no DSN or the user turned crash reports off, and from then on follows the
  /// setting: off closes Sentry (on Android its native side too), on starts it again. Call it once [settings] is loaded
  /// and before `runApp`, so startup is measured and nothing is sent when the setting is off.
  static Future<void> start(AppSettings settings) async {
    if (!configured) return;
    follow(settings);
    if (_running) await _init();
  }

  /// Follows [settings] from now on: which reports go, and whether the app's notes are kept ([Trail.enabled]).
  @visibleForTesting
  static void follow(AppSettings settings) {
    _settings?.removeListener(_settingChanged);
    _settings = settings;
    settings.addListener(_settingChanged);
    _running = settings.crashReports;
    Trail.enabled = _logging;
  }

  static void _settingChanged() {
    final logging = _logging;
    if (Trail.enabled && !logging) {
      // The notes kept so far go too, and the native side's copy of them.
      _switching = _switching.then((_) => Sentry.configureScope((scope) => scope.clearBreadcrumbs())).catchError((Object _) {});
    }
    Trail.enabled = logging;
    final wanted = _settings?.crashReports ?? false;
    if (wanted == _running) return;
    _running = wanted;
    _switching = _switching.then((_) => wanted ? _init() : Sentry.close()).catchError((Object _) {});
  }

  static Future<void> _init() async {
    final version = _version ??= await _appVersion();
    await SentryFlutter.init((options) => configure(options, version: version));
  }

  static Future<String> _appVersion() async {
    try {
      return (await PackageInfo.fromPlatform()).version;
    } catch (_) {
      return '0.0.0';
    }
  }

  @visibleForTesting
  static void configure(SentryFlutterOptions options, {required String version}) {
    options
      ..dsn = dsn
      ..environment = environment
      // PackageInfo's version is pubspec's without the build number.
      ..release = 'blackpearl-mobile@$version'
      ..tracesSampleRate = environment == 'production' ? 0.1 : 1.0
      // Every report on the link to the PC, which are few (see [LinkReports]); others at the rate above.
      ..tracesSampler = ((context) => const {LinkReports.connectName, LinkReports.linkName}.contains(context.transactionContext.name) ? 1.0 : null)
      // Whole transactions rather than streamed spans, so beforeSendTransaction sees them.
      ..traceLifecycle = SentryTraceLifecycle.static
      ..sendDefaultPii = false
      // The app's own notes (the last this many); Sentry's automatic ones stay off, and beforeBreadcrumb drops any other.
      ..maxBreadcrumbs = 100
      ..enableAutoNativeBreadcrumbs = false
      ..enableUserInteractionBreadcrumbs = false
      ..enablePrintBreadcrumbs = false
      // Its transactions are named after widget keys, which can hold titles.
      ..enableUserInteractionTracing = false
      // Sessions count the people using the app: how many use it each day and on which version. Sentry's Android SDK
      // tracks them, under the random id it keeps for this installation (LinkEngine.kt); errors from Dart still go
      // without it (scrubEvent).
      ..enableAutoSessionTracking = true
      ..attachScreenshot = false
      ..attachViewHierarchy = false
      ..beforeBreadcrumb = ((crumb, _) => crumb != null && Trail.keeps(crumb) ? crumb : null)
      ..beforeSend = ((event, _) => _sending ? scrubEvent(event) : null)
      ..beforeSendTransaction = ((transaction, _) => _sending ? scrubTransaction(transaction) : null)
      ..beforeSendLog = ((_, _) => null)
      ..beforeSendMetric = ((_, _) => null);
    options.replay
      ..sessionSampleRate = 0
      ..onErrorSampleRate = 0;
  }

  static const _deviceKeysLeftOut = {
    'name',
    'id',
    'boot_time',
    'memory_size',
    'free_memory',
    'usable_memory',
    'storage_size',
    'free_storage',
    'external_storage_size',
    'external_free_storage',
  };

  // Off in Settings: nothing more goes, even before Sentry has closed.
  static bool get _sending => _settings?.crashReports ?? true;

  // Both switches on: the app's notes go with reports.
  static bool get _logging => _sending && (_settings?.appLog ?? true);

  /// Takes what could name the user or their library out of an error before it is sent.
  @visibleForTesting
  static SentryEvent scrubEvent(SentryEvent event) {
    event
      ..user = null
      ..serverName = null
      // Only the app's own notes, scrubbed again, while the log is on.
      ..breadcrumbs = _logging ? Trail.scrubbed(event.breadcrumbs) : null
      ..request = null
      ..transaction = ReportText.scrubOrNull(event.transaction)
      ..culprit = ReportText.scrubOrNull(event.culprit);
    // The device's name, and the id Sentry's Android SDK gives the installation (which Dart keeps among unknown keys).
    // Also when it last started and its exact memory and storage: together they tell one phone's reports apart.
    final device = event.contexts.device;
    if (device != null) {
      event.contexts.device = SentryDevice.fromJson(device.toJson()..removeWhere((key, _) => _deviceKeysLeftOut.contains(key)));
    }
    final message = event.message;
    if (message != null) {
      message
        ..formatted = ReportText.scrub(message.formatted)
        ..template = ReportText.scrubOrNull(message.template)
        ..params = message.params?.map((p) => p is String ? ReportText.scrub(p) : p).toList();
    }
    for (final exception in event.exceptions ?? const <SentryException>[]) {
      exception.value = ReportText.scrubOrNull(switch (exception.throwable) {
        // The PC's own words, which can name a title or whoever plays the video: only what kind of refusal it was.
        RemoteRequestException(:final code) => 'The PC refused the request: $code',
        // Its message quotes the text it couldn't read, which can be a message from the PC: only the first line stays.
        FormatException() => exception.value?.split('\n').first,
        _ => exception.value,
      });
      _scrubFrames(exception.stackTrace);
    }
    for (final thread in event.threads ?? const <SentryThread>[]) {
      _scrubFrames(thread.stacktrace);
    }
    // Flutter's own errors: where it was thrown stays, scrubbed; the widget descriptions after it can quote text on screen.
    final details = event.contexts['flutter_error_details'];
    if (details is Map) {
      event.contexts['flutter_error_details'] = {if (details['context'] case final String context) 'context': ReportText.scrub(context)};
    }
    return event;
  }

  /// The same for a transaction (app start, opening a video), and its spans' descriptions. A timing carries no notes:
  /// they help with errors, not with how long something took.
  @visibleForTesting
  static SentryTransaction scrubTransaction(SentryTransaction transaction) {
    scrubEvent(transaction);
    transaction.breadcrumbs = null;
    for (final span in transaction.spans) {
      span.context.description = ReportText.scrubOrNull(span.context.description);
    }
    return transaction;
  }

  static void _scrubFrames(SentryStackTrace? stackTrace) {
    // A debug build's frames name files on the developer's PC; a release build's are package: URIs.
    for (final frame in stackTrace?.frames ?? const <SentryStackFrame>[]) {
      frame
        ..absPath = ReportText.scrubOrNull(frame.absPath)
        ..fileName = ReportText.scrubOrNull(frame.fileName);
    }
  }
}

/// How long a video takes to open on the phone: from the request to play it until the player shows it (`ok`), it
/// fails (`internal_error`), something else replaces it or it opens paused (`cancelled`), or nothing happens for two minutes
/// (`deadline_exceeded`). It carries how it was opened, never what.
///
/// Its steps are timed one after the other ([stage]), each until the next begins or the opening ends: `ask` (until the
/// PC answers), `open` and, when the video output is made at the picture's size first, `size` (until libmpv has the
/// address), `load` (until libmpv has read what the file holds) and `show` (until it says where it is, with its first
/// picture).
class PlaybackOpenTrace {
  PlaybackOpenTrace._(this._span) {
    if (_span != null) {
      _deadline = Timer(const Duration(minutes: 2), () => _finish(const SpanStatus.deadlineExceeded(), 'still not showing after two minutes'));
    }
  }

  /// [kind]: `video` (a new one), `episode` (another in the same player), `quality` (another stream of the video on
  /// screen) or `recovery`; [network]: `home`, `away` or `relayed`.
  factory PlaybackOpenTrace.start({required String kind, required String network}) {
    Trail.note('playback', 'opening', {'kind': kind, 'network': network});
    debugLog?.call('opening $kind $network');
    if (!Sentry.isEnabled) return PlaybackOpenTrace._(null);
    final span = Sentry.startTransaction('playback.open', 'playback', bindToScope: false)
      ..setTag('playback.kind', kind)
      ..setTag('network', network);
    return PlaybackOpenTrace._(span);
  }

  ISentrySpan? _span;
  ISentrySpan? _stage;
  Timer? _deadline;
  bool _ended = false;
  final Stopwatch _clock = Stopwatch()..start();

  /// Debug builds: each step of each opening as it begins, and how it ended, with the milliseconds since it was asked for.
  static void Function(String line)? debugLog;

  /// The step the opening is at from now on.
  void stage(String name) {
    if (_ended) return;
    debugLog?.call('$name ${_clock.elapsedMilliseconds}');
    final span = _span;
    if (span == null) return;
    _endStage(const SpanStatus.ok());
    _stage = span.startChild('playback.open.stage', description: name);
  }

  void _endStage(SpanStatus status) {
    final stage = _stage;
    _stage = null;
    if (stage != null) unawaited(stage.finish(status: status).catchError((Object _) {}));
  }

  /// [bytes]: how much of the video the player read before it showed it.
  void opened({int? bytes}) {
    if (bytes != null && !_ended) _span?.setMeasurement('bytes', bytes, unit: InformationSentryMeasurementUnit.byte);
    _finish(const SpanStatus.ok(), 'showing', bytes: bytes);
  }

  void failed() => _finish(const SpanStatus.internalError(), 'failed to open');
  void cancelled() => _finish(const SpanStatus.cancelled(), 'opening stopped');

  void _finish(SpanStatus status, String outcome, {int? bytes}) {
    _deadline?.cancel();
    if (!_ended) {
      _ended = true;
      Trail.note('playback', outcome);
      debugLog?.call('$outcome ${_clock.elapsedMilliseconds}${bytes == null ? '' : ' after $bytes bytes'}');
    }
    // The step under way when an opening failed or stopped carries how it ended.
    _endStage(status);
    final span = _span;
    if (span == null) return;
    _span = null;
    unawaited(span.finish(status: status).catchError((Object _) {}));
  }
}
