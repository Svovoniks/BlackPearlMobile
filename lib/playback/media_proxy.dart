import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../connection/media_channel.dart';
import '../protocol/library.dart';

/// Serves the video the phone is watching to its player on `http://127.0.0.1:<port>/`, reading the bytes from the PC
/// over the media channel. The player asks for byte ranges as it would of any web server; the proxy keeps a few reads
/// ahead in flight so the link stays busy.
///
/// A link that drops mid-video is waited for: [reader] gives the current connection's reader, and a read that fails
/// because the link closed is tried again on the next one.
class MediaProxy {
  MediaProxy({required this.reader, this.chunk = 262144, this.ahead = 6, this.reconnectWait = const Duration(seconds: 45), this.onLost, this.beforeRead, this.pieceBudget = 32 << 20});

  final MediaReader? Function() reader;

  /// The PC no longer has the stream (it was restarted, or waited for the phone longer than it keeps one), or the link
  /// stayed down past [reconnectWait]. The player itself would only wait; whoever plays asks for the stream again.
  final void Function(StreamInfo stream)? onLost;

  /// Waited for before each read is sent: while the phone waits for an answer from the PC, new reads hold back so the
  /// answer isn't queued behind more video.
  final Future<void> Function()? beforeRead;
  final int chunk;
  final int ahead;

  // Reads kept in flight: [ahead], or two for each media link when there are more (PHONE-REMOTE.md, "Media links"), so
  // every one of them is busy.
  int get _ahead => max(ahead, (reader()?.lanes ?? 1) * 2);
  final Duration reconnectWait;

  /// How many bytes of a conversion's pieces are kept whole ([prefetch], and pieces the player read whole), most recent
  /// first.
  final int pieceBudget;

  HttpServer? _server;
  final Map<String, StreamInfo> _streams = {};

  // Whole pieces by resource (`stream/<id>/<piece>`), the least recently used first; and the ones being read whole.
  final LinkedHashMap<String, Uint8List> _pieces = LinkedHashMap();
  int _pieceBytes = 0;
  final Map<String, Future<Uint8List?>> _fetching = {};

  // Streams (by address token) the PC said it no longer has: the player asking again, as libmpv does for a piece many
  // times a second, is answered here rather than over the link.
  final Set<String> _gone = {};
  final Random _random = Random.secure();

  /// Bytes the proxy has handed to the player, and when, for the link's measured speed.
  int servedBytes = 0;

  Future<void> start() async {
    if (_server != null) return;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server = server;
    server.listen(_handle, onError: (_) {});
  }

  /// The address the player opens for [stream].
  Future<Uri> open(StreamInfo stream) async {
    await start();
    final token = List.generate(16, (_) => _random.nextInt(16).toRadixString(16)).join();
    _streams[token] = stream;
    final base = 'http://127.0.0.1:${_server!.port}/v/$token';
    return Uri.parse(stream.hls ? '$base/index.m3u8' : '$base/video${_safeExtension(stream.extension)}');
  }

  /// Forgets a stream the player no longer plays, and the pieces kept of it.
  void close(Uri address) {
    final parts = address.pathSegments;
    if (parts.length >= 2) _gone.remove(parts[1]);
    final stream = parts.length >= 2 ? _streams.remove(parts[1]) : null;
    if (stream == null || !stream.hls || _streams.values.any((other) => other.streamId == stream.streamId)) return;
    final prefix = 'stream/${stream.streamId}/';
    for (final resource in _pieces.keys.where((key) => key.startsWith(prefix)).toList()) {
      _pieceBytes -= _pieces.remove(resource)!.length;
    }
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
    final reading = _fetching[resource] ??= _readPiece(resource, () => _streams.containsKey(token)).whenComplete(() {
      _fetching.remove(resource);
    });
    return await reading != null;
  }

  /// Whether piece [index] of the conversion at [address] is here whole.
  bool hasPiece(Uri address, int index) {
    final parts = address.pathSegments;
    final stream = parts.length >= 2 ? _streams[parts[1]] : null;
    return stream != null && stream.hls && _pieces.containsKey(_pieceResource(stream, index));
  }

  static String _pieceResource(StreamInfo stream, int index) => 'stream/${stream.streamId}/$index';

  // A piece read whole, a few reads at a time, past a PC still converting it. Without a link it gives up at once rather
  // than waiting for one: the player reads it itself then.
  Future<Uint8List?> _readPiece(String resource, bool Function() wanted) async {
    if (reader() == null) return null;
    final live = <MediaRead>{};
    var lost = false;
    try {
      final first = await _read(resource, 0, chunk, wanted, live, () => lost = true);
      final length = first.resourceLength;
      if (length <= 0 || length > 64 << 20) return null;
      final bytes = Uint8List(length);
      bytes.setRange(0, first.bytes.length, first.bytes);
      var next = first.bytes.length;
      Future<void> readFrom(int at) async {
        final reply = await _read(resource, at, min(chunk, length - at), wanted, live, () => lost = true);
        if (reply.bytes.length != min(chunk, length - at)) throw const MediaReadException('short', 'The PC sent less than asked.');
        bytes.setRange(at, at + reply.bytes.length, reply.bytes);
      }
      while (next < length) {
        final batch = <Future<void>>[];
        for (; next < length && batch.length < _ahead; next += chunk) {
          batch.add(readFrom(next));
        }
        await Future.wait(batch);
      }
      if (!wanted() || lost) return null;
      _keepPiece(resource, bytes);
      return bytes;
    } catch (_) {
      return null;
    } finally {
      for (final read in live.toList()) {
        read.cancel();
      }
    }
  }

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
    _streams.clear();
    _pieces.clear();
    _gone.clear();
    _pieceBytes = 0;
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
        final resource = _pieceResource(stream, index);
        final type = ContentType('video', 'mp2t');
        // A piece read ahead is answered from here; one still being read ahead is waited for rather than read twice.
        final kept = _keptPiece(resource) ?? await _fetching[resource];
        if (kept != null) {
          await _serveBytes(request, kept, type);
          return;
        }
        await _serve(request, stream, resource, null, type, keep: true, token: parts[1]);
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
  Future<MediaReply> _read(String resource, int offset, int count, bool Function() wanted, Set<MediaRead> live, void Function() lost) async {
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
      await beforeRead?.call();
      if (!wanted()) throw const MediaReadException('closed', 'The connection to the PC closed.');
      final read = current.read(resource, offset, count);
      live.add(read);
      try {
        return await read.future;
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

  /// Answers a request for [resource], whose length is [knownLength] or learned from the first read. [keep]: a piece
  /// the player reads whole is kept, so the player opening the stream again there gets it at once.
  Future<void> _serve(HttpRequest request, StreamInfo stream, String resource, int? knownLength, ContentType type, {bool keep = false, String? token}) async {
    final response = request.response;
    // Until the body starts, the response says when the player hangs up; then its connection does (below). Detaching
    // the connection completes the response, which then says nothing more.
    var open = true, detached = false;
    unawaited(response.done.then((_) => open = open && detached, onError: (_) => open = open && detached));
    bool wanted() => open;
    final live = <MediaRead>{};
    void lost() {
      if (token != null && _streams[token] == stream) _gone.add(token);
      onLost?.call(stream);
    }

    final range = request.headers.value(HttpHeaders.rangeHeader);
    var start = 0;
    int? end;
    final match = range == null ? null : RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(range.trim());
    if (match != null) {
      final first = match.group(1)!, last = match.group(2)!;
      if (first.isEmpty && last.isNotEmpty) {
        // The last N bytes.
        final length = knownLength ?? (await _read(resource, 0, 1, wanted, live, lost)).resourceLength;
        start = max(0, length - int.parse(last));
        knownLength = length;
      } else {
        start = int.tryParse(first) ?? 0;
        end = last.isEmpty ? null : int.tryParse(last);
      }
    }
    // The first chunk tells a piece's length when it isn't known.
    MediaReply? first;
    if (knownLength == null) {
      first = await _read(resource, start, chunk, wanted, live, lost);
      knownLength = first.resourceLength;
    }
    final length = knownLength;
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
      detached = true;
      socket = await response.detachSocket();
    } catch (_) {
      for (final read in live.toList()) {
        read.cancel();
      }
      return;
    }
    socket.listen((_) {}, onDone: () => open = false, onError: (Object _) => open = false, cancelOnError: true);
    // A piece read whole from its start is kept.
    final whole = keep && start == 0 && last == length - 1 && length <= pieceBudget ? BytesBuilder(copy: false) : null;
    // Reads in order, a few ahead; each is written once the ones before it are.
    final pending = <Future<MediaReply>>[];
    var next = start;
    if (first != null) {
      pending.add(Future.value(first));
      next = start + first.bytes.length;
    }
    void fill() {
      while (pending.length < _ahead && next <= last && open) {
        final size = min(chunk, last - next + 1);
        final at = next;
        final read = _read(resource, at, size, wanted, live, lost);
        read.ignore();
        pending.add(read);
        next += size;
      }
    }

    var written = 0;
    try {
      fill();
      while (pending.isNotEmpty && open) {
        final reply = await pending.removeAt(0);
        var bytes = reply.bytes;
        if (bytes.isEmpty) break;
        if (written + bytes.length > count) bytes = Uint8List.sublistView(bytes, 0, count - written);
        socket.add(bytes);
        whole?.add(bytes);
        written += bytes.length;
        servedBytes += bytes.length;
        fill();
        await socket.flush();
      }
      if (whole != null && written == count && whole.length == length) _keepPiece(resource, whole.takeBytes());
    } catch (_) {
      // The player went away, or the PC couldn't send: end the response; the player asks again.
    } finally {
      open = false;
      for (final read in live.toList()) {
        read.cancel();
      }
      try {
        await socket.close();
      } catch (_) {}
      socket.destroy();
    }
  }
}
