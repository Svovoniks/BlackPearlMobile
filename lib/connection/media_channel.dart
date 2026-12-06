import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:clock/clock.dart';

import '../diagnostics/link_reports.dart';

/// What a read returned: its bytes (shorter than asked at the end of the resource) and the whole resource's length.
class MediaReply {
  const MediaReply(this.bytes, this.resourceLength);
  final Uint8List bytes;
  final int resourceLength;
}

/// A read the PC refused (`read-error`), or one that couldn't finish.
class MediaReadException implements Exception {
  const MediaReadException(this.code, this.message);
  final String code;
  final String message;

  /// Not ready yet, as a piece still converting: ask again shortly.
  bool get busy => code == 'busy';
  @override
  String toString() => 'MediaReadException($code): $message';
}

/// One read in progress; [cancel] tells the PC to stop sending it.
class MediaRead {
  MediaRead._(this._reader, this._id, this._resource, this._offset, this._count);
  final MediaReader _reader;
  // A read sent again on another media link, after its own closed, goes under a new id: a late frame of the old one
  // can't land in it.
  int _id;
  int get id => _id;
  final String _resource;
  final int _offset, _count;
  _Lane? _lane;
  // What of it its channel still owes ([_Lane.owed]).
  int _owed = 0;
  final Completer<MediaReply> _done = Completer();
  Uint8List? _bytes;
  int _received = 0;
  bool _sent = false;
  DateTime? _sentAt;
  // Fails it when no frame has arrived for a while ([MediaReader._arm]).
  Timer? _timer;

  Future<MediaReply> get future => _done.future;
  void cancel() => _reader._cancel(this);
}

// A `media-v1` channel reads go out on: the link's own, or a media link's.
class _Lane {
  _Lane(this.send);
  final void Function(String text) send;
  int active = 0;

  // The bytes asked for on it that aren't here yet.
  int owed = 0;

  // How many bytes a second it carried lately, and when that was last measured; 0 while not known. Measured from one
  // frame of a reply to the next, so the wait for a reply's first frame, which can be the PC's, isn't in it.
  double rate = 0;
  DateTime? ratedAt, lastFrame;
  int sampleBytes = 0, sampleMicros = 0;

  void carried(int offset, int data, DateTime now) {
    final last = lastFrame;
    lastFrame = now;
    if (offset <= 0 || last == null) return;
    sampleBytes += data;
    sampleMicros += now.difference(last).inMicroseconds;
    if (sampleMicros < 500000) return;
    final sample = sampleBytes * 1e6 / sampleMicros;
    rate = rate == 0 ? sample : rate * 0.6 + sample * 0.4;
    ratedAt = now;
    sampleBytes = sampleMicros = 0;
  }
}

/// The phone's side of the `media-v1` channel (PHONE-REMOTE.md): reads go out as text, replies come back as binary
/// frames with a 24-byte header. At most [window] reads are in flight; others wait their turn, so the PC never queues
/// more than it would answer.
class MediaReader {
  MediaReader({required this.send, this.window = 8, this.timeout = const Duration(seconds: 30)}) : _main = _Lane(send);

  /// Sends a text message on the media channel.
  final void Function(String text) send;
  final int window;
  final Duration timeout;

  static const int maxRead = 262144;
  static const int headerBytes = 24;

  final Map<int, MediaRead> _active = {};
  // Reads waiting for a place: on any channel reads go out on, and on the link's own channel.
  final Queue<MediaRead> _waiting = Queue();
  final Queue<MediaRead> _waitingOnLink = Queue();

  // The link's own media channel, and media links (PHONE-REMOTE.md, "Media links") by their number. While there are
  // media links, new reads go on them, each to the one that would have it here soonest ([_freeLane]), and the link's
  // own connection carries no video to hold up its commands and answers. Each channel has [window] reads in flight at
  // most.
  final _Lane _main;
  final Map<Object, _Lane> _lanes = {};

  /// How many channels reads go out on.
  int get lanes => _lanes.isEmpty ? 1 : _lanes.length;

  /// How many media links are open: 0 while reads go out on the link's own channel.
  int get mediaLinks => _lanes.length;

  /// A media link's channel is open: new reads may go out on it as well.
  void addLane(Object key, void Function(String text) send) {
    if (_closed) return;
    _lanes[key] = _Lane(send);
    _pump();
  }

  /// A media link closed: its reads go out again, on the channels left, ahead of those still waiting.
  void removeLane(Object key) {
    final lane = _lanes.remove(key);
    if (lane == null) return;
    final orphaned = _active.values.where((read) => identical(read._lane, lane)).toList()..sort((a, b) => b.id.compareTo(a.id));
    for (final read in orphaned) {
      _active.remove(read.id);
      _settle(read);
      read._lane = null;
      read._owed = 0;
      read._received = 0;
      read._sent = false;
      read._sentAt = null;
      _next = (_next + 1) & 0x7fffffff;
      read._id = _next;
      _waiting.addFirst(read);
    }
    _idleIfDone();
    _pump();
  }

  // How long a media link's measured speed is believed: one that carried nothing since is tried again as the fastest.
  static const _rateBelieved = Duration(seconds: 15);

  // The channel a read of [count] bytes goes out on: the one that would have it here soonest, going by what each owes
  // and how fast it carried lately. Media links over the same route differ several times in speed, and the PC answers
  // each one's reads in order: dealt out evenly, the slowest held several reads, and the player, which gets the video
  // in order, waited for those while the others had long delivered what came after. While no speed is known, the
  // channel with the fewest reads in flight.
  _Lane? _freeLane(int count) {
    final lanes = _lanes.isEmpty ? [_main] : _lanes.values;
    final now = clock.now();
    double known(_Lane lane) => lane.rate > 0 && now.difference(lane.ratedAt!) < _rateBelieved ? lane.rate : 0;
    var fastest = 0.0;
    for (final lane in lanes) {
      if (known(lane) > fastest) fastest = known(lane);
    }
    _Lane? best;
    var bestWait = double.infinity;
    for (final lane in lanes) {
      if (lane.active >= window) continue;
      final rate = known(lane) > 0 ? known(lane) : fastest;
      final wait = rate > 0 ? (lane.owed + count) / rate : lane.active.toDouble();
      if (wait < bestWait) {
        best = lane;
        bestWait = wait;
      }
    }
    return best;
  }

  MediaRead? _release(int id) {
    final read = _active.remove(id);
    if (read?._lane case final lane?) {
      lane.active--;
      lane.owed -= read!._owed;
      read._owed = 0;
    }
    return read;
  }
  int _next = 0;
  bool _closed = false;
  String _closedReason = 'The connection to the PC closed.';

  bool get closed => _closed;

  // What the channel did since [takeUse] last asked (PHONE-REMOTE.md, "Measuring the link"): bytes that arrived, reads
  // finished, how long any read was in flight, and how long a read with none ahead of it waited for its first frame.
  DateTime? _busySince;
  Duration _busy = Duration.zero;
  int _usedBytes = 0, _usedReads = 0;
  final List<double> _firstBytes = [];

  /// What the channel did since the last call, for the link's report.
  MediaUse takeUse() {
    final now = clock.now();
    final since = _busySince;
    final use = MediaUse(
      bytes: _usedBytes,
      reads: _usedReads,
      busy: _busy + (since == null ? Duration.zero : now.difference(since)),
      firstBytes: List.of(_firstBytes),
    );
    if (since != null) _busySince = now;
    _busy = Duration.zero;
    _usedBytes = _usedReads = 0;
    _firstBytes.clear();
    return use;
  }

  void _idleIfDone() {
    final since = _busySince;
    if (_active.isNotEmpty || since == null) return;
    _busy += clock.now().difference(since);
    _busySince = null;
  }

  /// Reads [count] bytes of [resource] from [offset]. [onLink]: on the link's own channel, also while media links are
  /// open and other reads go out on them. For a small read whose answer may wait on the PC, as the length of a piece it
  /// is still converting does: the PC answers each channel's reads in order, so on a media link the video asked for
  /// after it would wait as long.
  MediaRead read(String resource, int offset, int count, {bool onLink = false}) {
    if (count < 1 || count > maxRead || offset < 0) throw ArgumentError('Invalid read');
    _next = (_next + 1) & 0x7fffffff;
    final read = MediaRead._(this, _next, resource, offset, count);
    if (_closed) {
      read._done.completeError(MediaReadException('closed', _closedReason));
      return read;
    }
    (onLink ? _waitingOnLink : _waiting).add(read);
    _pump();
    return read;
  }

  void _pump() {
    while (!_closed && _waitingOnLink.isNotEmpty && _main.active < window) {
      _send(_waitingOnLink.removeFirst(), _main);
    }
    while (!_closed && _waiting.isNotEmpty) {
      final lane = _freeLane(_waiting.first._count);
      if (lane == null) break;
      _send(_waiting.removeFirst(), lane);
    }
  }

  void _send(MediaRead read, _Lane lane) {
    if (read._done.isCompleted) return;
    if (_active.isEmpty) _busySince ??= clock.now();
    // Only a read with none ahead of it on its channel is timed to its first frame: the PC answers each channel's reads
    // in order, so a later one also waits for the replies before it.
    read._sentAt = lane.active == 0 ? clock.now() : null;
    _active[read.id] = read;
    read._lane = lane;
    lane.active++;
    read._owed = read._count;
    lane.owed += read._count;
    read._sent = true;
    try {
      lane.send(jsonEncode({'type': 'read', 'id': read.id, 'resource': read._resource, 'offset': read._offset, 'count': read._count}));
    } catch (_) {
      _finish(read, error: const MediaReadException('closed', 'The connection to the PC closed.'));
      return;
    }
    _arm(read);
  }

  // The PC answers in order, so on a slow link a read waits behind the ones before it. It times out only when no
  // frame at all has arrived for [timeout].
  DateTime _lastFrame = DateTime.now();
  void _arm(MediaRead read) {
    read._timer?.cancel();
    read._timer = Timer(timeout, () {
      if (!identical(_active[read.id], read)) return;
      if (DateTime.now().difference(_lastFrame) < timeout) {
        _arm(read);
        return;
      }
      _abort(read, const MediaReadException('timeout', "The PC didn't send the video in time."));
    });
  }

  void _cancel(MediaRead read) {
    // Nobody waits for a canceled read; keep its error from reaching the zone.
    read._done.future.ignore();
    _abort(read, const MediaReadException('canceled', 'Canceled'));
  }

  // A read that ended lets go of its timer, which would keep it, and of its reply's bytes: at a few megabits a second
  // the timers of the last half minute held tens of megabytes of replies already handed on.
  void _settle(MediaRead read) {
    read._timer?.cancel();
    read._timer = null;
    read._bytes = null;
  }

  void _abort(MediaRead read, MediaReadException error) {
    if (read._done.isCompleted) return;
    _settle(read);
    _waiting.removeWhere((waiting) => identical(waiting, read));
    _waitingOnLink.removeWhere((waiting) => identical(waiting, read));
    if (identical(_active[read.id], read)) {
      final lane = read._lane;
      _release(read.id);
      _idleIfDone();
      if (read._sent && !_closed && lane != null) {
        try {
          lane.send(jsonEncode({'type': 'cancel', 'id': read.id}));
        } catch (_) {}
      }
    }
    read._done.completeError(error);
    _pump();
  }

  void _finish(MediaRead read, {MediaReply? reply, MediaReadException? error}) {
    _settle(read);
    if (identical(_active[read.id], read)) _release(read.id);
    if (reply != null) _usedReads++;
    _idleIfDone();
    if (!read._done.isCompleted) {
      if (reply != null) {
        read._done.complete(reply);
      } else {
        read._done.completeError(error ?? const MediaReadException('failed', 'The read failed.'));
      }
    }
    _pump();
  }

  /// A binary frame from the PC.
  void onBinary(Uint8List frame) {
    if (frame.length < headerBytes) return;
    _lastFrame = DateTime.now();
    final header = ByteData.sublistView(frame, 0, headerBytes);
    final id = header.getUint32(0, Endian.little);
    final read = _active[id];
    if (read == null) return;
    final offset = header.getInt32(4, Endian.little);
    final total = header.getInt32(8, Endian.little);
    final resourceLength = header.getInt64(16, Endian.little);
    final data = frame.length - headerBytes;
    if (total < 0 || offset < 0 || offset + data > total) {
      _finish(read, error: const MediaReadException('invalid', 'The PC sent a broken frame.'));
      return;
    }
    final bytes = read._bytes ??= Uint8List(total);
    if (bytes.length != total) {
      _finish(read, error: const MediaReadException('invalid', 'The PC sent a broken frame.'));
      return;
    }
    bytes.setRange(offset, offset + data, frame, headerBytes);
    final sentAt = read._sentAt;
    if (read._received == 0 && sentAt != null && _firstBytes.length < 4096) {
      _firstBytes.add(clock.now().difference(sentAt).inMicroseconds / 1000);
    }
    read._received += data;
    if (read._lane case final lane?) {
      final paid = data < read._owed ? data : read._owed;
      read._owed -= paid;
      lane.owed -= paid;
      lane.carried(offset, data, clock.now());
    }
    _usedBytes += data;
    if (read._received >= total) _finish(read, reply: MediaReply(bytes, resourceLength));
  }

  /// A text message on the media channel: `read-error`.
  void onText(String text) {
    try {
      final message = jsonDecode(text);
      if (message is! Map || message['type'] != 'read-error' || message['id'] is! num) return;
      final read = _active[(message['id'] as num).toInt()];
      if (read == null) return;
      final code = message['code'] is String ? message['code'] as String : 'failed';
      final why = message['message'] is String ? message['message'] as String : "The PC couldn't send that.";
      _finish(read, error: MediaReadException(code, why));
    } on FormatException {
      return;
    }
  }

  /// The channel is gone: every read fails.
  void close([String reason = 'The connection to the PC closed.']) {
    if (_closed) return;
    _closed = true;
    _closedReason = reason;
    final all = [..._active.values, ..._waiting, ..._waitingOnLink];
    _active.clear();
    _lanes.clear();
    _idleIfDone();
    _waiting.clear();
    _waitingOnLink.clear();
    for (final read in all) {
      _settle(read);
      if (!read._done.isCompleted) read._done.completeError(MediaReadException('closed', reason));
    }
  }
}
