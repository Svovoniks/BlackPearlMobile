import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:blackpearl_mobile/playback/file_index.dart';
import 'package:blackpearl_mobile/playback/media_proxy.dart';
import 'package:blackpearl_mobile/protocol/library.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_pc.dart';

// ---- Files made by hand, as small as their formats allow ----

List<int> _u32(int value) => [value >> 24 & 0xFF, value >> 16 & 0xFF, value >> 8 & 0xFF, value & 0xFF];

/// An MP4 box: its size, its name and what it holds.
List<int> box(String name, List<int> data) => [..._u32(8 + data.length), ...name.codeUnits, ...data];

/// A track header, for a picture [width] by [height] ([turned]: shown on its side).
List<int> tkhd(int width, int height, {bool turned = false, int version = 0}) => box('tkhd', [
  version, 0, 0, 7,
  // Times, the track's number, 4 unused bytes and its length.
  ...List.filled(version == 1 ? 32 : 20, 0),
  // 8 unused bytes, layer, group, volume, 2 unused bytes.
  ...List.filled(16, 0),
  ...(turned ? [..._u32(0), ..._u32(0x10000), ..._u32(0), ..._u32(0xFFFF0000), ..._u32(0), ..._u32(0)] : [..._u32(0x10000), ..._u32(0), ..._u32(0), ..._u32(0), ..._u32(0x10000), ..._u32(0)]),
  ..._u32(0), ..._u32(0), ..._u32(0x40000000),
  ..._u32(width << 16), ..._u32(height << 16),
]);

List<int> moov(List<List<int>> tracks) => box('moov', [...box('mvhd', List.filled(100, 0)), for (final track in tracks) ...box('trak', [...track, ...box('mdia', List.filled(40, 1))])]);

/// A Matroska element: its id, its size (in [sizeBytes] bytes) and what it holds.
List<int> element(int id, List<int> data, {int sizeBytes = 4}) {
  final idBytes = [
    for (var shift = 24; shift >= 0; shift -= 8)
      if (id >> shift != 0) id >> shift & 0xFF,
  ];
  final size = [for (var i = sizeBytes - 1; i >= 0; i--) data.length >> (8 * i) & 0xFF];
  size[0] |= 0x80 >> (sizeBytes - 1);
  return [...idBytes, ...size, ...data];
}

List<int> number(int id, int value, {int bytes = 4}) => element(id, [for (var i = bytes - 1; i >= 0; i--) value >> (8 * i) & 0xFF], sizeBytes: 1);

const _ebmlHeader = 0x1A45DFA3, _segment = 0x18538067, _seekHead = 0x114D9B74, _seek = 0x4DBB, _seekId = 0x53AB, _seekPosition = 0x53AC;
const _info = 0x1549A966, _tracks = 0x1654AE6B, _entry = 0xAE, _type = 0x83, _video = 0xE0, _cues = 0x1C53BB6B, _tags = 0x1254C367, _cluster = 0x1F43B675;

/// The start of a Matroska file whose list says where [places] are (an element's id to its place in the segment), with
/// one video track of [width] by [height] pixels, shown as [shown] when that is given.
Uint8List matroska({Map<int, int> places = const {}, int width = 1920, int height = 1080, (int, int)? shown, bool video = true}) {
  final seeks = [
    for (final MapEntry(:key, :value) in places.entries) ...element(_seek, [...element(_seekId, _u32(key), sizeBytes: 1), ...number(_seekPosition, value)]),
  ];
  final picture = element(_video, [
    ...number(0xB0, width),
    ...number(0xBA, height),
    if (shown != null) ...[...number(0x54B0, shown.$1), ...number(0x54BA, shown.$2)],
  ]);
  final tracks = element(_tracks, [
    ...element(_entry, [...number(_type, 2, bytes: 1), ...element(0xE1, List.filled(8, 0))]),
    if (video) ...element(_entry, [...number(_type, 1, bytes: 1), ...picture]),
  ]);
  final body = [...element(_seekHead, seeks), ...element(0xEC, List.filled(20, 0)), ...element(_info, List.filled(30, 0)), ...tracks, ...element(_cluster, List.filled(64, 7))];
  return Uint8List.fromList([
    ...element(_ebmlHeader, List.filled(12, 0)),
    // A segment whose length the file doesn't say, as a file written in one pass has.
    ...[_segment >> 24, _segment >> 16 & 0xFF, _segment >> 8 & 0xFF, _segment & 0xFF, 0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF],
    ...body,
  ]);
}

/// Where a segment's places are counted from in [matroska]'s files.
const int segmentStart = 4 + 4 + 12 + 4 + 8;

void main() {
  group('where a file keeps its index', () {
    test('an MP4 written in one pass keeps it after the video', () {
      final head = Uint8List.fromList([...box('ftyp', List.filled(16, 0)), ...box('free', List.filled(8, 0)), ..._u32(5000000), ...'mdat'.codeUnits, ...List.filled(200, 9)]);
      expect(indexPlace(head, 5100000), (offset: 24 + 16 + 5000000, length: 5100000 - (24 + 16 + 5000000), mp4: true));
      // As much as is read ahead at most.
      expect(indexPlace(head, 5040040 + 3 * indexReadAhead)!.length, indexReadAhead);
      // Video that runs to the end of what was sent has nothing after it.
      expect(indexPlace(head, 5000040), isNull);
    });

    test('an MP4 with video longer than 4 GB says so in 8 bytes', () {
      final head = Uint8List.fromList([...box('ftyp', List.filled(16, 0)), ..._u32(1), ...'mdat'.codeUnits, ..._u32(1), ..._u32(0x10), ...List.filled(64, 9)]);
      expect(indexPlace(head, 0x200000000)!.offset, 24 + 0x100000010);
    });

    test('an MP4 made for streaming keeps it at the start: nothing to read ahead', () {
      final head = Uint8List.fromList([...box('ftyp', List.filled(16, 0)), ...moov([tkhd(1280, 720)]), ...box('mdat', List.filled(300, 9))]);
      expect(indexPlace(head, head.length), isNull);
    });

    test('a Matroska file lists where its index and tags are', () {
      final head = matroska(places: {_info: 60, _tracks: 100, _cues: 900000, _tags: 950000});
      expect(indexPlace(head, 1000000), (offset: segmentStart + 900000, length: 1000000 - segmentStart - 900000, mp4: false));
    });

    test('a Matroska file with its index before the video has nothing to read ahead', () {
      expect(indexPlace(matroska(places: {_info: 60, _cues: 4000}), 1000000), isNull);
      expect(indexPlace(matroska(), 1000000), isNull);
    });

    test('anything else has none, and neither has a file cut short', () {
      expect(indexPlace(pattern(4096), 1000000), isNull);
      expect(indexPlace(Uint8List(0), 1000000), isNull);
      final head = matroska(places: {_cues: 900000});
      for (var length = 1; length < 60; length += 7) {
        expect(indexPlace(Uint8List.sublistView(head, 0, length), 1000000), isNull, reason: '$length bytes');
      }
    });
  });

  group('the size of the picture', () {
    test("a Matroska file's video track says it", () {
      expect(matroskaPictureSize(matroska(width: 1888, height: 1080)), (1888, 1080));
      // Shown as its pixels are: the same shape.
      expect(matroskaPictureSize(matroska(width: 1920, height: 1080, shown: (16, 9))), (1920, 1080));
    });

    test("a picture that isn't simply its pixels, or no picture at all, has no size to go by", () {
      expect(matroskaPictureSize(matroska(width: 720, height: 480, shown: (853, 480))), isNull);
      expect(matroskaPictureSize(matroska(video: false)), isNull);
      expect(matroskaPictureSize(pattern(4096)), isNull);
      final head = matroska();
      // The start of the file, not reaching the end of the tracks.
      expect(matroskaPictureSize(Uint8List.sublistView(head, 0, head.length - 90)), isNull);
    });

    test("an MP4's first track says it, where its index starts", () {
      expect(mp4PictureSize(Uint8List.fromList(moov([tkhd(1888, 1080)]))), (1888, 1080));
      expect(mp4PictureSize(Uint8List.fromList(moov([tkhd(1280, 720, version: 1)]))), (1280, 720));
      // Other boxes before the index, as in a file made for streaming.
      final file = Uint8List.fromList([...box('ftyp', List.filled(16, 0)), ...box('free', List.filled(8, 0)), ...moov([tkhd(640, 360)])]);
      expect(mp4PictureSize(file), (640, 360));
      expect(mp4PictureSize(file, 24), (640, 360));
    });

    test('an MP4 shown turned, with its sound first, or cut short has none to go by', () {
      expect(mp4PictureSize(Uint8List.fromList(moov([tkhd(1920, 1080, turned: true)]))), isNull);
      expect(mp4PictureSize(Uint8List.fromList(moov([tkhd(0, 0), tkhd(1920, 1080)]))), isNull);
      final index = Uint8List.fromList(moov([tkhd(1920, 1080)]));
      expect(mp4PictureSize(Uint8List.sublistView(index, 0, 150)), isNull);
      expect(mp4PictureSize(pattern(400)), isNull);
    });
  });

  group('a file read through the proxy', () {
    late HttpClient http;
    setUp(() => http = HttpClient());
    tearDown(() => http.close(force: true));

    Future<Uint8List> get(Uri uri, String range) async {
      final request = await http.getUrl(uri);
      request.headers.set(HttpHeaders.rangeHeader, range);
      final response = await request.close();
      return (await response.fold<BytesBuilder>(BytesBuilder(), (b, chunk) => b..add(chunk))).takeBytes();
    }

    StreamInfo file(int length, [String extension = '.mkv']) => StreamInfo(id: 'v', title: 'V', hls: false, resource: 'file/v', length: length, extension: extension);
    int asked(FakePc pc) => pc.reads('file/v').fold(0, (sum, read) => sum + (read['count'] as int));

    test('what the player read is kept: going back asks the PC for nothing', () async {
      final video = pattern(40000);
      final pc = FakePc({'file/v': video});
      final proxy = MediaProxy(reader: () => pc.reader, chunk: 4000, blockSize: 1000, headBytes: 0);
      addTearDown(proxy.dispose);
      final uri = await proxy.open(file(40000));
      expect(pc.reads('file/v'), isEmpty, reason: 'nothing is read ahead when told so');
      expect(await get(uri, 'bytes=10500-17499'), video.sublist(10500, 17500));
      final before = pc.reads('file/v').length;
      expect(await get(uri, 'bytes=10000-12999'), video.sublist(10000, 13000));
      expect(await get(uri, 'bytes=16000-17400'), video.sublist(16000, 17401));
      expect(pc.reads('file/v').length, before);
      // The file's last block is shorter than the others.
      expect(await get(uri, 'bytes=39500-'), video.sublist(39500));
      expect(await get(uri, 'bytes=39900-39999'), video.sublist(39900));
    });

    test('no more is kept than the budget; what went is read again', () async {
      final video = pattern(40000);
      final pc = FakePc({'file/v': video});
      final proxy = MediaProxy(reader: () => pc.reader, chunk: 4000, blockSize: 1000, headBytes: 0, fileBudget: 8000);
      addTearDown(proxy.dispose);
      final uri = await proxy.open(file(40000));
      expect(await get(uri, 'bytes=0-29999'), video.sublist(0, 30000));
      final before = pc.reads('file/v').length;
      expect(await get(uri, 'bytes=0-999'), video.sublist(0, 1000));
      expect(pc.reads('file/v').length, greaterThan(before));
    });

    test('the start of a file is read as it opens, before the player asks; more of it for a video that starts at its beginning', () async {
      final video = pattern(400000);
      for (final (fromStart, most) in [(false, 8000), (true, 32000)]) {
        final pc = FakePc({'file/v': video});
        final proxy = MediaProxy(reader: () => pc.reader, chunk: 4000, blockSize: 1000, headBytes: 8000);
        addTearDown(proxy.dispose);
        final uri = await proxy.open(file(400000), fromStart: fromStart);
        await pumpEventQueue();
        final reads = pc.reads('file/v');
        expect(reads.first, containsPair('offset', 0));
        expect(reads.first, containsPair('count', 1000), reason: 'a short first read, so the first bytes are here soonest');
        expect(asked(pc), most);
        expect(await get(uri, 'bytes=0-${most - 1}'), video.sublist(0, most));
        expect(asked(pc), most, reason: 'the player got it from here');
      }
    });

    test("an MP4's index is read as soon as its start says where it is, and says how large the picture is", () async {
      final index = moov([tkhd(1888, 1080)]);
      final video = Uint8List.fromList([...box('ftyp', List.filled(16, 0)), ...box('mdat', List.filled(60000, 9)), ...index, ...box('free', List.filled(3000, 0))]);
      final pc = FakePc({'file/v': video});
      final proxy = MediaProxy(reader: () => pc.reader, chunk: 4000, blockSize: 1000, headBytes: 2000);
      addTearDown(proxy.dispose);
      final uri = await proxy.open(file(video.length, '.mp4'));
      expect(await proxy.pictureSize(uri), (1888, 1080));
      await pumpEventQueue();
      final at = 24 + 60008;
      final offsets = pc.reads('file/v').map((read) => read['offset'] as int).toList();
      expect(offsets.indexOf(at ~/ 1000 * 1000), 2, reason: "right after the file's first two blocks: $offsets");
      final before = pc.reads('file/v').length;
      // As libmpv does: the start, then the index to the end of the file.
      expect(await get(uri, 'bytes=0-1999'), video.sublist(0, 2000));
      expect(await get(uri, 'bytes=$at-'), video.sublist(at));
      expect(pc.reads('file/v').length, before);
    });

    test("a Matroska file's start says how large its picture is, and where its index is", () async {
      final head = matroska(places: {_cues: 70000}, width: 1280, height: 720);
      final video = Uint8List.fromList([...head, ...pattern(80000 - head.length)]);
      final pc = FakePc({'file/v': video});
      final proxy = MediaProxy(reader: () => pc.reader, chunk: 4000, blockSize: 1000, headBytes: 2000);
      addTearDown(proxy.dispose);
      final uri = await proxy.open(file(video.length));
      expect(await proxy.pictureSize(uri), (1280, 720));
      await pumpEventQueue();
      expect(pc.reads('file/v').map((read) => read['offset']), contains((segmentStart + 70000) ~/ 1000 * 1000));
    });

    test("a file that doesn't say how large its picture is, or can't be read, isn't waited for", () async {
      final pc = FakePc({'file/v': pattern(50000)});
      final proxy = MediaProxy(reader: () => pc.reader, chunk: 4000, blockSize: 1000, headBytes: 2000);
      addTearDown(proxy.dispose);
      expect(await proxy.pictureSize(await proxy.open(file(50000))).timeout(const Duration(seconds: 1)), isNull);
      final gone = FakePc({});
      final other = MediaProxy(reader: () => gone.reader, chunk: 4000, blockSize: 1000, headBytes: 2000);
      addTearDown(other.dispose);
      expect(await other.pictureSize(await other.open(file(50000))).timeout(const Duration(seconds: 1)), isNull);
      // Nothing read ahead: nothing to go by, at once.
      final none = MediaProxy(reader: () => pc.reader, headBytes: 0);
      addTearDown(none.dispose);
      expect(await none.pictureSize(await none.open(file(50000))).timeout(const Duration(seconds: 1)), isNull);
    });

    test('a request starts with little in flight, and gets more as the player takes what it asked for', () async {
      final video = pattern(400000);
      final pc = FakePc({'file/v': video})..hold('file/v');
      final proxy = MediaProxy(reader: () => pc.reader, chunk: 4000, ahead: 6, blockSize: 1000, headBytes: 0, startAhead: 2);
      addTearDown(proxy.dispose);
      final uri = await proxy.open(file(400000));
      final body = get(uri, 'bytes=100000-');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(asked(pc), 2000, reason: 'two blocks until the PC has answered');
      pc.release('file/v');
      expect(await body, video.sublist(100000));
      // In whole reads once it is under way, as few as hold what is in flight.
      final counts = pc.reads('file/v').map((read) => read['count'] as int).toList();
      expect(counts.where((count) => count == 4000).length, greaterThan(counts.length * 0.8), reason: '$counts');
    });

    test('what a player that leaves had on its way is let go a moment later, unless it comes back for it', () async {
      final video = pattern(400000);
      Future<(FakePc, MediaProxy, Uri)> left() async {
        final pc = FakePc({'file/v': video})..hold('file/v');
        final proxy = MediaProxy(reader: () => pc.reader, chunk: 4000, blockSize: 1000, headBytes: 0, leftBehind: const Duration(milliseconds: 150));
        addTearDown(proxy.dispose);
        final uri = await proxy.open(file(400000));
        final socket = await Socket.connect(InternetAddress.loopbackIPv4, uri.port);
        socket.write('GET ${uri.path} HTTP/1.1\r\nHost: 127.0.0.1\r\nRange: bytes=50000-\r\n\r\n');
        await socket.flush();
        await Future<void>.delayed(const Duration(milliseconds: 50));
        socket.destroy();
        await Future<void>.delayed(const Duration(milliseconds: 30));
        return (pc, proxy, uri);
      }

      int canceled(FakePc pc) => pc.sent.where((message) => message['type'] == 'cancel').length;
      // It comes back for the same place: the read goes on, and answers it.
      final (pc, _, uri) = await left();
      expect(canceled(pc), 0);
      final reads = pc.reads('file/v').length;
      final body = get(uri, 'bytes=50000-51999');
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(canceled(pc), 0);
      expect(pc.reads('file/v').length, reads, reason: 'nothing is asked for twice');
      pc.release('file/v');
      expect(await body, video.sublist(50000, 52000));
      // It doesn't: the PC is told to stop.
      final (other, _, _) = await left();
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(canceled(other), greaterThan(0));
    });

    test('until the player has gone to where the video starts, a quarter as much is in flight behind it', () async {
      final video = pattern(400000);
      Future<int> inFlight({required bool fromStart, bool playing = false}) async {
        final pc = FakePc({'file/v': video});
        final proxy = MediaProxy(reader: () => pc.reader, chunk: 4000, ahead: 6, blockSize: 1000, headBytes: 1000);
        addTearDown(proxy.dispose);
        final uri = await proxy.open(file(400000), fromStart: fromStart);
        if (playing) proxy.playing(uri);
        // The player reads the file's start for a while; then the PC stops answering, and what the proxy still asks
        // for is what it keeps in flight ahead of the player.
        final socket = await Socket.connect(InternetAddress.loopbackIPv4, uri.port);
        socket.write('GET ${uri.path} HTTP/1.1\r\nHost: 127.0.0.1\r\nRange: bytes=0-\r\n\r\n');
        var taken = 0;
        final enough = Completer<void>();
        final reading = socket.listen((data) {
          taken += data.length;
          if (taken >= 60000 && !enough.isCompleted) enough.complete();
        });
        await enough.future;
        pc.hold('file/v');
        final before = asked(pc);
        await Future<void>.delayed(const Duration(milliseconds: 250));
        final ahead = asked(pc) - before;
        await reading.cancel();
        socket.destroy();
        return ahead;
      }

      final resuming = await inFlight(fromStart: false), starting = await inFlight(fromStart: true);
      expect(resuming, inInclusiveRange(4000, 8000), reason: '$resuming bytes ahead of the player before it jumps');
      expect(starting, greaterThanOrEqualTo(12000), reason: '$starting bytes ahead of a player that plays on');
      // A video left in its first seconds starts within the file's start: once it shows, it reads on as any other.
      expect(await inFlight(fromStart: false, playing: true), greaterThanOrEqualTo(12000));
    });
  });
}
