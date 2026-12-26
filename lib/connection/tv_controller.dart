import 'dart:async';

import 'package:flutter/foundation.dart';

import '../protocol/library.dart' show QueueRef;
import 'remote_link.dart';

typedef TvData = Map<String, dynamic>;

/// Per library connection. An expired session may never inherit a queued command.
class TvController extends ChangeNotifier {
  TvController(this.link);
  final RemoteLink link;
  // The position ticks every poll. Only refresh the library when a viewing
  // ends, pauses or changes title, so scrolling lists stay put during playback.
  final libraryChanges = ValueNotifier<int>(0);
  bool get supported => link.features.contains('tv-targets-v1');
  List<TvData> targets = [];
  String? selected;
  String? _name;
  String? error;
  bool _disposed = false;
  Timer? _timer;
  Future<void>? _loading;
  TvData? get target => targets.where((v) => v['id'] == selected).firstOrNull;
  bool get online => link.status.isConnected && target?['session'] is String;
  String get name => _name ?? 'TV';
  TvData get state => target?['state'] as TvData? ?? const {};
  // Playback state originates on a paired display. Ignore invalid packets before
  // widgets or sliders consume track indexes, loop modes and durations.
  static bool _validTarget(TvData value) {
    if (value['id'] is! String || value['name'] is! String) return false;
    final state = value['state'];
    if (state == null) return true;
    if (state is! TvData || state['title'] != null && state['title'] is! String) return false;
    if (state['loop'] != null && !const <int>[0, 1, 2].contains(state['loop'])) return false;
    for (final field in ['position', 'duration', 'audioId', 'subtitleId', 'loop']) {
      if (state[field] != null && state[field] is! int) return false;
    }
    for (final kind in ['audio', 'subtitle']) {
      final tracks = state[kind];
      if (tracks != null && (tracks is! List || tracks.any((v) => v is! TvData || v['id'] is! int || v['name'] is! String))) return false;
    }
    return true;
  }

  bool get active => selected != null;

  void choose(TvData? tv) {
    selected = tv?['id'] as String?;
    _name = tv?['name'] as String?;
    _timer?.cancel();
    if (active) _timer = Timer.periodic(const Duration(seconds: 2), (_) => refresh());
    notifyListeners();
  }

  Future<void> refresh() => _loading ??= _poll().whenComplete(() => _loading = null);

  Future<void> _poll() async {
    try {
      if (!link.status.isConnected) throw const RemoteRequestException('offline', 'PC disconnected');
      final result = await link.ask('tv-targets', {}, timeout: const Duration(seconds: 5), polled: true);
      if (_disposed) return;
      final before = state;
      targets = (result['targets'] as List).whereType<TvData>().where(_validTarget).toList();
      final after = state;
      if (before['id'] != null && (before['id'] != after['id'] || (before['playing'] == true && after['playing'] == false))) {
        libraryChanges.value++;
      }
      error = null;
    } catch (e) {
      targets = [];
      error = e.toString();
    }
    if (!_disposed) notifyListeners();
  }

  // Let the PC resolve normal resume from its latest saved progress. The
  // library card can predate an entire TV viewing. Handoff sends its own time.
  Future<void> playTitle(String id, {bool fromStart = false, QueueRef? queue}) => command('play', {
    'id': id,
    if (fromStart) 'positionMs': 0,
    if (queue != null) 'queue': {'id': queue.id, 'index': queue.index},
  });

  Future<void> command(String action, [Object? value]) async {
    final session = target?['session'];
    if (!online) throw RemoteRequestException('offline', error ?? 'Open BlackPearl on $name.');
    final response = await link.ask('tv-command', {
      'id': selected,
      'session': session,
      'action': action,
      'value': value,
    }, timeout: Duration(seconds: const {'play', 'audio', 'subtitle', 'next', 'previous'}.contains(action) ? 120 : 6));
    if (response['target'] != session || target?['session'] != session) {
      throw const RemoteRequestException('changed', 'TV session changed. Check the TV before trying again.');
    }
    unawaited(refresh());
  }

  static String? codeFrom(String input) {
    final uri = Uri.tryParse(input);
    final code = uri?.scheme == 'blackpearl' && uri?.host == 'tv' && uri?.queryParameters['v'] == '1'
        ? uri?.queryParameters['code']
        : input.replaceAll(RegExp(r'[\s-]'), '');
    return code != null && RegExp(r'^[A-Fa-f0-9]{32}$').hasMatch(code) ? code.toLowerCase() : null;
  }

  @override
  void dispose() {
    _disposed = true;
    libraryChanges.dispose();
    _timer?.cancel();
    super.dispose();
  }
}
