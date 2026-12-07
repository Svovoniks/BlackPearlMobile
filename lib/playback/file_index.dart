import 'dart:typed_data';

/// Where a player goes next once it has the start of a video file: to the part that says where everything else is,
/// when that isn't at the start. An MP4 written in one pass keeps it (`moov`) after the video; a Matroska file often
/// keeps its index (Cues) and tags at the end. The proxy reads that part while the player is still busy with the
/// start, instead of a round trip to the PC later.
///
/// [head] is the start of the file, [length] the whole file's. Null when the file is neither, when the part is at the
/// start (as in an MP4 made for streaming), or when [head] is too short to say.
({int offset, int length})? indexPlace(Uint8List head, int length) => _mp4Index(head, length) ?? _matroskaIndex(head, length);

/// As much of the part is read ahead at most; a player that needs more reads on from there.
const int indexReadAhead = 4 << 20;

({int offset, int length})? _place(int offset, int length) =>
    offset <= 0 || offset >= length ? null : (offset: offset, length: length - offset < indexReadAhead ? length - offset : indexReadAhead);

// ---- MP4 and QuickTime: boxes of a 4-byte size and a 4-byte name ----

const _firstBoxes = {'ftyp', 'moov', 'mdat', 'free', 'skip', 'wide', 'pnot'};

({int offset, int length})? _mp4Index(Uint8List head, int length) {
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
    if (name == 'mdat') return _place(at + size, length);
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

({int offset, int length})? _matroskaIndex(Uint8List head, int length) {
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
    return first == null ? null : _place(first, length);
  }
}
