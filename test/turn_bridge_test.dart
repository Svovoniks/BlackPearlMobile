import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:blackpearl_mobile/connection/turn_bridge.dart';
import 'package:blackpearl_mobile/protocol/ice_servers.dart';
import 'package:flutter_test/flutter_test.dart';

const user = 'us%3Aer', pass = 'p%40ss';

/// The room server's list, as `toIceServerUrls` hands it on.
final served = toIceServerUrls([
  'stun:stun.example.net:3478',
  'stun:stun.example.net:443',
  'turn://$user:$pass@turn.example.net:3478?transport=udp',
  'turn://$user:$pass@turn.example.net:3478?transport=tcp',
  'turns://$user:$pass@turn.example.net:5349?transport=tcp',
  'turn://$user:$pass@turn.example.net:443?transport=udp',
  'turn://$user:$pass@turn.example.net:80?transport=tcp',
  'turns://$user:$pass@turn.example.net:443?transport=tcp',
]);

Uint8List stun(int type, int id, [int attributes = 0]) {
  final message = Uint8List(20 + attributes);
  final view = ByteData.sublistView(message);
  view.setUint16(0, type);
  view.setUint16(2, attributes);
  view.setUint32(4, 0x2112A442);
  message.fillRange(8, 20, id);
  return message;
}

Uint8List channelData(int length) {
  final message = Uint8List(4 + length);
  ByteData.sublistView(message)
    ..setUint16(0, 0x4000)
    ..setUint16(2, length);
  for (var i = 0; i < length; i++) {
    message[4 + i] = i + 1;
  }
  return message;
}

/// A stand-in TURN server on plain TCP: the frames each connection sent, in order.
class StandIn {
  StandIn._(this.server) {
    server.listen((socket) {
      final number = sockets.length + 1;
      sockets.add(socket);
      final done = Completer<void>();
      closed.add(done.future);
      var pending = Uint8List(0);
      socket.listen((chunk) {
        pending = Uint8List.fromList([...pending, ...chunk]);
        while (pending.length >= 4) {
          final length = (pending[2] << 8) | pending[3];
          final total = pending[0] >> 6 == 0 ? 20 + length : (4 + length + 3) & ~3;
          if (pending.length < total) break;
          _frames.add((number, pending.sublist(0, total)));
          pending = pending.sublist(total);
        }
      }, onError: (Object _) {}, onDone: done.complete);
    });
  }

  static Future<StandIn> start() async => StandIn._(await ServerSocket.bind(InternetAddress.loopbackIPv4, 0));
  final ServerSocket server;
  final List<Socket> sockets = [];

  /// Completes as each connection is closed by the other side.
  final List<Future<void>> closed = [];
  final StreamController<(int, Uint8List)> _frames = StreamController();
  late final StreamIterator<(int, Uint8List)> _next = StreamIterator(_frames.stream);

  /// The next frame: the number of the connection it came on, and its bytes.
  Future<(int, Uint8List)> next() async {
    if (!await _next.moveNext().timeout(const Duration(seconds: 5))) throw StateError('closed');
    return _next.current;
  }
}

void main() {
  test('libjuice gets the STUN servers, the first UDP TURN server and the bridge to TLS on 443', () async {
    String? bridged;
    Future<int?> port(String host, int port, bool tls) async {
      bridged = '$host:$port${tls ? ' tls' : ''}';
      return 50000;
    }

    final routed = await routeIceServersWith(served, port, tlsOnly: false);
    expect(bridged, 'turn.example.net:443 tls');
    expect(routed, [served[0], served[1], served[5], 'turn:$user:$pass@127.0.0.1:50000?transport=udp'],
        reason: 'the UDP TURN server on 443, which more networks let through');
    expect((await routeIceServersWith([served[0], served[2], served[7]], port))[1], served[2],
        reason: 'without one on 443, the first UDP TURN server');
    expect(await routeIceServersWith(served, port, tlsOnly: true), [served[0], served[1], 'turn:$user:$pass@127.0.0.1:50000?transport=udp'],
        reason: '--turn-tls-only leaves the bridge as the only relay');
    expect(await routeIceServersWith(served, (_, _, _) async => null), same(served), reason: 'a bridge that can not start changes nothing');
    expect(await routeIceServersWith(routed, port), routed, reason: 'a list already routed is not routed again');
    final stunOnly = ['stun:stun.example.net:3478'];
    expect(await routeIceServersWith(stunOnly, port), same(stunOnly));
    expect(await routeIceServersWith(const [], port), isEmpty, reason: 'on the home network there are no servers');
    bridged = null;
    await routeIceServersWith([served[0], served[2], served[3]], port);
    expect(bridged, 'turn.example.net:3478', reason: 'without TLS, TURN over TCP is bridged, over plain TCP');
  });

  test('the bridge frames what libjuice sends as TURN over a stream does, and hands back what the server says', () async {
    final standIn = await StandIn.start();
    addTearDown(() => standIn.server.close());
    var connects = 0;
    final bridge = await TurnBridge.start('turn.example.net', 443, connect: (host, port, timeout) {
      connects++;
      return Socket.connect(InternetAddress.loopbackIPv4, standIn.server.port);
    });
    addTearDown(bridge.close);
    final first = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    final second = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(first.close);
    addTearDown(second.close);
    final received = StreamIterator(first.where((e) => e == RawSocketEvent.read).map((_) => first.receive()).where((d) => d != null));
    // Dart's send takes nothing while the socket is busy (on Windows, while the last send is under way): try again.
    Future<void> send(RawDatagramSocket from, List<int> bytes) async {
      while (from.send(bytes, InternetAddress.loopbackIPv4, bridge.localPort) == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
    }

    final allocate = stun(0x0003, 1);
    await send(first, allocate);
    await send(first, allocate);
    expect((await standIn.next()).$2, allocate);
    // The server asks for credentials; a copy of the first Allocate that crosses the 401 gets nothing more, since
    // libjuice would take a second 401 for a failed sign-in.
    final unauthorized = stun(0x0113, 1, 4);
    standIn.sockets[0].add(unauthorized);
    expect(await received.moveNext(), isTrue);
    expect(received.current!.data, unauthorized);
    await send(first, allocate);
    final authenticated = stun(0x0003, 1, 8);
    await send(first, authenticated);
    final data = channelData(5);
    await send(first, data);
    expect((await standIn.next()).$2, authenticated, reason: 'the Allocate with credentials goes too, under the same id');
    final padded = (await standIn.next()).$2;
    expect(padded.length, 12, reason: 'ChannelData is padded to four bytes on the stream');
    expect(padded.sublist(0, 9), data);

    final indication = stun(0x0016, 3);
    await send(first, indication);
    await send(first, indication);
    expect((await standIn.next()).$2, indication);
    expect((await standIn.next()).$2, indication, reason: 'indications are sent each time');

    await send(first, [0x80, 0, 0, 0, 1, 2, 3, 4]);
    await send(first, stun(0x0003, 4).sublist(0, 19));
    await send(second, stun(0x0003, 5));
    final other = await standIn.next();
    expect(other.$1, 2, reason: 'another libjuice socket gets a connection of its own');
    expect(other.$2, stun(0x0003, 5), reason: 'and what is neither STUN nor ChannelData is not sent');

    // Had the 401 been given again for the repeat above, it would arrive here before the server's next message.
    final reply = channelData(6);
    final success = stun(0x0103, 1, 4);
    standIn.sockets[0].add([...reply, 0, 0, ...success]);
    // Split across reads, as TCP may deliver it.
    expect(await received.moveNext(), isTrue);
    expect(received.current!.data, reply);
    expect(await received.moveNext(), isTrue);
    expect(received.current!.data, success, reason: 'one datagram each, without the padding');
    final partial = stun(0x0101, 7, 8);
    standIn.sockets[0].add(partial.sublist(0, 10));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    standIn.sockets[0].add(partial.sublist(10));
    expect(await received.moveNext(), isTrue);
    expect(received.current!.data, partial, reason: 'a message split across reads arrives whole');

    // libjuice repeats a request whose answer it lost: the answer goes to it again, and the server is not asked twice.
    await send(first, authenticated);
    expect(await received.moveNext(), isTrue);
    expect(received.current!.data, success, reason: 'a request answered already gets its answer again');
    await send(first, allocate);
    await send(first, indication);
    expect((await standIn.next()).$2, indication,
        reason: 'an earlier request under its id, which the server answered for the later one, gets nothing and is not sent');

    await standIn.sockets[0].close();
    standIn.sockets[0].destroy();
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await send(first, stun(0x0004, 6));
    final again = await standIn.next();
    expect(again.$1, 3, reason: 'when the server closes the connection, the next message opens a new one');
    expect(connects, 3);

    // A new libjuice socket on the port of one that closed starts with an Allocate under a new id.
    await send(first, stun(0x0003, 7));
    final replaced = await standIn.next();
    expect(replaced.$1, 4, reason: 'an Allocate under a new id gets a new connection');
    await standIn.closed[2].timeout(const Duration(seconds: 5));
  });

  test('TURN over TCP is bridged over plain TCP, and a connection with nothing on it closes once idle', () async {
    final standIn = await StandIn.start();
    addTearDown(() => standIn.server.close());
    final bridge = await TurnBridge.start('127.0.0.1', standIn.server.port, tls: false);
    addTearDown(bridge.close);
    final socket = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(socket.close);
    final (idle, check) = (TurnBridge.idle, TurnBridge.idleCheck);
    TurnBridge.idle = const Duration(milliseconds: 400);
    TurnBridge.idleCheck = const Duration(milliseconds: 100);
    addTearDown(() {
      TurnBridge.idle = idle;
      TurnBridge.idleCheck = check;
    });
    while (socket.send(stun(0x0003, 8), InternetAddress.loopbackIPv4, bridge.localPort) == 0) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    expect((await standIn.next()).$2, stun(0x0003, 8), reason: 'no TLS handshake comes first');
    final clock = Stopwatch()..start();
    await standIn.closed[0].timeout(const Duration(seconds: 5));
    expect(clock.elapsed, lessThan(const Duration(seconds: 3)));
  });

  test('after a failed connection the bridge waits before dialling again', () async {
    var tries = 0;
    final bridge = await TurnBridge.start('turn.example.net', 443, connect: (host, port, timeout) async {
      tries++;
      throw const SocketException('refused');
    });
    addTearDown(bridge.close);
    final socket = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(socket.close);
    for (var i = 0; i < 5; i++) {
      while (socket.send(stun(0x0003, 10 + i), InternetAddress.loopbackIPv4, bridge.localPort) == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(tries, 1);
  });

  test('a write the connection aborts closes it instead of surfacing as an uncaught error', () async {
    final aborting = <_AbortingSocket>[];
    final bridge = await TurnBridge.start('turn.example.net', 443, connect: (host, port, timeout) async {
      final socket = _AbortingSocket();
      aborting.add(socket);
      return socket;
    });
    addTearDown(bridge.close);
    final socket = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(socket.close);
    Future<void> send(List<int> bytes) async {
      while (socket.send(bytes, InternetAddress.loopbackIPv4, bridge.localPort) == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
    }

    await send(stun(0x0003, 20));
    while (aborting.isEmpty || !aborting[0].written) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    // The failed write reaches `done`; were nothing listening, the test would fail on the uncaught error here.
    aborting[0].abort();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(aborting[0].destroyed, isTrue, reason: 'the aborted connection is let go');
    await send(stun(0x0004, 21));
    while (aborting.length < 2 || !aborting[1].written) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(aborting, hasLength(2), reason: 'the next message opens a new connection');
  });
}

/// A connection whose writes the operating system aborts, as Android does to an app in the background: the error
/// reaches only `done`, as dart:io reports a failed write on a socket.
class _AbortingSocket extends Stream<Uint8List> implements Socket {
  final Completer<void> _done = Completer();
  final StreamController<Uint8List> _incoming = StreamController();
  bool written = false;
  bool destroyed = false;

  void abort() {
    if (!_done.isCompleted) {
      _done.completeError(const SocketException('Software caused connection abort', osError: OSError('', 103)));
    }
  }

  @override
  void add(List<int> data) => written = true;

  @override
  Future<void> get done => _done.future;

  @override
  void destroy() {
    destroyed = true;
    unawaited(_incoming.close());
  }

  @override
  bool setOption(SocketOption option, bool enabled) => true;

  @override
  StreamSubscription<Uint8List> listen(void Function(Uint8List)? onData,
          {Function? onError, void Function()? onDone, bool? cancelOnError}) =>
      _incoming.stream.listen(onData, onError: onError, onDone: onDone, cancelOnError: cancelOnError);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
