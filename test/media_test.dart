import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:blackpearl_mobile/connection/media_channel.dart';
import 'package:blackpearl_mobile/playback/media_proxy.dart';
import 'package:blackpearl_mobile/protocol/library.dart';
import 'package:clock/clock.dart';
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

    test("a read for the link's own channel goes out there while media links are open", () {
      final main = <String>[], one = <String>[];
      final reader = MediaReader(send: main.add, window: 2);
      expect(reader.mediaLinks, 0);
      reader.addLane(1, one.add);
      expect(reader.mediaLinks, 1);
      final video = reader.read('stream/s/3', 0, 100), length = reader.read('stream/s/4', 0, 1, onLink: true);
      expect(jsonDecode(one.single)['resource'], 'stream/s/3');
      expect(jsonDecode(main.single), {'type': 'read', 'id': length.id, 'resource': 'stream/s/4', 'offset': 0, 'count': 1});
      // Each channel has its own places: the link's own takes [window] of these, however busy the media links are.
      final more = [for (var i = 0; i < 3; i++) reader.read('stream/s/${5 + i}', 0, 1, onLink: true)];
      expect(main, hasLength(2));
      reader.onBinary(frame(length.id, 0, 1, 500, [7]));
      expect(main, hasLength(3));
      // Its cancel goes out there too, and a closed reader fails it.
      more.last.cancel();
      expect(main, hasLength(3), reason: 'it was still waiting: the PC never heard of it');
      more.first.cancel();
      expect(jsonDecode(main.last), {'type': 'cancel', 'id': more.first.id});
      for (final read in [video, length, ...more]) {
        read.future.ignore();
      }
      reader.close();
    });

    test('a read that finished keeps neither its reply nor a timer', () async {
      final reader = MediaReader(send: (_) {}, timeout: const Duration(milliseconds: 50));
      final read = reader.read('file/a', 0, 10);
      reader.onBinary(frame(read.id, 0, 10, 100, List.filled(10, 1)));
      expect((await read.future).bytes, List.filled(10, 1));
      // Its timer is gone with it: nothing fires later, and nothing fails a read that already ended.
      await Future<void>.delayed(const Duration(milliseconds: 120));
      final slow = reader.read('file/a', 10, 10);
      await expectLater(slow.future, throwsA(isA<MediaReadException>().having((e) => e.code, 'code', 'timeout')));
      reader.close();
    });

    test('a media link that carries less gets fewer of the reads', () {
      var now = DateTime(2026);
      withClock(Clock(() => now), () {
        final one = <String>[], two = <String>[];
        final reader = MediaReader(send: (_) {}, window: 8);
        reader.addLane(1, one.add);
        reader.addLane(2, two.add);
        // One read each, while nothing is known of either.
        final fast = reader.read('file/a', 0, 64000), slow = reader.read('file/a', 64000, 64000);
        expect((one.length, two.length), (1, 1));
        // The first arrives in a second, the second takes eight: frames of one reply, a steady time apart.
        void arrive(MediaRead read, int frames, Duration apart) {
          final size = 64000 ~/ frames;
          for (var i = 0; i < frames; i++) {
            if (i > 0) now = now.add(apart);
            reader.onBinary(frame(read.id, i * size, 64000, 1 << 20, List.filled(size, 1)));
          }
        }

        arrive(fast, 8, const Duration(milliseconds: 125));
        arrive(slow, 8, const Duration(seconds: 1));
        // The next ones go where they would arrive soonest: mostly on the fast one, some on the slow one once the fast
        // one has enough waiting.
        final next = [for (var i = 0; i < 9; i++) reader.read('file/a', 128000 + i * 64000, 64000)];
        expect(one.length - 1, greaterThan(two.length - 1));
        expect(one.length - 1, 8, reason: 'eight on the one eight times as fast');
        expect(two.length - 1, 1);
        // A media link not heard from for a while is tried again as if it were the fastest.
        now = now.add(const Duration(seconds: 20));
        for (final read in next) {
          read.future.ignore();
          read.cancel();
        }
        final again = [reader.read('file/a', 0, 64000), reader.read('file/a', 64000, 64000)];
        expect((one.where((s) => s.contains('"read"')).length, two.where((s) => s.contains('"read"')).length), (10, 3));
        for (final read in again) {
          read.future.ignore();
        }
        reader.close();
      });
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
      final proxy = MediaProxy(reader: () => pc.reader, chunk: 128000, readAhead: 0);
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

    group('the pieces of a conversion', () {
      const stream = StreamInfo(id: 'v', title: 'V', hls: true, streamId: 's1', segments: 40, segmentMs: 4000, durationMs: 160000);
      Map<String, Uint8List> pieces() => {for (var i = 0; i < 40; i++) 'stream/s1/$i': pattern(300000 + i)};

      // Lets what is on its way arrive: reads go out and are answered over several turns.
      Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 50));

      test('after the one the player asked for are read ahead of it, and given without asking the PC again', () async {
        final pc = FakePc(pieces());
        final proxy = MediaProxy(reader: () => pc.reader, chunk: 128000);
        addTearDown(proxy.dispose);
        final uri = await proxy.open(stream);
        expect((await get(uri.resolve('p/2.ts'))).$3, pc.resources['stream/s1/2']);
        await settle();
        // The four after it are here, and no more.
        expect([for (var i = 0; i < 9; i++) proxy.hasPiece(uri, i)], [false, false, true, true, true, true, true, false, false]);
        // The next one is answered from them, and the one after those is read meanwhile.
        final (status, headers, body) = await get(uri.resolve('p/3.ts'));
        expect((status, headers['content-length']), (200, '300003'));
        expect(body, pc.resources['stream/s1/3']);
        expect(pc.reads('stream/s1/3').map((m) => m['offset']), [0, 128000, 256000], reason: 'read once');
        await settle();
        expect(proxy.hasPiece(uri, 7), isTrue);
        expect(proxy.hasPiece(uri, 8), isFalse);
      });

      test('none are read ahead when told so', () async {
        final pc = FakePc(pieces());
        final proxy = MediaProxy(reader: () => pc.reader, chunk: 128000, readAhead: 0);
        addTearDown(proxy.dispose);
        final uri = await proxy.open(stream);
        expect((await get(uri.resolve('p/2.ts'))).$3, pc.resources['stream/s1/2']);
        await settle();
        expect(pc.reads('stream/s1/3'), isEmpty);
      });

      test('the one the player waits for is read before its length is known; the next waits for that', () async {
        final pc = FakePc(pieces())
          ..hold('stream/s1/5')
          ..hold('stream/s1/6');
        final proxy = MediaProxy(reader: () => pc.reader, chunk: 128000, ahead: 6);
        addTearDown(proxy.dispose);
        final uri = await proxy.open(stream);
        final asked = get(uri.resolve('p/5.ts'));
        await settle();
        // The PC is still converting it: three reads of it are out (half of the six that may be in flight), and none
        // of the pieces after it, which the PC answers after these on the same channel.
        expect(pc.reads('stream/s1/5').map((m) => m['offset']), [0, 128000, 256000]);
        expect(pc.reads('stream/s1/6'), isEmpty);
        pc.release('stream/s1/5');
        expect((await asked).$3, pc.resources['stream/s1/5']);
        await settle();
        // Its length known, the next one's turn: as much of it as this one was long. The one after waits again.
        expect(pc.reads('stream/s1/6').map((m) => m['offset']), [0, 128000, 256000]);
        expect(pc.reads('stream/s1/7'), isEmpty);
        pc.release('stream/s1/6');
        await settle();
        expect(pc.reads('stream/s1/7'), isNotEmpty);
        expect(proxy.hasPiece(uri, 9), isTrue);
      });

      test('a read past the end of a piece shorter than the last one changes nothing', () async {
        final pc = FakePc({...pieces(), 'stream/s1/1': pattern(1000)});
        final proxy = MediaProxy(reader: () => pc.reader, chunk: 128000);
        addTearDown(proxy.dispose);
        final uri = await proxy.open(stream);
        expect((await get(uri.resolve('p/0.ts'))).$3, pc.resources['stream/s1/0']);
        final (status, headers, body) = await get(uri.resolve('p/1.ts'));
        expect((status, headers['content-length']), (200, '1000'));
        expect(body, pattern(1000));
        await settle();
        expect(proxy.hasPiece(uri, 2), isTrue);
      });

      test('reaches the player as it arrives', () async {
        // A PC answered by hand: the first read of the piece, and later the rest.
        final sent = <Map<String, dynamic>>[];
        final reader = MediaReader(send: (text) => sent.add(jsonDecode(text) as Map<String, dynamic>));
        final proxy = MediaProxy(reader: () => reader, chunk: 100000, readAhead: 0);
        addTearDown(proxy.dispose);
        final uri = await proxy.open(stream);
        final piece = pattern(250000);
        void answer(Map<String, dynamic> read) {
          final at = read['offset'] as int;
          final part = piece.sublist(at.clamp(0, piece.length), (at + (read['count'] as int)).clamp(0, piece.length));
          reader.onBinary(frame(read['id'] as int, 0, part.length, piece.length, part));
        }

        final socket = await Socket.connect(InternetAddress.loopbackIPv4, uri.port);
        addTearDown(socket.destroy);
        socket.write('GET ${uri.resolve('p/4.ts').path} HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n');
        final received = BytesBuilder();
        final done = Completer<void>();
        socket.listen(received.add, onDone: done.complete);
        await settle();
        final reads = sent.where((m) => m['type'] == 'read').toList();
        expect(reads.map((m) => m['offset']), [0, 100000, 200000]);
        answer(reads[0]);
        await settle();
        // The headers, with the length the first reply told, and the first 100000 bytes; the rest hasn't arrived.
        final head = utf8.decode(received.toBytes().sublist(0, 400), allowMalformed: true);
        expect(head, startsWith('HTTP/1.1 200'));
        expect(head.toLowerCase(), contains('content-length: 250000'));
        final headerEnd = head.indexOf('\r\n\r\n') + 4;
        expect(received.length - headerEnd, 100000);
        // The third arrives before the second: the player still gets them in order.
        answer(reads[2]);
        await settle();
        expect(received.length - headerEnd, 100000);
        answer(reads[1]);
        await done.future;
        expect(received.toBytes().sublist(headerEnd), piece);
      });

      test('read ahead are let go when the player moves elsewhere', () async {
        final pc = FakePc(pieces())..hold('stream/s1/3');
        final proxy = MediaProxy(reader: () => pc.reader, chunk: 128000);
        addTearDown(proxy.dispose);
        final uri = await proxy.open(stream);
        expect((await get(uri.resolve('p/2.ts'))).$3, pc.resources['stream/s1/2']);
        await settle();
        final waiting = pc.reads('stream/s1/3').map((m) => m['id']).toSet();
        expect(waiting, isNotEmpty);
        // A seek: the reads of what was ahead of the old place are canceled, and the pieces ahead of the new one read.
        expect((await get(uri.resolve('p/20.ts'))).$3, pc.resources['stream/s1/20']);
        await settle();
        expect(pc.sent.where((m) => m['type'] == 'cancel').map((m) => m['id']).toSet(), containsAll(waiting));
        expect(proxy.hasPiece(uri, 24), isTrue);
        pc.release('stream/s1/3');
        await settle();
        expect(proxy.hasPiece(uri, 3), isFalse);
      });

      for (final links in [0, 2]) {
        test('a player that hangs up before a piece starts arriving gets the next piece it asks for ($links media links)', () async {
          final pc = FakePc(pieces())..hold('stream/s1/5');
          for (var number = 1; number <= links; number++) {
            pc.addLink(number);
          }
          final proxy = MediaProxy(reader: () => pc.reader, chunk: 128000);
          addTearDown(proxy.dispose);
          final uri = await proxy.open(stream);
          // The PC is still converting piece 5: the player asks for it, then seeks on before any of it came.
          final socket = await Socket.connect(InternetAddress.loopbackIPv4, uri.port);
          socket.write('GET ${uri.resolve('p/5.ts').path} HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n');
          await settle();
          expect(pc.reads('stream/s1/5'), isNotEmpty);
          socket.destroy();
          await settle();
          // The piece it left no longer comes first: the one it asks for now is read, and the reads of the other, which
          // the PC still holds, are canceled.
          final next = await get(uri.resolve('p/20.ts')).timeout(const Duration(seconds: 2));
          expect(next.$3, pc.resources['stream/s1/20']);
          final canceled = pc.sent.where((m) => m['type'] == 'cancel').map((m) => m['id']).toSet();
          expect(pc.reads('stream/s1/5').map((m) => m['id']).toSet().difference(canceled), isEmpty);
          await settle();
          expect(proxy.hasPiece(uri, 24), isTrue);
        });
      }

      test('a piece still being read answers a range, a range past its end, and a question about it without its bytes', () async {
        final pc = FakePc(pieces())..hold('stream/s1/5');
        final proxy = MediaProxy(reader: () => pc.reader, chunk: 128000, readAhead: 0);
        addTearDown(proxy.dispose);
        final uri = await proxy.open(stream);
        final piece = pc.resources['stream/s1/5']!;
        final part = get(uri.resolve('p/5.ts'), range: 'bytes=200000-299999');
        final beyond = get(uri.resolve('p/5.ts'), range: 'bytes=300005-');
        final headRequest = http.openUrl('HEAD', uri.resolve('p/5.ts')).then((request) => request.close());
        await settle();
        pc.release('stream/s1/5');
        final (status, headers, body) = await part;
        expect((status, headers['content-range'], headers['content-length']), (206, 'bytes 200000-299999/300005', '100000'));
        expect(body, piece.sublist(200000, 300000));
        final (past, pastHeaders, _) = await beyond;
        expect((past, pastHeaders['content-range']), (416, 'bytes */300005'));
        final head = await headRequest;
        expect((head.statusCode, head.headers.value('content-length'), head.headers.value('accept-ranges')), (200, '300005', 'bytes'));
        expect(await head.fold<int>(0, (sum, chunk) => sum + chunk.length), 0);
      });

      test('a player about to open gets the first two at once, then the ones where it starts', () async {
        final pc = FakePc(pieces())
          ..hold('stream/s1/0')
          ..hold('stream/s1/1');
        final proxy = MediaProxy(reader: () => pc.reader, chunk: 128000);
        addTearDown(proxy.dispose);
        final uri = await proxy.open(stream);
        // It will start at 1:21, in piece 20. libmpv reads the first two pieces first, wherever it opens.
        proxy.startingAt(uri, 81000);
        await settle();
        expect(pc.reads('stream/s1/0'), isNotEmpty);
        expect(pc.reads('stream/s1/1'), isNotEmpty, reason: "with the first one's, not after it");
        expect(pc.reads('stream/s1/20'), isEmpty, reason: 'the PC converts the first two first');
        pc.release('stream/s1/0');
        await settle();
        expect(pc.reads('stream/s1/20'), isEmpty);
        pc.release('stream/s1/1');
        await settle();
        // The PC has both: the piece it starts at, and those after it, without the player having asked for any.
        expect([for (final i in [0, 1, 2, 20, 21, 24, 25]) proxy.hasPiece(uri, i)], [true, true, false, true, true, true, false]);
        // The player reading the first two doesn't move what is read ahead to them.
        final before = pc.sent.length;
        expect((await get(uri.resolve('p/0.ts'))).$3, pc.resources['stream/s1/0']);
        expect((await get(uri.resolve('p/1.ts'))).$3, pc.resources['stream/s1/1']);
        await settle();
        expect(pc.sent.length, before);
        expect(proxy.hasPiece(uri, 2), isFalse);
        expect(proxy.hasPiece(uri, 20), isTrue);
      });

      test('a player starting at the beginning has its first pieces on the way before it asks', () async {
        final pc = FakePc(pieces());
        final proxy = MediaProxy(reader: () => pc.reader, chunk: 128000);
        addTearDown(proxy.dispose);
        final uri = await proxy.open(stream);
        proxy.startingAt(uri, 0);
        await settle();
        expect([for (var i = 0; i < 6; i++) proxy.hasPiece(uri, i)], [true, true, true, true, true, false]);
      });

      test("with media links open, the length of a piece nobody waits for is asked on the link's own channel", () async {
        final pc = FakePc(pieces())
          ..addLink(1)
          ..addLink(2)
          ..hold('stream/s1/6')
          ..hold('stream/s1/7');
        final proxy = MediaProxy(reader: () => pc.reader, chunk: 128000, linkChunk: 64000, linkAhead: 4);
        addTearDown(proxy.dispose);
        final uri = await proxy.open(stream);
        expect((await get(uri.resolve('p/5.ts'))).$3, pc.resources['stream/s1/5']);
        await settle();
        // The piece the player waited for went out on the media links, in the shorter reads used over them.
        expect(pc.reads('stream/s1/5').map((m) => m['on']).toSet(), {1, 2});
        expect(pc.reads('stream/s1/5').map((m) => m['count']).toSet().difference({64000, 300005 % 64000}), isEmpty);
        // The PC is still converting the next two: one byte of each is asked on the link's own channel, where the PC
        // holding them holds up nothing, and none of either on a media link.
        for (final held in ['stream/s1/6', 'stream/s1/7']) {
          expect(pc.reads(held), hasLength(1));
          expect(pc.reads(held).single, containsPair('on', 'link'));
          expect((pc.reads(held).single['offset'], pc.reads(held).single['count']), (0, 1));
        }
        // Converted, their lengths arrive and they are read on the media links.
        pc.release('stream/s1/6');
        pc.release('stream/s1/7');
        await settle();
        expect(pc.reads('stream/s1/6').skip(1).map((m) => m['on']).toSet(), {1, 2});
        expect([for (var i = 6; i < 11; i++) proxy.hasPiece(uri, i)], [true, true, true, true, false]);
        // The player gets one of them whole.
        expect((await get(uri.resolve('p/6.ts'))).$3, pc.resources['stream/s1/6']);
      });

      test('with every place taken by the first two pieces, the PC still hears at once where the video starts', () async {
        // A PC answered by hand, with two media links: four reads may be in flight.
        final sent = <(Object, Map<String, dynamic>)>[];
        final reader = MediaReader(send: (text) => sent.add(('link', jsonDecode(text) as Map<String, dynamic>)));
        for (final number in [1, 2]) {
          reader.addLane(number, (text) => sent.add((number, jsonDecode(text) as Map<String, dynamic>)));
        }
        final proxy = MediaProxy(reader: () => reader, chunk: 128000, linkChunk: 64000, linkAhead: 2);
        addTearDown(proxy.dispose);
        final uri = await proxy.open(stream);
        List<(Object, Map<String, dynamic>)> reads(int piece) => [
          for (final (on, message) in sent)
            if (message['type'] == 'read' && message['resource'] == 'stream/s1/$piece') (on, message),
        ];
        void answer(Map<String, dynamic> read, int length) {
          final at = read['offset'] as int;
          final size = ((at + (read['count'] as int)).clamp(0, length) - at).clamp(0, length);
          reader.onBinary(frame(read['id'] as int, 0, size, length, List.filled(size, 1)));
        }

        // It will start in piece 20. The first two pieces are long: more reads than may be in flight.
        proxy.startingAt(uri, 81000);
        await settle();
        expect(reads(0).map((r) => r.$2['offset']), [0, 64000]);
        expect(reads(1).map((r) => r.$2['offset']), [0]);
        expect(reads(20), isEmpty);
        answer(reads(0).first.$2, 300000);
        await settle();
        answer(reads(1).first.$2, 300001);
        await settle();
        // Both lengths known, the rest of the first piece has every place on the media links. The piece the video
        // starts at is asked for all the same, with one byte on the link's own channel: the PC starts converting there
        // while the first two pieces arrive, rather than after them.
        expect(reads(0).where((r) => r.$1 != 'link').length + reads(1).where((r) => r.$1 != 'link').length, greaterThanOrEqualTo(5));
        expect(reads(20), hasLength(1));
        expect(reads(20).single.$1, 'link');
        expect((reads(20).single.$2['offset'], reads(20).single.$2['count']), (0, 1));
        // And so are the pieces after it, none of them on a media link.
        expect(reads(21).map((r) => r.$1), ['link']);
        expect(reads(24).map((r) => r.$1), ['link']);
      });

      test('a conversion the PC let go of is reported for the piece the player asked for, not for those read ahead', () async {
        final pc = FakePc({'stream/s1/2': pattern(300002)});
        final lost = <StreamInfo>[];
        final proxy = MediaProxy(reader: () => pc.reader, chunk: 128000, onLost: lost.add);
        addTearDown(proxy.dispose);
        final uri = await proxy.open(stream);
        // Piece 2 is here; the PC has none of those after it.
        expect((await get(uri.resolve('p/2.ts'))).$3, pc.resources['stream/s1/2']);
        await settle();
        expect(lost, isEmpty, reason: 'nobody asked for the pieces read ahead');
        // One failed read says so for all of them: they aren't each asked for in turn.
        expect(pc.sent.where((m) => m['type'] == 'read' && m['resource'] != 'stream/s1/2').map((m) => m['resource']).toSet(), {'stream/s1/3'});
        expect((await get(uri.resolve('p/3.ts'))).$1, 502);
        expect(lost, [stream]);
      });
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
