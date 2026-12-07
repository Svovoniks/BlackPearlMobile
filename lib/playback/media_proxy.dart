import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../connection/media_channel.dart';
import '../protocol/library.dart';
import 'file_index.dart';

/// Serves the video the phone is watching to its player on `http://127.0.0.1:<port>/`, reading the bytes from the PC
/// over the media channel. The player asks for byte ranges as it would of any web server; the proxy keeps a few reads
/// ahead in flight so the link stays busy.
///
/// A file is read in blocks that are kept for a while, its start and its index ahead of the player, so that opening
/// it takes as few round trips to the PC as it can (see "A file's blocks" below).
///
/// A conversion's pieces are read whole, the ones after the piece the player asked for ahead of it ([readAhead]): the
/// player asks for one piece at a time, and away from home every question takes a round trip that can last a second,
/// so reading only what it asked for left the link idle most of the time.
///
/// A link that drops mid-video is waited for: [reader] gives the current connection's reader, and a read that fails
/// because the link closed is tried again on the next one.
class MediaProxy {
  MediaProxy({
    required this.reader,
    this.chunk = 262144,
    this.ahead = 6,
    this.linkChunk = 65536,
    this.linkAhead = 4,
    this.reconnectWait = const Duration(seconds: 45),
    this.onLost,
    this.beforeRead,
    this.pieceBudget = 32 << 20,
    this.readAhead = 4,
    this.blockSize = 65536,
    this.startAhead = 2,
    this.headBytes = 1 << 20,
    this.fileBudget = 24 << 20,
    this.leftBehind = const Duration(milliseconds: 400),
  });

  final MediaReader? Function() reader;

  /// The PC no longer has the stream (it was restarted, or waited for the phone longer than it keeps one), or the link
  /// stayed down past [reconnectWait]. The player itself would only wait; whoever plays asks for the stream again.
  final void Function(StreamInfo stream)? onLost;

  /// Waited for before each read is sent: while the phone waits for an answer from the PC, new reads hold back so the
  /// answer isn't queued behind more video.
  final Future<void> Function()? beforeRead;
  final int chunk;
  final int ahead;

  /// Over media links (PHONE-REMOTE.md, "Media links"), away from home: how long a read is at most, and how many are in
  /// flight for each media link. The PC answers each link's reads in order and the player gets the video in order, so
  /// with long reads it waited for the slowest link's whole read each time, and all that was in flight (2 MiB, several
  /// seconds of a slow route) still arrived after a seek, ahead of what the player then asked for. Short reads, and more
  /// of them, keep each link as busy with half as much on its way.
  final int linkChunk;
  final int linkAhead;

  // How long a read is, and how many are kept in flight, so that every channel reads go out on is busy.
  int get _links => reader()?.mediaLinks ?? 0;
  int get _chunk => _links > 0 ? min(chunk, linkChunk) : chunk;
  int get _ahead => _links > 0 ? _links * linkAhead : ahead;
  final Duration reconnectWait;

  /// How many bytes of a conversion's pieces are kept whole ([prefetch], pieces read ahead of the player and pieces it
  /// read), most recent first.
  final int pieceBudget;

  /// How many pieces of a conversion past the one the player asked for last are read ahead of it; 0 reads none.
  final int readAhead;

  /// A file is read in blocks of this many bytes at most (no longer than a read), which are kept as they are read.
  final int blockSize;

  /// How many blocks a request for a file has in flight at first; one more for each block the player takes.
  final int startAhead;

  /// How much of a file's start is read when it opens, before the player asks; 0 reads nothing ahead of the player,
  /// the file's index included.
  final int headBytes;

  /// How many bytes of files' blocks are kept, most recent first.
  final int fileBudget;

  /// How long the reads a request for a file left behind go on for before they are let go.
  final Duration leftBehind;

  HttpServer? _server;
  final Map<String, StreamInfo> _streams = {};

  // What is here of each file the player reads, by address token.
  final Map<String, _FileStore> _files = {};
  int _fileBytes = 0;

  // Whole pieces by resource (`stream/<id>/<piece>`), the least recently used first; and the ones being read whole.
  final LinkedHashMap<String, Uint8List> _pieces = LinkedHashMap();
  int _pieceBytes = 0;
  final Map<String, _PieceRead> _reading = {};

  // By conversion (its stream id): the piece its player asked for last, which the pieces read ahead follow, and the
  // length of the piece learned last, which says how much of the next one to ask for before its own length is known.
  final Map<String, int> _playerAt = {};
  final Map<String, int> _lastLength = {};

  // By address token: the piece a player about to open the conversion starts at ([startingAt]), until it asks for a
  // piece past the first two, which libmpv reads wherever it opens.
  final Map<String, int> _startsAt = {};

  // Streams (by address token) the PC said it no longer has: the player asking again, as libmpv does for a piece many
  // times a second, is answered here rather than over the link.
  final Set<String> _gone = {};
  final Random _random = Random.secure();

  /// Bytes the proxy has handed to the player, and when, for the link's measured speed.
  int servedBytes = 0;

  /// Debug builds: each of the player's requests for a file, when its first bytes went to the player and how it ended.
  static void Function(String line)? debugLog;

  Future<void> start() async {
    if (_server != null) return;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server = server;
    server.listen(_handle, onError: (_) {});
  }

  /// The address the player opens for [stream]. [fromStart]: the video starts at its beginning, so what follows the
  /// file's header is what plays first, and four times as much of the file's start is read ahead of the player.
  Future<Uri> open(StreamInfo stream, {bool fromStart = false}) async {
    await start();
    final token = List.generate(16, (_) => _random.nextInt(16).toRadixString(16)).join();
    _streams[token] = stream;
    // A file's start is on its way before the player asks for it: the player is still being set up.
    if (!stream.hls && stream.resource != null && headBytes > 0 && stream.length > 0 && reader() != null) {
      final store = _fileStore(token, stream);
      // Its first blocks only: the rest follows once the first one is here and has said where the index is
      // ([_readIndex]). The PC answers in the order it was asked, and the index is what the player needs next.
      store.head = headBytes * (fromStart ? 4 : 1);
      store.jumps = !fromStart;
      _readAhead(store, 0, min(1, (min(store.head, stream.length) - 1) ~/ store.block), kept: true, rampUp: true);
    }
    final base = 'http://127.0.0.1:${_server!.port}/v/$token';
    return Uri.parse(stream.hls ? '$base/index.m3u8' : '$base/video${_safeExtension(stream.extension)}');
  }

  /// Forgets a stream the player no longer plays, and the pieces kept of it.
  void close(Uri address) {
    final parts = address.pathSegments;
    if (parts.length >= 2) {
      _gone.remove(parts[1]);
      _startsAt.remove(parts[1]);
      final file = _files.remove(parts[1]);
      if (file != null) _closeFile(file);
    }
    final stream = parts.length >= 2 ? _streams.remove(parts[1]) : null;
    if (stream == null || !stream.hls || _streams.values.any((other) => other.streamId == stream.streamId)) return;
    final prefix = 'stream/${stream.streamId}/';
    for (final resource in _pieces.keys.where((key) => key.startsWith(prefix)).toList()) {
      _pieceBytes -= _pieces.remove(resource)!.length;
    }
    for (final read in _reading.values.where((read) => read.resource.startsWith(prefix)).toList()) {
      _drop(read);
    }
    _playerAt.remove(stream.streamId);
    _lastLength.remove(stream.streamId);
    _pump();
  }

  /// Reads piece [index] of the conversion the player opens at [address] whole, ahead of the player, so the player gets
  /// it at once when it asks. True once it is here; false when it couldn't be read (the PC no longer has the stream, the
  /// link is down, or the address was closed meanwhile). Asked again while it is read, it waits for the same read.
  Future<bool> prefetch(Uri address, int index) async {
    final parts = address.pathSegments;
    final token = parts.length >= 2 ? parts[1] : '';
    final stream = _streams[token];
    if (stream == null || !stream.hls || index < 0 || index >= stream.segments) return false;
    final resource = _pieceResource(stream, index);
    if (_pieces.containsKey(resource)) return true;
    // Without a link it gives up at once rather than waiting for one: the player reads it itself then.
    if (!_reading.containsKey(resource) && reader() == null) return false;
    final read = _pieceRead(token, stream, index)..asked = true;
    _pump();
    return await read.done.future != null;
  }

  /// The player is about to open the conversion at [address] at [positionMs]: its first pieces are read at once, without
  /// waiting for the player to ask. libmpv reads the first two pieces wherever it opens, and then the one it starts at;
  /// read one after the other, each took a round trip to the PC before its first byte.
  void startingAt(Uri address, int positionMs) {
    final parts = address.pathSegments;
    final token = parts.length >= 2 ? parts[1] : '';
    final stream = _streams[token];
    if (stream == null || !stream.hls || stream.segments < 1 || reader() == null) return;
    final piece = stream.segmentMs <= 0 ? 0 : (positionMs ~/ stream.segmentMs).clamp(0, stream.segments - 1);
    if (piece < 2) {
      _startsAt.remove(token);
      _follow(token, stream, 0, first: true);
    } else {
      _startsAt[token] = piece;
      _learn(token, stream);
    }
    _pump();
  }

  /// Whether piece [index] of the conversion at [address] is here whole.
  bool hasPiece(Uri address, int index) {
    final parts = address.pathSegments;
    final stream = parts.length >= 2 ? _streams[parts[1]] : null;
    return stream != null && stream.hls && _pieces.containsKey(_pieceResource(stream, index));
  }

  static String _pieceResource(StreamInfo stream, int index) => 'stream/${stream.streamId}/$index';

  // ---- Whole pieces of a conversion ----
  //
  // [_ahead] reads are in flight at most, over all the pieces being read: for the piece the player waits for first,
  // then those [prefetch] asked for, then the ones read ahead of the player, each in the order of the video.
  //
  // A piece's length comes with the first reply about it, and the PC holds a read of a piece it hasn't converted yet for
  // up to 5 seconds before it says so. It answers each channel's reads in the order they were asked, so whatever is
  // asked after such a read on the same channel waits as long. Hence:
  //
  // - A piece the player waits for is read before its length is known, for as much as the last piece was long
  //   ([_guess]), so it doesn't take a round trip to the PC for its length and then another for the rest of it; a read
  //   past its end comes back empty. One piece at a time is read that way.
  // - With media links open, the length of any other piece is asked with a read of one byte on the link's own channel,
  //   which carries no video then, and the piece is read once it is known: so the reads on media links are all for
  //   pieces the PC has, and none of them waits behind one it hasn't. A piece the player waits for is asked that way
  //   too while none of its reads is out yet, as when every place is taken by the pieces before it: the PC starts
  //   converting where it is asked, so it hears of the piece at once.
  // - Without media links, the others wait their turn: each is read as the first kind once the length of the one
  //   before it in the order above is known.

  _PieceRead _pieceRead(String token, StreamInfo stream, int index) {
    final resource = _pieceResource(stream, index);
    return _reading[resource] ??= _PieceRead(token, stream, index, resource);
  }

  bool _here(StreamInfo stream, int index) => _pieces.containsKey(_pieceResource(stream, index));

  /// The player asked for piece [index] of [stream]: the pieces after it are read ahead, and those read ahead for where
  /// it was before are let go.
  void _playerAsked(String token, StreamInfo stream, int index) {
    final start = _startsAt[token];
    if (start != null && index < 2) {
      // libmpv learning what the conversion holds: what is read ahead waits where the video starts ([startingAt]).
      _learn(token, stream);
      return;
    }
    _startsAt.remove(token);
    _follow(token, stream, index);
  }

  // The first two pieces, which libmpv reads wherever it opens; once the PC has them, the pieces the video starts at
  // follow ([_learned]). Asking for those at once would have the PC convert there first and here after.
  void _learn(String token, StreamInfo stream) {
    for (var index = 0; index < 2 && index < stream.segments; index++) {
      if (!_here(stream, index)) _pieceRead(token, stream, index).first = true;
    }
    _learned(token, stream);
  }

  void _learned(String token, StreamInfo stream) {
    final start = _startsAt[token];
    if (start == null || _playerAt[stream.streamId] == start) return;
    for (var index = 0; index < 2 && index < stream.segments; index++) {
      if (!_here(stream, index) && _reading[_pieceResource(stream, index)]?.length == null) return;
    }
    _follow(token, stream, start, first: true);
  }

  // Reads the pieces after [index] ahead. [first]: and [index] itself, for a player that hasn't asked for anything yet;
  // otherwise the player asked for [index], and what was read ahead for where it was before is let go.
  void _follow(String token, StreamInfo stream, int index, {bool first = false}) {
    final id = stream.streamId;
    if (id == null) return;
    _playerAt[id] = index;
    final prefix = 'stream/$id/';
    for (final read in first ? const <_PieceRead>[] : _reading.values.where((read) => read.resource.startsWith(prefix)).toList()) {
      // One more than is read ahead: the player asks for the next piece while it still reads this one, and not always in
      // order.
      if (!read.asked && read.waiting == 0 && (read.index < index || read.index > index + readAhead + 1)) _drop(read);
    }
    if (first && !_here(stream, index)) _pieceRead(token, stream, index).first = true;
    for (var next = index + 1; next <= index + readAhead && next < stream.segments; next++) {
      if (!_here(stream, next)) _pieceRead(token, stream, next);
    }
  }

  // How much of a piece is asked for before its length is known: as much as the last piece was long, in whole reads,
  // and half of what may be in flight at most, as a read past its end is a place another piece's read could have had.
  int _guess(_PieceRead read) {
    final chunk = _chunk, most = max(1, _ahead ~/ 2) * chunk;
    final last = _lastLength[read.stream.streamId];
    return last == null ? most : min(most, max(1, (last + chunk - 1) ~/ chunk) * chunk);
  }

  void _pump() {
    var free = _ahead - _reading.values.fold<int>(0, (sum, read) => sum + read.inFlight);
    int rank(_PieceRead read) => read.waited ? 0 : (read.asked ? 1 : 2);
    final order = _reading.values.toList()..sort((a, b) => rank(a) != rank(b) ? rank(a) - rank(b) : a.index - b.index);
    final links = _links > 0;
    // The piece read before its length is known.
    _PieceRead? unknown;
    for (final read in order) {
      if (read.done.isCompleted) continue;
      var most = read.length ?? 0;
      if (read.length == null) {
        // Its turn: no other piece is read before its length is known, or only the first piece while this is the
        // second: the PC converts those two together when it starts, so the second one's first read goes out with the
        // first one's.
        final turn = unknown == null || (read.index == 1 && unknown.index == 0 && read.stream.streamId == unknown.stream.streamId);
        final reads = turn && (read.waited || !links);
        if (links && !read.measuring && (!reads || (free <= 0 && read.next == 0))) _measure(read);
        if (!reads) continue;
        most = unknown == null ? _guess(read) : _chunk;
        unknown ??= read;
      }
      while (free > 0 && read.next < most) {
        _ask(read);
        free--;
      }
    }
  }

  // Asks how long a piece is, with a read of its first byte on the link's own channel.
  void _measure(_PieceRead read) {
    read.measuring = true;
    unawaited(
      _read(read.resource, 0, 1, () => !read.done.isCompleted && read.length == null, read.live, () => read.lost = true, onLink: true).then(
        (reply) {
          read.measuring = false;
          if (read.done.isCompleted || read.length != null) return;
          if (_known(read, reply.resourceLength)) _pump();
        },
        onError: (Object _) {
          read.measuring = false;
          // Its length came with a read of it meanwhile, which made this one not wanted; otherwise it can't be read.
          if (read.length == null) _end(read, null);
        },
      ),
    );
  }

  // The first reply about a piece says how long it is. False when that can't be a piece, which ends its read.
  bool _known(_PieceRead read, int total) {
    if (total < 0 || total > 64 << 20) {
      _end(read, null);
      return false;
    }
    read.length = total;
    read.bytes = Uint8List(total);
    if (read.stream.streamId case final id?) _lastLength[id] = total;
    if (total == 0) {
      _end(read, read.bytes);
      return false;
    }
    read.moved();
    _learned(read.token, read.stream);
    return true;
  }

  void _ask(_PieceRead read) {
    final at = read.next, length = read.length;
    final size = length == null ? _chunk : min(_chunk, length - at);
    read.next = at + size;
    read.inFlight++;
    unawaited(
      _read(read.resource, at, size, () => !read.done.isCompleted, read.live, () => read.lost = true).then(
        (reply) {
          read.inFlight--;
          _arrived(read, at, size, reply);
        },
        onError: (Object _) {
          read.inFlight--;
          _end(read, null);
        },
      ),
    );
  }

  void _arrived(_PieceRead read, int at, int size, MediaReply reply) {
    if (read.done.isCompleted) return;
    final total = reply.resourceLength;
    if (read.bytes == null && !_known(read, total)) return;
    final bytes = read.bytes!;
    final got = reply.bytes.length;
    // A read that began past the end is empty; any other brings what it asked for, less at the end.
    if (total != bytes.length || got != (min(at + size, total) - at).clamp(0, size)) {
      _end(read, null);
      return;
    }
    if (got > 0) {
      bytes.setRange(at, at + got, reply.bytes);
      read.parts[at] = got;
      for (var part = read.parts.remove(read.ready); part != null; part = read.parts.remove(read.ready)) {
        read.ready += part;
      }
    }
    if (read.ready >= total) {
      _end(read, bytes);
    } else {
      read.moved();
      _pump();
    }
  }

  // The piece is here whole ([bytes]), or couldn't be read.
  void _end(_PieceRead read, Uint8List? bytes) {
    if (read.done.isCompleted) return;
    if (identical(_reading[read.resource], read)) _reading.remove(read.resource);
    if (bytes != null) _keepPiece(read.resource, bytes);
    read.done.complete(bytes);
    for (final live in read.live.toList()) {
      live.cancel();
    }
    read.moved();
    // The PC no longer has the conversion: the pieces of it read ahead would only fail one after the other.
    if (bytes == null && read.lost) {
      final prefix = 'stream/${read.stream.streamId}/';
      for (final other in _reading.values.where((other) => other.waiting == 0 && other.resource.startsWith(prefix)).toList()) {
        _end(other, null);
      }
    }
    _pump();
  }

  // Nobody needs the piece any more.
  void _drop(_PieceRead read) => _end(read, null);

  void _keepPiece(String resource, Uint8List bytes) {
    final old = _pieces.remove(resource);
    if (old != null) _pieceBytes -= old.length;
    if (bytes.length > pieceBudget) return;
    _pieces[resource] = bytes;
    _pieceBytes += bytes.length;
    while (_pieceBytes > pieceBudget && _pieces.isNotEmpty) {
      _pieceBytes -= _pieces.remove(_pieces.keys.first)!.length;
    }
  }

  Uint8List? _keptPiece(String resource) {
    final bytes = _pieces.remove(resource);
    if (bytes != null) _pieces[resource] = bytes;
    return bytes;
  }

  Future<void> dispose() async {
    for (final file in _files.values.toList()) {
      _closeFile(file);
    }
    _files.clear();
    _streams.clear();
    _pieces.clear();
    _gone.clear();
    _startsAt.clear();
    _playerAt.clear();
    _lastLength.clear();
    _pieceBytes = 0;
    for (final read in _reading.values.toList()) {
      _drop(read);
    }
    await _server?.close(force: true);
    _server = null;
  }

  static String _safeExtension(String extension) => RegExp(r'^\.[A-Za-z0-9]{1,8}$').hasMatch(extension) ? extension.toLowerCase() : '';

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    try {
      final parts = request.uri.pathSegments;
      final stream = parts.length >= 3 && parts[0] == 'v' ? _streams[parts[1]] : null;
      if (stream != null && _gone.contains(parts[1]) && parts[2] != 'index.m3u8') {
        response.statusCode = HttpStatus.badGateway;
        await response.close();
        return;
      }
      if (stream == null || (request.method != 'GET' && request.method != 'HEAD')) {
        response.statusCode = HttpStatus.notFound;
        await response.close();
        return;
      }
      if (stream.hls && parts[2] == 'index.m3u8') {
        final body = utf8.encode(stream.playlist((index) => 'p/$index.ts'));
        response.headers.contentType = ContentType('application', 'vnd.apple.mpegurl');
        response.contentLength = body.length;
        if (request.method == 'GET') response.add(body);
        await response.close();
        return;
      }
      if (stream.hls && parts.length == 4 && parts[2] == 'p') {
        final index = int.tryParse(parts[3].replaceAll('.ts', ''));
        if (index == null || index < 0 || index >= stream.segments) {
          response.statusCode = HttpStatus.notFound;
          await response.close();
          return;
        }
        final type = ContentType('video', 'mp2t');
        _playerAsked(parts[1], stream, index);
        // A piece read ahead is answered from here; one still being read is given as it arrives.
        final kept = _keptPiece(_pieceResource(stream, index));
        if (kept != null) {
          _pump();
          await _serveBytes(request, kept, type);
          return;
        }
        await _servePiece(request, parts[1], stream, index, type);
        return;
      }
      if (!stream.hls && parts[2].startsWith('video')) {
        await _serve(request, stream, stream.resource!, stream.length, ContentType('application', 'octet-stream'), token: parts[1]);
        return;
      }
      response.statusCode = HttpStatus.notFound;
      await response.close();
    } catch (_) {
      // Nothing sent yet: say it failed, so the player doesn't take an empty answer for the video.
      try {
        response.statusCode = HttpStatus.badGateway;
      } catch (_) {}
      try {
        await response.close();
      } catch (_) {}
    }
  }

  /// A whole small resource, such as a conversion's subtitles, read as the player's reads are: waiting out a PC still
  /// preparing it ("busy") and a link that drops for a while. At most [limit] bytes.
  Future<Uint8List> fetch(String resource, {int limit = 16 << 20}) async {
    final live = <MediaRead>{};
    final out = BytesBuilder(copy: false);
    var length = -1;
    while (length < 0 || out.length < length) {
      final reply = await _read(resource, out.length, chunk, () => true, live, () {});
      length = reply.resourceLength;
      if (length > limit) throw const MediaReadException('too-large', 'The file is too large.');
      if (reply.bytes.isEmpty) break;
      out.add(reply.bytes);
    }
    return out.takeBytes();
  }

  /// One read, waiting out a piece still converting and a link that drops.
  Future<MediaReply> _read(String resource, int offset, int count, bool Function() wanted, Set<MediaRead> live, void Function() lost, {bool onLink = false}) async {
    final deadline = DateTime.now().add(reconnectWait);
    var busyTries = 0;
    while (true) {
      final current = reader();
      if (current == null) {
        if (!wanted()) throw const MediaReadException('closed', 'The connection to the PC closed.');
        if (DateTime.now().isAfter(deadline)) {
          lost();
          throw const MediaReadException('closed', 'The connection to the PC closed.');
        }
        await Future<void>.delayed(const Duration(milliseconds: 400));
        continue;
      }
      final clock = debugLog == null ? null : (Stopwatch()..start());
      await beforeRead?.call();
      if (!wanted()) throw const MediaReadException('closed', 'The connection to the PC closed.');
      final held = clock?.elapsedMilliseconds;
      final read = current.read(resource, offset, count, onLink: onLink);
      live.add(read);
      try {
        final reply = await read.future;
        if (clock != null) debugLog?.call('proxy read $count at $offset: held $held ms, here after ${clock.elapsedMilliseconds} ms');
        return reply;
      } on MediaReadException catch (e) {
        if (!wanted()) rethrow;
        if (e.busy && busyTries++ < 150) {
          await Future<void>.delayed(const Duration(milliseconds: 700));
          continue;
        }
        if ((e.code == 'closed' || e.code == 'timeout') && DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 400));
          continue;
        }
        if (e.code == 'gone' || e.code == 'closed' || e.code == 'timeout') lost();
        rethrow;
      } finally {
        live.remove(read);
      }
    }
  }

  /// The byte range a request asks for, of a resource [length] long: null when it asks for none of it (answered 416).
  static (int, int)? _range(String? header, int length) {
    final match = header == null ? null : RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(header.trim());
    if (match == null) return (0, length - 1);
    final first = match.group(1)!, last = match.group(2)!;
    if (first.isEmpty && last.isNotEmpty) return (max(0, length - int.parse(last)), length - 1);
    final start = int.tryParse(first) ?? 0;
    final end = last.isEmpty ? length - 1 : min(int.tryParse(last) ?? length - 1, length - 1);
    if (start >= length && length > 0 || end < start) return null;
    return (start, end);
  }

  /// Answers a request for a resource the proxy has whole, such as a piece read ahead.
  Future<void> _serveBytes(HttpRequest request, Uint8List bytes, ContentType type) async {
    final response = request.response;
    final header = request.headers.value(HttpHeaders.rangeHeader);
    final range = _range(header, bytes.length);
    if (range == null) {
      response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */${bytes.length}');
      await response.close();
      return;
    }
    final (start, last) = range;
    response.headers.contentType = type;
    response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    response.contentLength = max(0, last - start + 1);
    if (header != null) {
      response.statusCode = HttpStatus.partialContent;
      response.headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$last/${bytes.length}');
    }
    if (request.method == 'GET' && last >= start) {
      response.add(Uint8List.sublistView(bytes, start, last + 1));
      servedBytes += last - start + 1;
    }
    try {
      await response.close();
    } catch (_) {}
  }

  /// Answers a request for piece [index] of a conversion as it is read: its length comes with the first reply about it,
  /// and its bytes go to the player in order as they arrive.
  Future<void> _servePiece(HttpRequest request, String token, StreamInfo stream, int index, ContentType type) async {
    final method = request.method, header = request.headers.value(HttpHeaders.rangeHeader);
    final read = _pieceRead(token, stream, index);
    read.waiting++;
    _pump();
    Socket? socket;
    var open = true;
    final left = Completer<void>();
    void hungUp() {
      open = false;
      if (!left.isCompleted) left.complete();
    }

    // The PC no longer has the stream, or the link stayed down: whoever plays asks for the stream again.
    void lost() {
      if (!read.lost) return;
      if (_streams[token] == stream) _gone.add(token);
      onLost?.call(stream);
    }

    try {
      // The player's connection, taken before anything is written: it says when the player hangs up, which an
      // HttpResponse does only once its body is on its way. A player that seeks on while the PC is still converting the
      // piece it asked for would otherwise count as waiting for it, and that piece is read ahead of every other.
      final connection = socket = await request.response.detachSocket(writeHeaders: false);
      connection.listen((_) {}, onDone: hungUp, onError: (Object _) => hungUp(), cancelOnError: true);
      Future<void> answer(int status, String reason, Map<String, String> headers) {
        final lines = [for (final MapEntry(:key, :value) in headers.entries) '$key: $value\r\n'].join();
        connection.add(ascii.encode('HTTP/1.1 $status $reason\r\n${lines}Connection: close\r\n\r\n'));
        return connection.flush();
      }

      while (read.length == null && !read.done.isCompleted && open) {
        await Future.any([read.changed, left.future]);
      }
      if (!open) return;
      final length = read.length, bytes = read.bytes;
      if (length == null || bytes == null) {
        lost();
        await answer(HttpStatus.badGateway, 'Bad Gateway', {'Content-Length': '0'});
        return;
      }
      final range = _range(header, length);
      if (range == null) {
        await answer(HttpStatus.requestedRangeNotSatisfiable, 'Range Not Satisfiable', {'Content-Range': 'bytes */$length', 'Content-Length': '0'});
        return;
      }
      final (start, last) = range;
      await answer(header == null ? HttpStatus.ok : HttpStatus.partialContent, header == null ? 'OK' : 'Partial Content', {
        'Content-Type': type.mimeType,
        'Accept-Ranges': 'bytes',
        'Content-Length': '${max(0, last - start + 1)}',
        if (header != null) 'Content-Range': 'bytes $start-$last/$length',
      });
      if (method == 'HEAD') return;
      var sent = start;
      while (sent <= last && open) {
        final ready = min(read.ready, last + 1);
        if (ready > sent) {
          connection.add(Uint8List.sublistView(bytes, sent, ready));
          servedBytes += ready - sent;
          sent = ready;
          await connection.flush();
          continue;
        }
        // The rest couldn't be read: the response ends short, and the player asks again.
        if (read.done.isCompleted) {
          lost();
          break;
        }
        await Future.any([read.changed, left.future]);
      }
    } catch (_) {
      // The player went away.
    } finally {
      read.waiting--;
      // A piece the player hung up on is read on only while it is one of those read ahead of where the player is, or
      // one it is about to ask for again.
      final at = _playerAt[stream.streamId];
      if (!read.waited && !read.asked && !read.done.isCompleted && (at == null || read.index < at || read.index > at + readAhead + 1)) {
        _drop(read);
      }
      if (socket != null) {
        try {
          await socket.close();
        } catch (_) {}
        socket.destroy();
      }
    }
  }

  // ---- A file's blocks ----
  //
  // A file is read in blocks of [_block] bytes, and the blocks read are kept for a while ([fileBudget] of them, the
  // least recently used going first). A player doesn't read a file from start to end when it opens it: it reads the
  // start, jumps to the index (at the end of many files), comes back, jumps to where the video starts, and media_kit
  // has it go back once more when its picture is ready. Each jump is a new request here. Before, each one started
  // reading from nothing, behind everything the last one had asked the PC for, which the PC had already queued to
  // send: half a second a jump on a home network, four or five jumps a video. Now:
  //
  // - What was read stays, so going back costs nothing.
  // - The start of the file is read as soon as the PC has said what to play ([open]), while the player is still being
  //   set up; and as soon as that start says where the index is ([indexPlace]), so is the index.
  // - A request starts with [startAhead] blocks in flight and gets one more for each block the player takes, up to
  //   what [_ahead] reads of [_chunk] hold: a request the player leaves after its first bytes leaves little behind on
  //   the link for the next one to wait behind.

  int get _block => min(blockSize, min(chunk, linkChunk));
  int get _chunkBlocks => max(1, _chunk ~/ _block);
  int get _mostAhead => max(startAhead, _ahead * _chunkBlocks);

  _FileStore _fileStore(String token, StreamInfo stream) => _files[token] ??= _FileStore(stream, stream.resource!, stream.length, _block);

  // Reads [count] blocks from block [first] in one read, for whoever waits for any of them.
  _BlockRead _readBlocks(_FileStore store, int first, int count, {bool kept = false}) {
    final read = _BlockRead(first, count, kept: kept);
    for (var index = first; index < first + count; index++) {
      store.reading[index] = read;
    }
    final size = store.block, offset = first * size;
    unawaited(() async {
      var ok = false;
      try {
        final reply = await _read(store.resource, offset, min(count * size, store.length - offset), () => !read.dropped && !store.closed, read.live, () => read.lost = true);
        final bytes = reply.bytes;
        for (var at = 0; at < bytes.length; at += size) {
          final end = min(bytes.length, at + size);
          // A short block that isn't the file's last one: the reply was cut short, and the rest is read again.
          if (end - at < size && offset + end < store.length) break;
          _keepBlock(store, first + at ~/ size, Uint8List.sublistView(bytes, at, end));
        }
        ok = true;
      } catch (_) {
        // The link closed, the PC no longer has the file, or nobody waits for it any more.
      } finally {
        for (var index = first; index < first + count; index++) {
          if (identical(store.reading[index], read)) store.reading.remove(index);
        }
        // The start or the index couldn't be read: nothing says how large the picture is.
        if (!ok && kept && !store.picture.isCompleted) store.picture.complete(null);
        read.done.complete(ok);
      }
    }());
    return read;
  }

  void _keepBlock(_FileStore store, int index, Uint8List bytes) {
    if (store.closed) return;
    final was = store.blocks.remove(index);
    if (was != null) _fileBytes -= was.length;
    store.blocks[index] = bytes;
    _fileBytes += bytes.length;
    // The least recently used go; another file's first, which a player is about to leave or has left.
    while (_fileBytes > fileBudget) {
      final from = _files.values.firstWhere((other) => !identical(other, store) && other.blocks.isNotEmpty, orElse: () => store);
      if (from.blocks.length <= 1 && identical(from, store)) break;
      _fileBytes -= from.blocks.remove(from.blocks.keys.first)!.length;
    }
    if (index == 0 && !store.sniffed) _readIndex(store, bytes);
    if (store.pictureAt != null) _readPicture(store);
  }

  // Reads blocks [first] to [last] ahead of anyone asking, in reads of up to a [_chunk]. [rampUp]: the first ones
  // short, so the first bytes are here soonest. [whole]: only what makes a whole read, unless block [first] itself is
  // missing or [last] is where it ends: a request that moves on a block at a time asks in whole reads, as few of them
  // as hold what it has in flight.
  void _readAhead(_FileStore store, int first, int last, {Set<_BlockRead>? mine, bool kept = false, bool rampUp = false, bool whole = false, int? end}) {
    var index = first, most = rampUp ? 1 : _chunkBlocks;
    bool missing(int block) => !store.blocks.containsKey(block) && !store.reading.containsKey(block);
    if (whole && !missing(first) && last < (end ?? store.count - 1)) {
      var from = first;
      while (from <= last && !missing(from)) {
        from++;
      }
      if (last - from + 1 < _chunkBlocks) return;
    }
    while (index <= last && index < store.count) {
      if (store.blocks.containsKey(index) || store.reading.containsKey(index)) {
        index++;
        continue;
      }
      var count = 1;
      while (count < most && index + count <= last && index + count < store.count && !store.blocks.containsKey(index + count) && !store.reading.containsKey(index + count)) {
        count++;
      }
      final read = _readBlocks(store, index, count, kept: kept);
      mine?.add(read);
      index += count;
      if (most < _chunkBlocks) most *= 2;
    }
  }

  // The start of a file is here: where its index is, when that isn't at the start, is read next; and the start, or
  // the index of an MP4, says how large the picture is.
  void _readIndex(_FileStore store, Uint8List head) {
    store.sniffed = true;
    final place = headBytes <= 0 || reader() == null ? null : indexPlace(head, store.length);
    final size = matroskaPictureSize(head) ?? mp4PictureSize(head);
    if (size == null && place != null && place.mp4) {
      store.pictureAt = place.offset;
    } else if (!store.picture.isCompleted) {
      store.picture.complete(size);
    }
    if (place != null) {
      store.indexAt = place.offset;
      debugLog?.call('proxy index at ${place.offset}, ${place.length} bytes read ahead');
      _readAhead(store, place.offset ~/ store.block, (place.offset + place.length - 1) ~/ store.block, kept: true, rampUp: true);
    }
    if (store.head > 0 && reader() != null) _readAhead(store, 0, (min(store.head, store.length) - 1) ~/ store.block, kept: true);
  }

  // The start of an MP4's index is here: its first track's header says how large the picture is.
  void _readPicture(_FileStore store) {
    final at = store.pictureAt;
    if (at == null || store.picture.isCompleted) return;
    final index = at ~/ store.block, from = at - index * store.block;
    final first = store.blocks[index], second = store.blocks[index + 1];
    if (first == null) return;
    // The header is in the index's first few kilobytes: with those split over two blocks, the second one as well.
    if (second == null && first.length - from < 8192 && index + 1 < store.count) return;
    final bytes = BytesBuilder()..add(Uint8List.sublistView(first, from < first.length ? from : first.length));
    if (second != null) bytes.add(second);
    store.pictureAt = null;
    store.picture.complete(mp4PictureSize(bytes.takeBytes()));
  }

  /// The player shows the video at [address]: it has gone where the video starts, and reads on from there.
  void playing(Uri address) {
    final parts = address.pathSegments;
    if (parts.length >= 2) _files[parts[1]]?.jumps = false;
  }

  /// The size of the picture of the file the player opens at [address], as the file's own header says, once enough of
  /// the file is here to say; null when it doesn't say (see [matroskaPictureSize], [mp4PictureSize]), when the proxy
  /// reads nothing ahead of the player, or after [within].
  Future<(int, int)?> pictureSize(Uri address, {Duration within = const Duration(milliseconds: 1500)}) {
    final parts = address.pathSegments;
    final store = parts.length >= 2 ? _files[parts[1]] : null;
    if (store == null) return Future.value();
    return store.picture.future.timeout(within, onTimeout: () => null);
  }

  void _closeFile(_FileStore store) {
    store.closed = true;
    if (!store.picture.isCompleted) store.picture.complete(null);
    for (final bytes in store.blocks.values) {
      _fileBytes -= bytes.length;
    }
    store.blocks.clear();
    for (final read in store.reading.values.toSet()) {
      read.dropped = true;
      for (final live in read.live.toList()) {
        live.cancel();
      }
    }
  }

  /// Answers a request for the range it asks for of [resource], a file [length] bytes long.
  Future<void> _serve(HttpRequest request, StreamInfo stream, String resource, int length, ContentType type, {required String token}) async {
    final response = request.response;
    final range = request.headers.value(HttpHeaders.rangeHeader);
    final log = debugLog, clock = Stopwatch()..start();
    log?.call('proxy ${request.method} ${range ?? 'whole'}');
    var start = 0;
    int? end;
    final match = range == null ? null : RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(range.trim());
    if (match != null) {
      final first = match.group(1)!, last = match.group(2)!;
      if (first.isEmpty && last.isNotEmpty) {
        // The last N bytes.
        start = max(0, length - int.parse(last));
      } else {
        start = int.tryParse(first) ?? 0;
        end = last.isEmpty ? null : int.tryParse(last);
      }
    }
    if (start >= length && length > 0) {
      response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$length');
      await response.close();
      return;
    }
    final last = min(end ?? length - 1, length - 1);
    final count = last - start + 1;
    if (end != null && end < start) {
      response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$length');
      await response.close();
      return;
    }
    response.headers.contentType = type;
    response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    response.contentLength = max(0, count);
    if (match != null) {
      response.statusCode = HttpStatus.partialContent;
      response.headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$last/$length');
    }
    if (request.method == 'HEAD' || count <= 0) {
      await response.close();
      return;
    }
    // The body goes straight to the player's connection, which says when the player hangs up: an HttpResponse doesn't,
    // and its reads went on to the end of the range it asked for, a whole film after every seek or quality change,
    // taking the link from the stream the player had moved on to.
    response.persistentConnection = false;
    final Socket socket;
    try {
      socket = await response.detachSocket();
    } catch (_) {
      return;
    }
    var open = true;
    final left = Completer<bool>();
    void hungUp() {
      open = false;
      if (!left.isCompleted) left.complete(false);
    }

    socket.listen((_) {}, onDone: hungUp, onError: (Object _) => hungUp(), cancelOnError: true);
    final store = _fileStore(token, stream), size = store.block;
    // The player has gone to where the video starts: past the file's start, and not to its index.
    if (store.jumps && start >= store.head && (store.indexAt == null || start < store.indexAt!)) store.jumps = false;
    // The reads this request asked for, which go with it unless another request waits for them too.
    final mine = <_BlockRead>{};
    var ahead = startAhead, position = start, written = 0, missed = 0;
    try {
      while (position <= last && open && !store.closed) {
        final index = position ~/ size;
        // Until the player has gone there (or shows the video: [playing]) it is about to leave what it reads now, and
        // what is in flight behind it then is in the way of what it asks for next: a quarter as much.
        final most = store.jumps ? min(_mostAhead, max(startAhead, _mostAhead ~/ 4)) : _mostAhead;
        if (ahead > most) ahead = most;
        _readAhead(store, index, min(last ~/ size, index + ahead - 1), mine: mine, whole: true, end: last ~/ size);
        final block = store.take(index);
        if (block != null) {
          final from = position - index * size, to = min(block.length, last + 1 - index * size);
          // The file is shorter than the PC said.
          if (to <= from) break;
          if (written == 0) log?.call('proxy first ${to - from} bytes of $start after ${clock.elapsedMilliseconds} ms');
          socket.add(Uint8List.sublistView(block, from, to));
          written += to - from;
          servedBytes += to - from;
          position += to - from;
          missed = 0;
          if (ahead < most) ahead++;
          // A request that runs for a whole film keeps only the reads still on their way.
          if (mine.length > 64) mine.removeWhere((read) => read.done.isCompleted);
          await socket.flush();
          continue;
        }
        final read = store.reading[index];
        // Read, and gone again before it was taken: read once more, a few times at most.
        if (read == null) {
          if (++missed > 3) break;
          continue;
        }
        read.waiting++;
        final bool ok;
        try {
          ok = await Future.any([read.done.future, left.future]);
        } finally {
          read.waiting--;
        }
        if (!open) break;
        if (!ok) {
          // The PC no longer has the file, or the link stayed down: whoever plays asks for the stream again. Either
          // way the response ends short, and the player asks again.
          if (read.lost) {
            if (_streams[token] == stream) _gone.add(token);
            onLost?.call(stream);
          }
          break;
        }
      }
    } catch (_) {
      // The player went away.
    } finally {
      open = false;
      // What it still had on its way is let go a moment later, unless another request waits for it by then: the PC has
      // sent most of it already, and a player that leaves to read the index comes back for exactly this.
      final behind = mine.where((read) => !read.done.isCompleted && !read.kept).toList();
      if (behind.isNotEmpty) {
        Timer(leftBehind, () {
          for (final read in behind) {
            if (read.done.isCompleted || read.waiting > 0) continue;
            read.dropped = true;
            for (final live in read.live.toList()) {
              live.cancel();
            }
          }
        });
      }
      log?.call('proxy end of $start: $written bytes in ${clock.elapsedMilliseconds} ms, ${behind.length} reads left behind');
      try {
        await socket.close();
      } catch (_) {}
      socket.destroy();
    }
  }
}

// What is here of a file the player reads, in blocks of [block] bytes (see [MediaProxy._serve]).
class _FileStore {
  _FileStore(this.stream, this.resource, this.length, this.block);
  final StreamInfo stream;
  final String resource;
  final int length, block;

  // How many blocks the file is.
  int get count => (length + block - 1) ~/ block;

  // The blocks here, the least recently used first; and the reads on their way, by each block they hold.
  final LinkedHashMap<int, Uint8List> blocks = LinkedHashMap();
  final Map<int, _BlockRead> reading = {};

  // The address was closed; and the start of the file has been looked at for where its index is.
  bool closed = false, sniffed = false;

  // How much of the file's start is read ahead of the player, once its first block is here.
  int head = 0;

  // The video starts somewhere past its beginning, and the player hasn't gone there yet; and where the file's index
  // is, when that is past the video.
  bool jumps = false;
  int? indexAt;

  // How large the file's picture is, once its header has said (null: it doesn't); and where an MP4's index starts,
  // while that is what will say.
  final Completer<(int, int)?> picture = Completer();
  int? pictureAt;

  Uint8List? take(int index) {
    final bytes = blocks.remove(index);
    if (bytes != null) blocks[index] = bytes;
    return bytes;
  }
}

// A read of [count] blocks of a file from block [first].
class _BlockRead {
  _BlockRead(this.first, this.count, {required this.kept});
  final int first, count;

  // Read ahead of the player for the file itself (its start, its index): it goes on whatever the player asks for.
  final bool kept;

  // How many requests wait for it; nobody needs it any more; and it failed because the PC no longer has the file, or
  // the link stayed down.
  int waiting = 0;
  bool dropped = false, lost = false;
  final Set<MediaRead> live = {};

  // Whether its blocks are here.
  final Completer<bool> done = Completer();
}

// A piece of a conversion being read whole (see [MediaProxy._pump]).
class _PieceRead {
  _PieceRead(this.token, this.stream, this.index, this.resource);

  // The address it was first read for, its conversion, and its place in it.
  final String token;
  final StreamInfo stream;
  final int index;
  final String resource;

  // How many of the player's requests wait for it; the player is about to ask for it ([MediaProxy.startingAt]); and
  // [MediaProxy.prefetch] asked for it, so it is read whatever the player asks for meanwhile.
  int waiting = 0;
  bool first = false, asked = false;
  bool get waited => waiting > 0 || first;

  // Its length is being asked on the link's own channel.
  bool measuring = false;

  // Its length and bytes, from the first reply about it; where the next read of it starts; how many are in flight; how
  // much of it is here in order from its start; and the replies that arrived past that, by where they start.
  int? length;
  Uint8List? bytes;
  int next = 0, inFlight = 0, ready = 0;
  final Map<int, int> parts = {};
  final Set<MediaRead> live = {};

  // A read of it failed because the PC no longer has the stream, or the link stayed down.
  bool lost = false;

  // Its bytes once it is here whole, or null when it couldn't be read or nobody needs it any more.
  final Completer<Uint8List?> done = Completer();

  // Completes when more of it is here, its length is known, or it ended.
  Completer<void> _changed = Completer();
  Future<void> get changed => _changed.future;
  void moved() {
    final was = _changed;
    _changed = Completer();
    was.complete();
  }
}
