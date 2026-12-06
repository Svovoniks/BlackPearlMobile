import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:blackpearl_mobile/connection/media_channel.dart';

/// A frame as PHONE-REMOTE.md lays it out: id, offset in the reply, reply length, reserved, resource length, data.
Uint8List frame(int id, int offset, int total, int resourceLength, List<int> data) {
  final bytes = Uint8List(24 + data.length);
  ByteData.sublistView(bytes)
    ..setUint32(0, id, Endian.little)
    ..setInt32(4, offset, Endian.little)
    ..setInt32(8, total, Endian.little)
    ..setInt32(12, 0, Endian.little)
    ..setInt64(16, resourceLength, Endian.little);
  bytes.setRange(24, bytes.length, data);
  return bytes;
}

/// A PC that answers reads from in-memory resources, in frames of [frameBytes], as the desktop app does.
class FakePc {
  FakePc(this.resources, {this.frameBytes = 16384, this.busyFirst = 0, this.busyPrefix = 'stream/'});
  final Map<String, Uint8List> resources;
  final int frameBytes;

  /// How many reads of a resource starting with [busyPrefix] are answered `busy` before it is ready.
  int busyFirst;
  final String busyPrefix;

  /// Every message the phone sent, each with the channel it came on as `on`: `link` for the link's own, or a media
  /// link's number ([addLink]).
  final List<Map<String, dynamic>> sent = [];
  late final MediaReader reader = MediaReader(send: (text) => _receive(text, 'link'), window: 4);

  /// Opens media link [number]: the phone's reads may go out on it (PHONE-REMOTE.md, "Media links").
  void addLink(int number) => reader.addLane(number, (text) => _receive(text, number));

  // Resources the PC is still converting: reads of them wait until [release], as the PC holds them.
  final Set<String> _held = {};
  final Map<String, List<void Function()>> _waiting = {};

  /// Reads of [resource] get no answer until [release].
  void hold(String resource) => _held.add(resource);

  /// Answers the reads of [resource] that waited, in the order they came, and those that follow.
  void release(String resource) {
    _held.remove(resource);
    for (final answer in _waiting.remove(resource) ?? const <void Function()>[]) {
      answer();
    }
  }

  /// The reads the phone sent of [resource], in order.
  List<Map<String, dynamic>> reads(String resource) => [
    for (final message in sent)
      if (message['type'] == 'read' && message['resource'] == resource) message,
  ];

  void _receive(String text, Object on) {
    final message = {...jsonDecode(text) as Map<String, dynamic>, 'on': on};
    sent.add(message);
    if (message['type'] != 'read') return;
    final id = message['id'] as int, resource = message['resource'] as String;
    final offset = message['offset'] as int, count = message['count'] as int;
    void answer() => _answer(id, resource, offset, count);
    if (_held.contains(resource)) {
      _waiting.putIfAbsent(resource, () => []).add(answer);
    } else {
      answer();
    }
  }

  void _answer(int id, String resource, int offset, int count) {
    // Answer on a later turn, as the channel would.
    scheduleMicrotask(() {
      final bytes = resources[resource];
      if (bytes == null) {
        reader.onText(jsonEncode({'type': 'read-error', 'id': id, 'code': 'gone', 'message': 'Not here'}));
        return;
      }
      if (resource.startsWith(busyPrefix) && busyFirst > 0) {
        busyFirst--;
        reader.onText(jsonEncode({'type': 'read-error', 'id': id, 'code': 'busy', 'message': 'Converting'}));
        return;
      }
      final start = offset.clamp(0, bytes.length);
      final reply = bytes.sublist(start, (start + count).clamp(0, bytes.length));
      var at = 0;
      do {
        final size = (reply.length - at).clamp(0, frameBytes);
        reader.onBinary(frame(id, at, reply.length, bytes.length, reply.sublist(at, at + size)));
        at += size;
      } while (at < reply.length);
    });
  }
}

Uint8List pattern(int length) => Uint8List.fromList(List.generate(length, (i) => (i * 31) % 251));
