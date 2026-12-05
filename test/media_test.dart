import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:blackpearl_mobile/connection/media_channel.dart';
import 'package:blackpearl_mobile/playback/media_proxy.dart';
import 'package:blackpearl_mobile/protocol/library.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_pc.dart';

void main() {
  group('media channel', () {
    test('a reply in several frames comes back whole, with the resource length', () async {
      final pc = FakePc({'file/a': pattern(100000)}, frameBytes: 7000);
      final reply = await pc.reader.read('file/a', 1000, 50000).future;
      expect(reply.resourceLength, 100000);
      expect(reply.bytes, pattern(100000).sublist(1000, 51000));
    });

    test('a read past the end is short, and one at the end is empty', () async {
      final pc = FakePc({'file/a': pattern(1000)});
      expect((await pc.reader.read('file/a', 900, 500).future).bytes.length, 100);
      expect((await pc.reader.read('file/a', 1000, 500).future).bytes, isEmpty);
    });

    test('refusals carry their code', () async {
      final pc = FakePc({});
      await expectLater(pc.reader.read('file/b', 0, 10).future, throwsA(isA<MediaReadException>().having((e) => e.code, 'code', 'gone')));
    });

    test('no more than the window is in flight; the rest waits its turn', () {
      final sent = <String>[];
      final reader = MediaReader(send: sent.add, window: 2);
      final reads = [for (var i = 0; i < 5; i++) reader.read('file/a', i * 10, 10)];
      expect(sent.where((s) => s.contains('"read"')), hasLength(2));
      // The first finishes: one more goes out.
      reader.onBinary(frame(reads[0].id, 0, 10, 100, List.filled(10, 1)));
      expect(sent.where((s) => s.contains('"read"')), hasLength(3));
      for (final read in reads.skip(1)) {
        read.cancel();
      }
    });

    test('with media links open, reads go out on them, to the one with the fewest in flight', () {
      final main = <String>[], one = <String>[], two = <String>[];
      final reader = MediaReader(send: main.add, window: 2);
      reader.addLane(1, one.add);
      reader.addLane(2, two.add);
      expect(reader.lanes, 2);
      final reads = [for (var i = 0; i < 5; i++) reader.read('file/a', i * 10, 10)];
      List<int> ids(List<String> sent) => [for (final s in sent) if (jsonDecode(s)['type'] == 'read') jsonDecode(s)['id'] as int];
      // Two on each media link, none on the link's own channel, and the fifth waits for a place.
      expect(main, isEmpty);
      expect(ids(one), [reads[0].id, reads[2].id]);
      expect(ids(two), [reads[1].id, reads[3].id]);
      // A reply on either finishes its read, and the waiting one takes the free place.
      reader.onBinary(frame(reads[1].id, 0, 10, 100, List.filled(10, 2)));
      expect(ids(two).last, reads[4].id);
      // A cancel goes out on the channel its read went on.
      reads[0].cancel();
      expect(jsonDecode(one.last), {'type': 'cancel', 'id': reads[0].id});
      for (final read in reads) {
        read.future.ignore();
        read.cancel();
      }
    });

    test("a media link that closes sends its reads again on the others, under new ids, and its late frames don't count", () async {
      final main = <String>[], one = <String>[], two = <String>[];
      final reader = MediaReader(send: main.add, window: 4);
      reader.addLane(1, one.add);
      reader.addLane(2, two.add);
      final first = reader.read('file/a', 0, 10), second = reader.read('file/a', 10, 10);
      final lost = jsonDecode(one.single) as Map<String, dynamic>;
      expect(lost['offset'], 0);
      reader.removeLane(1);
      final again = jsonDecode(two.last) as Map<String, dynamic>;
      expect(again['offset'], 0);
      expect(again['id'], isNot(lost['id']));
      // A frame for the old id is no longer anyone's.
      reader.onBinary(frame(lost['id'] as int, 0, 10, 100, List.filled(10, 9)));
      reader.onBinary(frame(again['id'] as int, 0, 10, 100, List.filled(10, 1)));
      expect((await first.future).bytes, List.filled(10, 1));
      // With no media link left, reads go on the link's own channel again.
      reader.removeLane(2);
      expect(reader.lanes, 1);
      expect(jsonDecode(main.single)['offset'], 10);
      reader.onBinary(frame(second.id, 0, 10, 100, List.filled(10, 3)));
      expect((await second.future).bytes, List.filled(10, 3));
    });

    test('a canceled read tells the PC and frees its place', () {
      final sent = <String>[];
      final reader = MediaReader(send: sent.add, window: 1);
      final first = reader.read('file/a', 0, 10);
      reader.read('file/a', 10, 10).future.ignore();
      first.cancel();
      expect(sent.map((s) => jsonDecode(s)['type']), ['read', 'cancel', 'read']);
      expect(first.future, throwsA(isA<MediaReadException>()));
    });

    test('closing fails every read, waiting or sent', () async {
      final reader = MediaReader(send: (_) {}, window: 1);
      final sent = reader.read('file/a', 0, 10), waiting = reader.read('file/a', 10, 10);
      reader.close('gone');
      await expectLater(sent.future, throwsA(isA<MediaReadException>().having((e) => e.code, 'code', 'closed')));
      await expectLater(waiting.future, throwsA(isA<MediaReadException>()));
      await expectLater(reader.read('file/a', 0, 1).future, throwsA(isA<MediaReadException>()));
    });

    test("a frame that disagrees with the first one about the reply's length fails the read at once", () async {
      final reader = MediaReader(send: (_) {});
      final read = reader.read('file/a', 0, 20);
      reader.onBinary(frame(read.id, 0, 20, 100, List.filled(5, 1)));
      reader.onBinary(frame(read.id, 5, 30, 100, List.filled(5, 1)));
      await expectLater(read.future, throwsA(isA<MediaReadException>().having((e) => e.code, 'code', 'invalid')));
    });

    test('a frame that runs past its reply is refused', () async {
      final reader = MediaReader(send: (_) {});
      final read = reader.read('file/a', 0, 10);
      reader.onBinary(frame(read.id, 8, 10, 100, List.filled(5, 1)));
      await expectLater(read.future, throwsA(isA<MediaReadException>().having((e) => e.code, 'code', 'invalid')));
    });
  });

  group('proxy', () {
    late HttpClient http;
    setUp(() => http = HttpClient());
    tearDown(() => http.close(force: true));

    Future<(int, Map<String, String>, Uint8List)> get(Uri uri, {String? range}) async {
      final request = await http.getUrl(uri);
      if (range != null) request.headers.set(HttpHeaders.rangeHeader, range);
      final response = await request.close();
      final body = await response.fold<BytesBuilder>(BytesBuilder(), (b, chunk) => b..add(chunk));
      final headers = <String, String>{};
      response.headers.forEach((name, values) => headers[name] = values.join(','));
      return (response.statusCode, headers, body.takeBytes());
    }

    test('the player gets the ranges it asks for, read from the PC in pieces', () async {
      final video = pattern(1500000);
      final pc = FakePc({'file/v': video});
      final proxy = MediaProxy(reader: () => pc.reader, chunk: 100000, ahead: 3);
      addTearDown(proxy.dispose);
      final uri = await proxy.open(const StreamInfo(id: 'v', title: 'V', hls: false, resource: 'file/v', length: 1500000, extension: '.mkv'));
      expect(uri.path, endsWith('.mkv'));
      final (status, headers, body) = await get(uri, range: 'bytes=250000-1049999');
      expect(status, 206);
      expect(headers['content-range'], 'bytes 250000-1049999/1500000');
      expect(body, video.sublist(250000, 1050000));
      final (whole, _, all) = await get(uri);
      expect(whole, 200);
      expect(all, video);
      final (tail, _, end) = await get(uri, range: 'bytes=-1000');
      expect(tail, 206);
      expect(end, video.sublist(1499000));
      final (beyond, _, _) = await get(uri, range: 'bytes=1500000-');
      expect(beyond, 416);
      final (reversed, _, _) = await get(uri, range: 'bytes=500-100');
      expect(reversed, 416);
    });

    test("a conversion's subtitles are read whole, past a PC still preparing them; a missing one fails", () async {
      final subtitles = pattern(250000);
      final pc = FakePc({'subtitle/s1/0': subtitles}, busyFirst: 2, busyPrefix: 'subtitle/');
      final proxy = MediaProxy(reader: () => pc.reader, chunk: 100000);
      addTearDown(proxy.dispose);
      expect(await proxy.fetch('subtitle/s1/0'), subtitles);
      expect(pc.busyFirst, 0, reason: 'busy answers were waited out');
      await expectLater(proxy.fetch('subtitle/s1/1'), throwsA(isA<MediaReadException>().having((e) => e.code, 'code', 'gone')));
      await expectLater(proxy.fetch('subtitle/s1/0', limit: 1000), throwsA(isA<MediaReadException>().having((e) => e.code, 'code', 'too-large')));
    });

    test('a conversion is a playlist of its pieces, and a piece still converting is waited for', () async {
      final piece = pattern(300000);
      final pc = FakePc({'stream/s1/1': piece}, busyFirst: 2);
      final proxy = MediaProxy(reader: () => pc.reader, chunk: 128000);
      addTearDown(proxy.dispose);
      final uri = await proxy.open(const StreamInfo(id: 'v', title: 'V', hls: true, streamId: 's1', segments: 3, segmentMs: 4000, durationMs: 10000));
      final (status, _, playlist) = await get(uri);
      expect(status, 200);
      final text = utf8.decode(playlist);
      expect(text, contains('#EXTINF:4.000,\np/0.ts'));
      expect(text, contains('#EXTINF:2.000,\np/2.ts'));
      expect(text.trim(), endsWith('#EXT-X-ENDLIST'));
      final (got, headers, body) = await get(uri.resolve('p/1.ts'));
      expect(got, 200);
      expect(headers['content-length'], '300000');
      expect(body, piece);
    });

    test('a stream the PC no longer has is reported, so the player can ask for it again', () async {
      final pc = FakePc({});
      final lost = <StreamInfo>[];
      final proxy = MediaProxy(reader: () => pc.reader, onLost: lost.add);
      addTearDown(proxy.dispose);
      const stream = StreamInfo(id: 'v', title: 'V', hls: false, resource: 'file/v', length: 1000);
      final uri = await proxy.open(stream);
      // The reply is cut short or refused; either way the player doesn't get the bytes.
      try {
        final (status, _, body) = await get(uri, range: 'bytes=0-99');
        expect(status == 206 && body.length == 100, isFalse);
      } on HttpException {
        // Cut off before the headers.
      }
      expect(lost, [stream]);
    });

    test('a stream the proxy no longer serves is not found', () async {
      final pc = FakePc({'file/v': pattern(10)});
      final proxy = MediaProxy(reader: () => pc.reader);
      addTearDown(proxy.dispose);
      final uri = await proxy.open(const StreamInfo(id: 'v', title: 'V', hls: false, resource: 'file/v', length: 10));
      proxy.close(uri);
      expect((await get(uri)).$1, 404);
    });

    test('a player that hangs up stops the reads it asked for', () async {
      final pc = FakePc({'file/v': pattern(30000000)});
      final proxy = MediaProxy(reader: () => pc.reader, chunk: 262144, ahead: 6);
      addTearDown(proxy.dispose);
      final uri = await proxy.open(const StreamInfo(id: 'v', title: 'V', hls: false, resource: 'file/v', length: 30000000, extension: '.mkv'));
      // As libmpv does on a seek or another stream: asks for the rest of the file, takes a little and hangs up.
      final socket = await Socket.connect(InternetAddress.loopbackIPv4, uri.port);
      socket.write('GET ${uri.path} HTTP/1.1\r\nHost: 127.0.0.1\r\nRange: bytes=0-\r\n\r\n');
      var received = 0;
      final some = Completer<void>();
      final subscription = socket.listen((data) {
        received += data.length;
        if (received > 1000000 && !some.isCompleted) some.complete();
      });
      await some.future;
      await subscription.cancel();
      socket.destroy();
      final asked = pc.sent.where((m) => m['type'] == 'read').length;
      await Future<void>.delayed(const Duration(milliseconds: 500));
      final reads = pc.sent.where((m) => m['type'] == 'read').length;
      // Reads already on their way may finish; no new ones start. Before, the proxy read all 115 of the 30 MB.
      expect(reads - asked, lessThanOrEqualTo(6));
      expect(reads, lessThan(20));
    });

    test('a piece read ahead is answered without reading it again, and so is one the player read whole', () async {
      final pieces = {for (var i = 0; i < 4; i++) 'stream/s1/$i': pattern(300000 + i)};
      final pc = FakePc(pieces, busyFirst: 1);
      final proxy = MediaProxy(reader: () => pc.reader, chunk: 128000);
      addTearDown(proxy.dispose);
      final uri = await proxy.open(const StreamInfo(id: 'v', title: 'V', hls: true, streamId: 's1', segments: 4, segmentMs: 4000, durationMs: 16000));
      expect(await proxy.prefetch(uri, 2), isTrue, reason: 'past a PC still converting it');
      expect(proxy.hasPiece(uri, 2), isTrue);
      int reads() => pc.sent.where((m) => m['type'] == 'read').length;
      final before = reads();
      final (status, headers, body) = await get(uri.resolve('p/2.ts'));
      expect(status, 200);
      expect(headers['content-length'], '300002');
      expect(body, pieces['stream/s1/2']);
      final (partial, range, tail) = await get(uri.resolve('p/2.ts'), range: 'bytes=300000-');
      expect(partial, 206);
      expect(range['content-range'], 'bytes 300000-300001/300002');
      expect(tail, pieces['stream/s1/2']!.sublist(300000));
      expect(reads(), before, reason: 'answered from the piece read ahead');

      // The player reads piece 1 itself; asked for it again, as libmpv does when it opens the stream again there, the
      // proxy has it.
      expect((await get(uri.resolve('p/1.ts'))).$3, pieces['stream/s1/1']);
      final afterRead = reads();
      expect((await get(uri.resolve('p/1.ts'))).$3, pieces['stream/s1/1']);
      expect(reads(), afterRead);

      // A piece the PC no longer has isn't kept; another stream's pieces go when it closes.
      expect(await proxy.prefetch(uri, 3), isTrue);
      expect(await proxy.prefetch(uri.resolve('../ffff/index.m3u8'), 0), isFalse);
      proxy.close(uri);
      expect(proxy.hasPiece(uri, 2), isFalse);
      expect(await proxy.prefetch(uri, 0), isFalse, reason: 'a closed address reads nothing');
    });

    test('a stream the PC said it no longer has is answered here, without asking the PC again', () async {
      final pc = FakePc({});
      final lost = <StreamInfo>[];
      final proxy = MediaProxy(reader: () => pc.reader, onLost: lost.add);
      addTearDown(proxy.dispose);
      const stream = StreamInfo(id: 'v', title: 'V', hls: true, streamId: 's1', segments: 4, segmentMs: 4000, durationMs: 16000);
      final uri = await proxy.open(stream);
      expect((await get(uri.resolve('p/2.ts'))).$1, 502);
      expect(lost, [stream]);
      int reads() => pc.sent.where((m) => m['type'] == 'read').length;
      final before = reads();
      for (var i = 0; i < 5; i++) {
        expect((await get(uri.resolve('p/3.ts'))).$1, 502);
      }
      expect(reads(), before);
      expect((await get(uri)).$1, 200, reason: 'the playlist is still here');
    });

    test('without a link a piece is not waited for: the player reads it itself', () async {
      final proxy = MediaProxy(reader: () => null);
      addTearDown(proxy.dispose);
      final uri = await proxy.open(const StreamInfo(id: 'v', title: 'V', hls: true, streamId: 's1', segments: 4, segmentMs: 4000, durationMs: 16000));
      expect(await proxy.prefetch(uri, 1).timeout(const Duration(seconds: 1)), isFalse);
    });
  });

  group('library messages', () {
    test('entries read the PC page, and say what they open', () {
      final page = LibraryPage.fromJson({
        'type': 'page',
        'total': 41,
        'page': 0,
        'pageSize': 40,
        'location': 'All titles',
        'entries': [
          {'id': 'S', 'title': 'Night Signal', 'level': 'series', 'kind': 'Show', 'playable': false},
          {'id': 'E', 'title': 'Low Tide', 'level': 'episode', 'positionMs': 600000, 'runtimeMinutes': 40, 'playable': true, 'artwork': 'abc'},
          {'title': 'no id'},
        ],
      });
      expect(page.entries, hasLength(2));
      expect(page.hasMore, isTrue);
      expect(page.entries[0].opensList, isTrue);
      expect(page.entries[1].opensList, isFalse);
      expect(page.entries[1].progress, closeTo(0.25, 0.001));
      expect(page.entries[1].artwork, 'abc');
    });

    test('a stream answer needs what the player opens', () {
      expect(StreamInfo.fromJson({'id': 'v', 'kind': 'file', 'resource': 'file/v', 'length': 0}), isNull);
      expect(StreamInfo.fromJson({'id': 'v', 'kind': 'hls', 'segments': 5}), isNull);
      final file = StreamInfo.fromJson({'id': 'v', 'kind': 'file', 'resource': 'file/v', 'length': 9, 'extension': '.mp4', 'positionMs': 5000, 'qualities': ['original', '720p']})!;
      expect(file.hls, isFalse);
      expect(file.positionMs, 5000);
      expect(file.qualities, ['original', '720p']);
    });
  });
}
