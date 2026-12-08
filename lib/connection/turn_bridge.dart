import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import '../diagnostics/trail.dart';

/// A relay that still works where UDP doesn't get out. libdatachannel here gathers through libjuice, which reaches TURN
/// servers over UDP only: it skips `turn:…?transport=tcp` and `turns:` URLs ("TURN transports TCP and TLS are not
/// supported with libjuice"). Behind a VPN or network that carries only TCP, the phone then has no relay, and away from
/// home nothing reaches the PC. So one of the room server's TURN-over-TLS URLs (or, without one, TURN over TCP) is
/// bridged: libjuice speaks TURN over UDP to a socket on 127.0.0.1, and each of its sockets gets a connection of its own
/// to the TURN server (TURN allocates per connection), carrying the same messages as RFC 8656 frames them on a stream. The
/// credentials stay in the URL libjuice is given; the bridge never reads them. The desktop app does the same
/// (TurnOverTls.cs).
///
/// libjuice takes at most two UDP TURN servers, chosen at random from the list, so the list it gets has exactly two: one
/// UDP server from the room server's list (the one on port 443 when there is one, which more networks let through), and
/// the bridge. With UDP working, the UDP relay serves as before; either relay is only used when no direct route exists.
Future<List<String>> routeIceServers(List<String> servers) => routeIceServersWith(servers, _bridgePort);

/// Debug builds' `--turn-tls-only`: the bridged relay alone, to try the TLS path on a network where UDP works.
bool debugTurnTlsOnly = false;

final Map<String, Future<TurnBridge?>> _bridges = {};

Future<int?> _bridgePort(String host, int port, bool tls) async {
  final key = '${host.toLowerCase()}:$port:$tls';
  final starting = _bridges.putIfAbsent(key, () async {
    try {
      return await TurnBridge.start(host, port, tls: tls);
    } on Object {
      Trail.note('link', 'relay over TLS unavailable');
      return null;
    }
  });
  final bridge = await starting;
  // A bridge that couldn't start is tried again for the next connection.
  if (bridge == null && _bridges[key] == starting) _bridges.remove(key);
  return bridge?.localPort;
}

@visibleForTesting
Future<List<String>> routeIceServersWith(
  List<String> servers,
  Future<int?> Function(String host, int port, bool tls) bridgePort, {
  bool? tlsOnly,
}) async {
  final kept = <String>[];
  String? udp;
  var udpPort = 0;
  TurnUrl? stream;
  var streamRank = 0;
  for (final server in servers) {
    final url = TurnUrl.parse(server);
    if (url == null) {
      kept.add(server);
      continue;
    }
    if (!url.stream) {
      if (udp == null || udpPort != 443 && url.port == 443) {
        udp = server;
        udpPort = url.port;
      }
      continue;
    }
    // TLS on 443 looks like any HTTPS connection, which nearly every network and VPN lets through.
    final rank = (url.tls ? 0 : 2) + (url.port == 443 ? 0 : 1);
    if (url.userInfo.isNotEmpty && (stream == null || rank < streamRank)) {
      stream = url;
      streamRank = rank;
    }
  }
  if (stream == null) return servers;
  final port = await bridgePort(stream.host, stream.port, stream.tls);
  if (port == null) return servers;
  if (udp != null && !(tlsOnly ?? debugTurnTlsOnly)) kept.add(udp);
  kept.add('turn:${stream.userInfo}@127.0.0.1:$port?transport=udp');
  return kept;
}

/// A TURN URL as libdatachannel takes it: `turn:user:pass@host:port?transport=udp` (also with `//` after the scheme).
@visibleForTesting
class TurnUrl {
  const TurnUrl(this.tls, this.stream, this.userInfo, this.host, this.port);
  final bool tls;
  final bool stream;
  final String userInfo;
  final String host;
  final int port;

  static TurnUrl? parse(String text) {
    final colon = text.indexOf(':');
    if (colon <= 0) return null;
    final scheme = text.substring(0, colon).toLowerCase();
    if (scheme != 'turn' && scheme != 'turns') return null;
    var rest = text.substring(colon + 1);
    if (rest.startsWith('//')) rest = rest.substring(2);
    var query = '';
    final question = rest.indexOf('?');
    if (question >= 0) {
      query = rest.substring(question + 1).toLowerCase();
      rest = rest.substring(0, question);
    }
    final at = rest.lastIndexOf('@');
    final userInfo = at >= 0 ? rest.substring(0, at) : '';
    var hostPort = at >= 0 ? rest.substring(at + 1) : rest;
    while (hostPort.endsWith('/')) {
      hostPort = hostPort.substring(0, hostPort.length - 1);
    }
    final tls = scheme == 'turns';
    final stream = tls || query.split('&').contains('transport=tcp');
    final portAt = hostPort.lastIndexOf(':');
    int port;
    if (portAt > 0 && !hostPort.endsWith(']')) {
      final parsed = int.tryParse(hostPort.substring(portAt + 1));
      if (parsed == null || parsed <= 0 || parsed > 65535) return null;
      port = parsed;
      hostPort = hostPort.substring(0, portAt);
    } else {
      port = tls ? 5349 : 3478;
    }
    if (hostPort.startsWith('[') && hostPort.endsWith(']')) hostPort = hostPort.substring(1, hostPort.length - 1);
    if (hostPort.isEmpty) return null;
    return TurnUrl(tls, stream, userInfo, hostPort, port);
  }
}

/// Makes the connection to the TURN server: TLS or plain TCP, or in tests a connection to a stand-in.
typedef TurnConnect = Future<Socket> Function(String host, int port, Duration timeout);

Future<Socket> _connectTls(String host, int port, Duration timeout) async {
  final socket = await SecureSocket.connect(host, port, timeout: timeout);
  socket.setOption(SocketOption.tcpNoDelay, true);
  return socket;
}

Future<Socket> _connectTcp(String host, int port, Duration timeout) async {
  final socket = await Socket.connect(host, port, timeout: timeout);
  socket.setOption(SocketOption.tcpNoDelay, true);
  return socket;
}

/// One TURN server reached over TLS (or TCP), for any number of libjuice sockets: each gets its own connection.
class TurnBridge {
  TurnBridge._(this._host, this._port, this._socket, this._connect) {
    _socket.listen((event) {
      if (event == RawSocketEvent.write) {
        _flush();
        return;
      }
      if (event != RawSocketEvent.read) return;
      Datagram? datagram;
      while ((datagram = _socket.receive()) != null) {
        _received(datagram!);
      }
    });
    _socket.writeEventsEnabled = false;
  }

  static Future<TurnBridge> start(String host, int port, {bool tls = true, TurnConnect? connect}) async {
    final socket = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    return TurnBridge._(host, port, socket, connect ?? (tls ? _connectTls : _connectTcp));
  }

  /// Larger than the 10 minutes an allocation lasts unrefreshed: by then the server has let go of it too.
  @visibleForTesting
  static Duration idle = const Duration(minutes: 11);

  /// How often a connection checks whether it has been idle that long.
  @visibleForTesting
  static Duration idleCheck = const Duration(minutes: 1);
  static const _maxUpstreams = 256;
  static const _remembered = 64;
  static const _connectTimeout = Duration(seconds: 10);

  /// After a connection fails, new ones wait this long, so a TURN server that can't be reached isn't dialled again for
  /// every retransmitted request.
  static const _retryAfter = Duration(seconds: 10);

  final String _host;
  final int _port;
  final RawDatagramSocket _socket;
  final TurnConnect _connect;
  final Map<String, _Upstream> _upstreams = {};
  DateTime _refusedUntil = DateTime.fromMillisecondsSinceEpoch(0);

  int get localPort => _socket.port;

  /// Datagrams for libjuice that the socket couldn't take yet. Dart's send takes nothing (returns 0) while the socket
  /// is busy: on Windows while an earlier send is still under way, elsewhere when the socket's buffer is full.
  final Queue<(Uint8List, InternetAddress, int)> _outbox = Queue();
  static const _maxOutbox = 1024;

  void _sendTo(Uint8List data, InternetAddress address, int port) {
    if (_outbox.isEmpty && _socket.send(data, address, port) > 0) return;
    if (_outbox.length >= _maxOutbox) return;
    _outbox.add((Uint8List.fromList(data), address, port));
    _socket.writeEventsEnabled = true;
  }

  void _flush() {
    while (_outbox.isNotEmpty) {
      final (data, address, port) = _outbox.first;
      if (_socket.send(data, address, port) == 0) {
        _socket.writeEventsEnabled = true;
        return;
      }
      _outbox.removeFirst();
    }
    _socket.writeEventsEnabled = false;
  }

  void close() {
    _socket.close();
    for (final upstream in _upstreams.values.toList()) {
      upstream.close();
    }
  }

  void _received(Datagram datagram) {
    if (!datagram.address.isLoopback) return;
    final frame = streamFrame(datagram.data);
    if (frame == null) return;
    final key = '${datagram.address.address}:${datagram.port}';
    final allocate = _allocate(frame);
    var upstream = _upstreams[key];
    if (upstream != null && allocate != null && upstream._allocate != allocate) {
      // An Allocate under another transaction id than the one the connection was made for: a new libjuice socket on the
      // port of one that closed (libjuice doesn't release its allocation as it ends), or libjuice allocating again after
      // losing the allocation. Either way it needs a connection of its own; on the old one the server would refuse it.
      upstream.close();
      upstream = null;
    }
    if (upstream == null) {
      if (_upstreams.length >= _maxUpstreams || DateTime.now().isBefore(_refusedUntil)) return;
      upstream = _upstreams[key] = _Upstream(this, key, datagram.address, datagram.port, allocate);
      unawaited(upstream.run());
    }
    upstream.post(frame);
  }

  /// The transaction id of an Allocate request, or null for anything else.
  static String? _allocate(Uint8List frame) =>
      frame[0] == 0 && frame[1] == 3 ? String.fromCharCodes(Uint8List.sublistView(frame, 4, 20)) : null;

  /// A STUN success response's transaction id, or null for anything else. Only successes are given again: libjuice takes
  /// a second 401 for the Allocate it already sent again with credentials as a failed sign-in, and drops the relay.
  static String? _success(Uint8List message) =>
      message.length >= 20 && message[0] >> 6 == 0 && message[0] & 1 != 0 && message[1] & 0x10 == 0
      ? String.fromCharCodes(Uint8List.sublistView(message, 4, 20))
      : null;

  /// A datagram from libjuice as it goes on the stream, or null when it is neither a STUN message nor ChannelData.
  @visibleForTesting
  static Uint8List? streamFrame(Uint8List datagram) {
    if (datagram.length < 4) return null;
    final length = (datagram[2] << 8) | datagram[3];
    switch (datagram[0] >> 6) {
      case 0:
        if (datagram.length < 20 || datagram.length != 20 + length) return null;
        return Uint8List.fromList(datagram);
      case 1:
        if (datagram.length < 4 + length) return null;
        // On a stream, ChannelData is padded to a multiple of four bytes.
        final frame = Uint8List((4 + length + 3) & ~3);
        frame.setRange(0, 4 + length, datagram);
        return frame;
      default:
        return null;
    }
  }

  /// What tells a STUN request from another: its transaction id and its content, or null for indications, responses and
  /// ChannelData. libjuice resends an unanswered request byte for byte, but sends the Allocate it repeats with
  /// credentials, after the server asked for them, under the same transaction id.
  static String? _request(Uint8List frame) {
    if (frame[0] >> 6 != 0) return null;
    final type = (frame[0] << 8) | frame[1];
    if (type & 0x0110 != 0) return null;
    return String.fromCharCodes(frame);
  }
}

class _Upstream {
  _Upstream(this._bridge, this._key, this._address, this._port, this._allocate);

  final TurnBridge _bridge;
  final String _key;
  final InternetAddress _address;
  final int _port;

  /// The transaction id of the Allocate this connection was made for, if any.
  final String? _allocate;
  Socket? _socket;
  bool _closed = false;
  final List<Uint8List> _waiting = [];

  /// libjuice retransmits requests that go unanswered, as over UDP; on a stream they must be sent once, and a second
  /// Allocate would only be refused. When the server has accepted one, a repeat of it means the answer didn't reach
  /// libjuice, so it is sent to libjuice again.
  final Set<String> _requests = {};
  final Queue<String> _requestOrder = Queue();

  /// The answers, by the request they answer: the last one sent under the transaction id (the Allocate repeated with
  /// credentials has the id of the one the server asked for them on).
  final Map<String, String> _lastRequest = {};
  final Map<String, Uint8List> _responses = {};
  final BytesBuilder _incoming = BytesBuilder(copy: false);
  final Stopwatch _quiet = Stopwatch()..start();
  Timer? _idle;

  void post(Uint8List frame) {
    if (_closed) return;
    final request = TurnBridge._request(frame);
    if (request != null) {
      if (!_requests.add(request)) {
        final answer = _responses[request];
        if (answer != null) _bridge._sendTo(answer, _address, _port);
        return;
      }
      _requestOrder.add(request);
      _lastRequest[request.substring(4, 20)] = request;
      if (_requestOrder.length > TurnBridge._remembered) {
        final forgotten = _requestOrder.removeFirst();
        _requests.remove(forgotten);
        _responses.remove(forgotten);
        final id = forgotten.substring(4, 20);
        if (_lastRequest[id] == forgotten) _lastRequest.remove(id);
      }
    }
    _quiet.reset();
    final socket = _socket;
    if (socket == null) {
      if (_waiting.length < 512) _waiting.add(frame);
    } else {
      socket.add(frame);
    }
  }

  Future<void> run() async {
    final clock = Stopwatch()..start();
    _idle = Timer.periodic(TurnBridge.idleCheck, (_) {
      if (_quiet.elapsed >= TurnBridge.idle) close();
    });
    final Socket socket;
    try {
      socket = await _bridge._connect(_bridge._host, _bridge._port, TurnBridge._connectTimeout);
    } on Object {
      _bridge._refusedUntil = DateTime.now().add(TurnBridge._retryAfter);
      Trail.note('link', 'relay over TLS failed', {'ms': clock.elapsedMilliseconds});
      close();
      return;
    }
    if (_closed) {
      socket.destroy();
      return;
    }
    Trail.note('link', 'relay over TLS connected', {'ms': clock.elapsedMilliseconds});
    _socket = socket;
    // A write that fails (Android aborts connections while the app is in the background: errno 103) is reported only
    // through `done`, not to the listener below. Unheard, it would surface as an uncaught error.
    unawaited(socket.done.then((_) {}, onError: (Object _) => close()));
    for (final frame in _waiting) {
      socket.add(frame);
    }
    _waiting.clear();
    socket.listen(_read, onError: (Object _) => close(), onDone: close, cancelOnError: true);
  }

  void _read(Uint8List chunk) {
    _quiet.reset();
    _incoming.add(chunk);
    if (_incoming.length < 4) return;
    final buffer = _incoming.takeBytes();
    var at = 0;
    while (buffer.length - at >= 4) {
      final length = (buffer[at + 2] << 8) | buffer[at + 3];
      final int size, padded;
      switch (buffer[at] >> 6) {
        case 0:
          size = padded = 20 + length;
        case 1:
          size = 4 + length;
          padded = (size + 3) & ~3;
        default:
          close();
          return;
      }
      if (buffer.length - at < padded) break;
      final message = Uint8List.sublistView(buffer, at, at + size);
      final id = TurnBridge._success(message);
      final request = id == null ? null : _lastRequest[id];
      if (request != null) _responses[request] = Uint8List.fromList(message);
      _bridge._sendTo(message, _address, _port);
      at += padded;
    }
    if (at < buffer.length) _incoming.add(Uint8List.sublistView(buffer, at));
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _idle?.cancel();
    _waiting.clear();
    _socket?.destroy();
    if (_bridge._upstreams[_key] == this) _bridge._upstreams.remove(_key);
  }
}
