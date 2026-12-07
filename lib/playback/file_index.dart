import 'dart:typed_data';

/// Where a player goes next once it has the start of a video file: to the part that says where everything else is,
/// when that isn't at the start. An MP4 written in one pass keeps it (`moov`) after the video; a Matroska file often
/// keeps its index (Cues) and tags at the end. The proxy reads that part while the player is still busy with the
/// start, instead of a round trip to the PC later.
///
/// [head] is the start of the file, [length] the whole file's. Null when the file is neither, when the part is at the
/// start (as in an MP4 made for streaming), or when [head] is too short to say.
///
/// `mp4`: the part is an MP4's, which starts with what [mp4PictureSize] reads.
({int offset, int length, bool mp4})? indexPlace(Uint8List head, int length) => _mp4Index(head, length) ?? _matroskaIndex(head, length);

/// As much of the part is read ahead at most; a player that needs more reads on from there.
const int indexReadAhead = 4 << 20;

({int offset, int length, bool mp4})? _place(int offset, int length, {required bool mp4}) =>
    offset <= 0 || offset >= length ? null : (offset: offset, length: length - offset < indexReadAhead ? length - offset : indexReadAhead, mp4: mp4);

// ---- MP4 and QuickTime: boxes of a 4-byte size and a 4-byte name ----

const _firstBoxes = {'ftyp', 'moov', 'mdat', 'free', 'skip', 'wide', 'pnot'};

({int offset, int length, bool mp4})? _mp4Index(Uint8List head, int length) {
  final data = ByteData.sublistView(head);
  var at = 0;
  while (at + 8 <= head.length) {
    var size = data.getUint32(at);
    final name = String.fromCharCodes(head, at + 4, at + 8);
    if (at == 0 && !_firstBoxes.contains(name)) return null;
    var header = 8;
    if (size == 1) {
      // A size too large for 32 bits follows the name.
      if (at + 16 > head.length) return null;
      size = data.getUint64(at + 8);
      header = 16;
    } else if (size == 0) {
      // The box runs to the end of the file.
      return null;
    }
    if (size < header) return null;
    if (name == 'moov') return null;
    // What follows the video is what the player reads next.
    if (name == 'mdat') return _place(at + size, length, mp4: true);
    at += size;
  }
  return null;
}

// ---- Matroska and WebM: elements of an id and a size, both of variable length ----

const _ebml = 0x1A45DFA3, _segment = 0x18538067, _seekHead = 0x114D9B74, _seek = 0x4DBB, _seekId = 0x53AB, _seekPosition = 0x53AC;
const _cluster = 0x1F43B675;
// What a player reads when it opens the file: the index, the tags, the chapters and the attachments (fonts).
const _wanted = {0x1C53BB6B, 0x1254C367, 0x1043A770, 0x1941A469};

// An element's id at [at]: its value with the length marker, and how many bytes it takes. Null past the end.
(int, int)? _id(Uint8List bytes, int at) {
  if (at >= bytes.length) return null;
  final first = bytes[at];
  final count = first >= 0x80
      ? 1
      : first >= 0x40
      ? 2
      : first >= 0x20
      ? 3
      : first >= 0x10
      ? 4
      : 0;
  if (count == 0 || at + count > bytes.length) return null;
  var value = 0;
  for (var i = 0; i < count; i++) {
    value = value << 8 | bytes[at + i];
  }
  return (value, count);
}

// An element's size at [at]: its value (-1 when the file doesn't say), and how many bytes it takes. Null past the end.
(int, int)? _size(Uint8List bytes, int at) {
  if (at >= bytes.length) return null;
  final first = bytes[at];
  if (first == 0) return null;
  var count = 1;
  while (first & (0x80 >> (count - 1)) == 0) {
    count++;
  }
  if (at + count > bytes.length) return null;
  var value = first & (0xFF >> count), unknown = value == 0xFF >> count;
  for (var i = 1; i < count; i++) {
    value = value << 8 | bytes[at + i];
    unknown = unknown && bytes[at + i] == 0xFF;
  }
  return (unknown ? -1 : value, count);
}

// The element at [at]: its id, where its data starts and how long that is (-1: not said). Null past the end.
(int, int, int)? _element(Uint8List bytes, int at) {
  final id = _id(bytes, at);
  if (id == null) return null;
  final size = _size(bytes, at + id.$2);
  if (size == null) return null;
  return (id.$1, at + id.$2 + size.$2, size.$1);
}

({int offset, int length, bool mp4})? _matroskaIndex(Uint8List head, int length) {
  final ebml = _element(head, 0);
  if (ebml == null || ebml.$1 != _ebml || ebml.$3 < 0) return null;
  final segment = _element(head, ebml.$2 + ebml.$3);
  if (segment == null || segment.$1 != _segment) return null;
  // Places in the file's own list are counted from here.
  final base = segment.$2;
  var at = base;
  while (true) {
    final element = _element(head, at);
    if (element == null) return null;
    final (id, start, size) = element;
    if (id == _cluster || size < 0) return null;
    if (id != _seekHead) {
      at = start + size;
      continue;
    }
    // The list of where the file's parts are: the first of those a player reads that lies after the video. (Those
    // before it follow the start, which the player reads on through.)
    int? first;
    var entry = start;
    final end = start + size < head.length ? start + size : head.length;
    while (entry < end) {
      final seek = _element(head, entry);
      if (seek == null || seek.$3 < 0) break;
      if (seek.$1 == _seek) {
        int? what, where;
        var field = seek.$2;
        final last = seek.$2 + seek.$3 < head.length ? seek.$2 + seek.$3 : head.length;
        while (field < last) {
          final part = _element(head, field);
          if (part == null || part.$3 < 0 || part.$2 + part.$3 > head.length || part.$3 > 8) break;
          var value = 0;
          for (var i = 0; i < part.$3; i++) {
            value = value << 8 | head[part.$2 + i];
          }
          if (part.$1 == _seekId) what = value;
          if (part.$1 == _seekPosition) where = value;
          field = part.$2 + part.$3;
        }
        if (what != null && where != null && _wanted.contains(what)) {
          final place = base + where;
          if (place > length ~/ 2 && (first == null || place < first)) first = place;
        }
      }
      entry = seek.$2 + seek.$3;
    }
    return first == null ? null : _place(first, length, mp4: false);
  }
}

// ---- The size of the picture ----
//
// media_kit gives libmpv its video output once libmpv has decoded a first picture and so knows its size: libmpv then
// starts the output and decodes that picture a second time. With the size known before the file opens, the output is
// there first and the picture is decoded once.

/// The size of the picture of a Matroska file that starts with [head], as libmpv will show it. Null when [head] isn't
/// one, doesn't reach the track's description, or the picture isn't simply its pixels (not square, cropped).
(int, int)? matroskaPictureSize(Uint8List head) {
  final ebml = _element(head, 0);
  if (ebml == null || ebml.$1 != _ebml || ebml.$3 < 0) return null;
  final segment = _element(head, ebml.$2 + ebml.$3);
  if (segment == null || segment.$1 != _segment) return null;
  var at = segment.$2;
  while (true) {
    final element = _element(head, at);
    if (element == null) return null;
    final (id, start, size) = element;
    if (id == _cluster || size < 0) return null;
    if (id != _tracks) {
      at = start + size;
      continue;
    }
    if (start + size > head.length) return null;
    for (final (entry, from, length) in _children(head, start, size)) {
      if (entry != _trackEntry) continue;
      final fields = {for (final (field, at, length) in _children(head, from, length)) field: (at, length)};
      if (_number(head, fields[_trackType]) != 1) continue;
      final video = fields[_video];
      if (video == null) return null;
      final parts = {for (final (field, at, length) in _children(head, video.$1, video.$2)) field: (at, length)};
      final width = _number(head, parts[_pixelWidth]), height = _number(head, parts[_pixelHeight]);
      if (width == null || height == null || width <= 0 || height <= 0) return null;
      final shownWidth = _number(head, parts[_displayWidth]), shownHeight = _number(head, parts[_displayHeight]);
      if ((_number(head, parts[_displayUnit]) ?? 0) != 0) return null;
      if (shownWidth != null && shownHeight != null && shownWidth * height != shownHeight * width) return null;
      if (_crops.any((crop) => (_number(head, parts[crop]) ?? 0) != 0)) return null;
      return (width, height);
    }
    return null;
  }
}

const _tracks = 0x1654AE6B, _trackEntry = 0xAE, _trackType = 0x83, _video = 0xE0;
const _pixelWidth = 0xB0, _pixelHeight = 0xBA, _displayWidth = 0x54B0, _displayHeight = 0x54BA, _displayUnit = 0x54B2;
const _crops = [0x54AA, 0x54BB, 0x54CC, 0x54DD];

// The elements inside one whose data is [size] bytes from [start]: each one's id, where its data starts and how long
// that is. Stops at one that runs past the bytes here.
Iterable<(int, int, int)> _children(Uint8List bytes, int start, int size) sync* {
  final end = start + size < bytes.length ? start + size : bytes.length;
  var at = start;
  while (at < end) {
    final element = _element(bytes, at);
    if (element == null || element.$3 < 0 || element.$2 + element.$3 > end) return;
    yield element;
    at = element.$2 + element.$3;
  }
}

int? _number(Uint8List bytes, (int, int)? place) {
  if (place == null || place.$2 < 1 || place.$2 > 7) return null;
  var value = 0;
  for (var i = 0; i < place.$2; i++) {
    value = value << 8 | bytes[place.$1 + i];
  }
  return value;
}

/// The size of the picture of an MP4 whose `moov` box is the first one at or after [at] in [bytes] (other boxes may come
/// before it). Null when it isn't there, when its first track isn't the picture or is shown turned, or when [bytes]
/// doesn't reach that track's header.
(int, int)? mp4PictureSize(Uint8List bytes, [int at = 0]) {
  final data = ByteData.sublistView(bytes);
  // A box at [at]: its name, where what it holds starts, and where it ends.
  (String, int, int)? box(int at, int limit) {
    if (at + 8 > limit) return null;
    var size = data.getUint32(at), header = 8;
    if (size == 1) {
      if (at + 16 > limit) return null;
      size = data.getUint64(at + 8);
      header = 16;
    }
    if (size < header) return null;
    return (String.fromCharCodes(bytes, at + 4, at + 8), at + header, at + size);
  }

  while (true) {
    final top = box(at, bytes.length);
    if (top == null) return null;
    if (top.$1 != 'moov') {
      at = top.$3;
      continue;
    }
    var inside = top.$2;
    while (true) {
      final part = box(inside, bytes.length);
      if (part == null) return null;
      if (part.$1 != 'trak') {
        inside = part.$3;
        continue;
      }
      // The first track's header, which comes first in it.
      final header = box(part.$2, bytes.length);
      if (header == null || header.$1 != 'tkhd' || header.$3 > bytes.length) return null;
      final version = bytes[header.$2];
      // After the times, the track's number and its length: 8 unused bytes, layer, group, volume, 2 unused bytes,
      // then how the picture is turned and its size.
      final matrix = header.$2 + (version == 1 ? 36 : 24) + 16;
      if (matrix + 44 > header.$3) return null;
      const upright = [0x10000, 0, 0, 0, 0x10000, 0, 0, 0, 0x40000000];
      for (var i = 0; i < 9; i++) {
        if (data.getUint32(matrix + i * 4) != upright[i]) return null;
      }
      final width = data.getUint32(matrix + 36), height = data.getUint32(matrix + 40);
      // Whole pixels only: a size with a fraction is a picture that isn't simply its pixels.
      if (width & 0xFFFF != 0 || height & 0xFFFF != 0 || width == 0 || height == 0) return null;
      return (width >> 16, height >> 16);
    }
  }
}
