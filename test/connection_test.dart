import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:blackpearl_mobile/connection/remote_connection.dart';
import 'package:blackpearl_mobile/diagnostics/trail.dart';
import 'package:sentry_flutter/sentry_flutter.dart' show Breadcrumb;
import 'package:clock/clock.dart';
import 'package:blackpearl_mobile/connection/remote_link.dart';
import 'package:blackpearl_mobile/connection/transport.dart';
import 'package:blackpearl_mobile/protocol/pair_link.dart';
import 'package:blackpearl_mobile/protocol/signing.dart';
import 'package:blackpearl_mobile/storage/paired_pcs.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

import 'spec_vectors.dart';

/// An in-memory room server socket: the test plays the server and the PC.
class FakeSocket implements SignalingSocket {
  final StreamController<String> _incoming = StreamController<String>();
  final List<Map<String, dynamic>> sent = [];
  bool closed = false;
  bool answerPings = true;

  @override
  Stream<String> get messages => _incoming.stream;
  @override
  void send(String text) {
    final message = jsonDecode(text) as Map<String, dynamic>;
    sent.add(message);
    // As the room server does.
    if (answerPings && message['type'] == 'ping' && !_incoming.isClosed) {
      receive({'type': 'pong', 'number': message['number'], 'data': '0'});
    }
  }

  @override
  Future<void> close() async {
    closed = true;
    if (!_incoming.isClosed) await _incoming.close();
  }

  void receive(Map<String, dynamic> message) => _incoming.add(jsonEncode(message));
  void receiveText(String text) => _incoming.add(text);
  void drop() => _incoming.close();

  Iterable<SignedSignal> signals() => sent.where((m) => m['type'] == 'signal').map((m) => SignedSignal.tryParse(m['data'] as String)!);
}

class FakePeer extends PeerLink {
  FakePeer(this.iceServers, this.forceRelay);
  final List<String> iceServers;
  final bool forceRelay;
  String? answer;
  final List<(String, String?)> remoteCandidates = [];
  final List<Map<String, dynamic>> sent = [];
  bool closed = false;
  NetworkPath currentPath = NetworkPath.home;

  @override
  bool get alive => !closed;

  /// Called as the offer is made.
  void Function()? offering;

  @override
  Future<String> createOffer() async {
    offering?.call();
    // Candidates can arrive before the offer is out; they must wait for it.
    onLocalCandidate?.call('candidate:1 1 UDP 2122317823 192.168.1.30 50000 typ host', '0');
    return 'v=0\r\nm=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\na=mid:0\r\n';
  }

  /// Holds setAnswer until completed, to let something else happen meanwhile.
  Completer<void>? answerGate;

  @override
  Future<void> setAnswer(String sdp) async {
    final gate = answerGate;
    if (gate != null) await gate.future;
    answer = sdp;
  }

  @override
  Future<void> addRemoteCandidate(String candidate, String? mid) async => remoteCandidates.add((candidate, mid));
  @override
  void send(String text) => sent.add(jsonDecode(text) as Map<String, dynamic>);
  @override
  Future<NetworkPath> path() async => currentPath;
  @override
  Future<void> close() async {
    closed = true;
    // A real peer connection takes a while to close.
    if (closeGate case final gate?) await gate.future;
  }

  Completer<void>? closeGate;

  void open() => onOpen?.call();
  void receive(Map<String, dynamic> message) => onMessage?.call(jsonEncode(message));
  void lose() => onClosed?.call('gone');
}

/// A media link the test plays the PC's side of.
class FakeLane extends MediaLane {
  FakeLane(this.iceServers, this.forceRelay);
  final List<String> iceServers;
  final bool forceRelay;
  String? answer;
  final List<(String, String?)> remoteCandidates = [];
  final List<Map<String, dynamic>> sent = [];
  bool closed = false;

  @override
  Future<String> createOffer() async {
    onLocalCandidate?.call('candidate:7 1 UDP 1 203.0.113.9 40000 typ relay', '0');
    return 'v=0 lane offer';
  }

  @override
  Future<void> setAnswer(String sdp) async => answer = sdp;
  @override
  Future<void> addRemoteCandidate(String candidate, String? mid) async => remoteCandidates.add((candidate, mid));
  @override
  void sendMedia(String text) => sent.add(jsonDecode(text) as Map<String, dynamic>);
  @override
  Future<void> close() async => closed = true;

  void open() => onOpen?.call();
  void lose() => onClosed?.call();
}

const pcId = '0123456789ABCDEF0123456789ABCDEF';
const phoneId = 'a1b2c3d4e5f60718a1b2c3d4e5f60718';
// Made-up keys with a visible pattern; nothing here is a real credential.
final secret = hexOf(List.generate(32, (i) => i * 7 % 256));
final code = hexOf(List.generate(16, (i) => 200 - i));

class Harness {
  Harness(LinkTarget target, {Duration linkSilence = const Duration(seconds: 25), bool mediaLinks = false}) {
    connection = RemoteConnection(
      linkSilence: linkSilence,
      createMediaLane: mediaLinks
          ? (servers, relay) async {
              final lane = FakeLane(servers, relay);
              lanes.add(lane);
              return lane;
            }
          : null,
      target: target,
      identity: const PhoneIdentity(appVersion: '1.2.3', device: 'Test phone'),
      connectSocket: (uri) async {
        uris.add(uri);
        final socket = FakeSocket();
        sockets.add(socket);
        return socket;
      },
      createPeer: (servers, relay) async {
        final peer = FakePeer(servers, relay);
        peers.add(peer);
        return peer;
      },
      onPaired: paired.add,
    );
  }

  late final RemoteConnection connection;
  final List<Uri> uris = [];
  final List<FakeSocket> sockets = [];
  final List<FakePeer> peers = [];
  final List<FakeLane> lanes = [];
  final List<PairedPc> paired = [];

  FakeSocket get socket => sockets.last;
  FakePeer get peer => peers.last;

  /// The PC's side: sign as the PC would.
  void pcSignal(String keyHex, String phone, String session, String kind, String payload, {String? auth}) {
    final signal = SignedSignal(
      phone: phone,
      session: session,
      kind: kind,
      payload: payload,
      auth: auth ?? Signing.sign(keyHex, 'pc', phone, session, kind, payload),
    );
    socket.receive({'type': 'signal', 'sender': pcId, 'data': signal.encode()});
  }
}

LinkTarget get pairedTarget =>
    LinkTarget.paired(PairedPc(pcId: pcId, name: 'Living room', server: 'https://rooms.example.com', phoneId: phoneId, secret: secret));

void main() {
  test('connects: handshake, signed offer, answer, hello, welcome, state', () {
    fakeAsync((async) {
      final h = Harness(pairedTarget);
      final phases = <LinkPhase>[];
      h.connection.addListener(() => phases.add(h.connection.status.phase));
      h.connection.start();
      async.flushMicrotasks();

      expect(h.uris.single.toString(), 'wss://rooms.example.com/remote');
      expect(h.socket.sent.first, {'type': 'remote-phone', 'target': pcId, 'number': 1});

      h.socket.receive({
        'type': 'remote-welcome',
        'target': 'conn1',
        'data': jsonEncode({
          'iceServers': ['stun:stun.example.com:3478', 'turn://us%3Aer:p%40ss@turn.example.com:3478?transport=udp'],
          'forceRelay': false,
        }),
      });
      h.socket.receive({'type': 'remote-online'});
      async.flushMicrotasks();

      expect(h.connection.status.phase, LinkPhase.linking);
      expect(h.peer.iceServers, ['stun:stun.example.com:3478', 'turn:us%3Aer:p%40ss@turn.example.com:3478?transport=udp']);
      final signals = h.socket.signals().toList();
      expect(signals.map((s) => s.kind), ['sdp', 'ice'], reason: 'the offer goes first, then the candidates found meanwhile');
      final offer = signals.first;
      expect(offer.phone, phoneId);
      expect(Signing.isHex(offer.session, 32), isTrue);
      expect(Signing.verify(secret, 'phone', phoneId, offer.session, 'sdp', offer.payload, offer.auth), isTrue);
      expect(jsonDecode(offer.payload), {'type': 'offer', 'sdp': startsWith('v=0')});
      expect(jsonDecode(signals[1].payload), {'candidate': 'candidate:1 1 UDP 2122317823 192.168.1.30 50000 typ host', 'mid': '0'});

      // A candidate that arrives before the answer waits for it.
      h.pcSignal(
        secret,
        phoneId,
        offer.session,
        'ice',
        jsonEncode({'candidate': 'candidate:2 1 UDP 1 192.168.1.5 6000 typ host', 'mid': '0'}),
      );
      async.flushMicrotasks();
      expect(h.peer.remoteCandidates, isEmpty);
      h.pcSignal(secret, phoneId, offer.session, 'sdp', jsonEncode({'type': 'answer', 'sdp': 'v=0 answer'}));
      async.flushMicrotasks();
      expect(h.peer.answer, 'v=0 answer');
      expect(h.peer.remoteCandidates, [('candidate:2 1 UDP 1 192.168.1.5 6000 typ host', '0')]);

      h.peer.open();
      expect(h.peer.sent.single, {'type': 'hello', 'protocol': 1, 'app': '1.2.3', 'device': 'Test phone', 'features': ['ping']});
      h.peer.receive({'type': 'welcome', 'protocol': 1, 'app': '0.4.0', 'pc': 'Living room', 'pcId': pcId, 'canStart': true});
      async.flushMicrotasks();
      expect(h.connection.status.phase, LinkPhase.connected);
      expect(h.connection.status.path, NetworkPath.home);

      h.peer.receive({'type': 'state', 'media': true, 'title': 'Night Signal', 'playing': true, 'positionMs': 1000, 'durationMs': 60000});
      expect(h.connection.state!.title, 'Night Signal');
      async.elapse(const Duration(seconds: 2));
      expect(h.connection.currentPositionMs(), 3000);

      h.connection.command('seek-by', -10000);
      h.connection.command('toggle');
      expect(h.peer.sent.skip(1), [
        {'type': 'command', 'action': 'seek-by', 'value': -10000},
        {'type': 'command', 'action': 'toggle'},
      ]);
      expect(phases, containsAllInOrder([LinkPhase.connecting, LinkPhase.linking, LinkPhase.connected]));
      h.connection.dispose();
    });
  });

  test("a queues answer reaches its request; reads hold back until the PC has answered, or for the time given", () {
    fakeAsync((async) {
      final h = Harness(pairedTarget);
      h.connection.start();
      async.flushMicrotasks();
      h.socket.receive({'type': 'remote-welcome', 'target': 'conn1', 'data': jsonEncode({'iceServers': <String>[], 'forceRelay': false})});
      h.socket.receive({'type': 'remote-online'});
      async.flushMicrotasks();
      final offer = h.socket.signals().first;
      h.pcSignal(secret, phoneId, offer.session, 'sdp', jsonEncode({'type': 'answer', 'sdp': 'v=0 answer'}));
      async.flushMicrotasks();
      h.peer.open();
      h.peer.receive({'type': 'welcome', 'protocol': 1, 'app': '0.4.0', 'pc': 'Living room', 'pcId': pcId, 'canStart': true, 'features': ['library', 'watch', 'queues']});
      async.flushMicrotasks();
      expect(h.connection.features, contains('queues'));

      var quiet = false;
      unawaited(h.connection.answered(const Duration(seconds: 4)).then((_) => quiet = true));
      async.flushMicrotasks();
      expect(quiet, isTrue, reason: 'nothing asked, nothing to wait for');

      Map<String, dynamic>? answer;
      unawaited(h.connection.ask('queues', const {}).then((a) => answer = a));
      final request = h.peer.sent.last['request'];
      quiet = false;
      unawaited(h.connection.answered(const Duration(seconds: 4)).then((_) => quiet = true));
      async.elapse(const Duration(seconds: 1));
      expect(quiet, isFalse, reason: 'reads wait while the answer is on its way');
      h.peer.receive({'type': 'queues', 'request': request, 'queues': []});
      async.flushMicrotasks();
      expect(answer?['type'], 'queues');
      expect(quiet, isTrue);

      // Acquire's and Add titles' answers reach their requests too: a type left out was never answered.
      for (final (asked, answered) in const [
        ('acquire-options', 'acquire-options'),
        ('acquire-browse', 'acquire-results'),
        ('acquire-start', 'acquire-done'),
        ('title-search', 'title-results'),
        ('title-details', 'title-details'),
        ('title-add', 'title-added'),
      ]) {
        Map<String, dynamic>? got;
        unawaited(h.connection.ask(asked, const {}).then((a) => got = a));
        h.peer.receive({'type': answered, 'request': h.peer.sent.last['request']});
        async.flushMicrotasks();
        expect(got?['type'], answered, reason: '$asked is answered by $answered');
      }

      // An answer that doesn't come holds reads back only for the time given.
      unawaited(h.connection.ask('queues', const {}).catchError((Object _) => <String, dynamic>{}));
      quiet = false;
      unawaited(h.connection.answered(const Duration(seconds: 4)).then((_) => quiet = true));
      async.elapse(const Duration(seconds: 3));
      expect(quiet, isFalse);
      async.elapse(const Duration(seconds: 2));
      expect(quiet, isTrue);
      async.elapse(const Duration(seconds: 30));
      h.connection.dispose();
    });
  });

  test('drops signals with a bad signature, another session, or signed as the phone', () {
    fakeAsync((async) {
      final h = Harness(pairedTarget);
      h.connection.start();
      async.flushMicrotasks();
      h.socket.receive({'type': 'remote-welcome', 'data': '{"iceServers":[]}'});
      h.socket.receive({'type': 'remote-online'});
      async.flushMicrotasks();
      final session = h.socket.signals().first.session;
      final answer = jsonEncode({'type': 'answer', 'sdp': 'forged'});

      h.pcSignal(secret, phoneId, session, 'sdp', answer, auth: Signing.sign(code, 'pc', phoneId, session, 'sdp', answer));
      h.pcSignal('11${secret.substring(2)}', phoneId, session, 'sdp', answer);
      h.pcSignal(secret, phoneId, '0' * 32, 'sdp', answer);
      // A reflected copy of the phone's own signature uses the wrong direction.
      h.socket.receive({
        'type': 'signal',
        'data': SignedSignal.fromPhone(keyHex: secret, phone: phoneId, session: session, kind: 'sdp', payload: answer).encode(),
      });
      async.flushMicrotasks();
      expect(h.peer.answer, isNull);

      h.pcSignal(secret, phoneId, session, 'sdp', jsonEncode({'type': 'answer', 'sdp': 'real'}));
      async.flushMicrotasks();
      expect(h.peer.answer, 'real');
      h.connection.dispose();
    });
  });

  test("waits while the PC is offline and links up when it comes online", () {
    fakeAsync((async) {
      final h = Harness(pairedTarget);
      h.connection.start();
      async.flushMicrotasks();
      h.socket.receive({'type': 'remote-welcome', 'data': '{"iceServers":[]}'});
      h.socket.receive({'type': 'remote-offline'});
      async.flushMicrotasks();
      expect(h.connection.status.phase, LinkPhase.waitingForPc);
      expect(h.peers, isEmpty);
      async.elapse(const Duration(minutes: 2));
      expect(h.connection.status.phase, LinkPhase.waitingForPc, reason: 'pings keep the socket; no retries while waiting');
      expect(h.socket.sent.where((m) => m['type'] == 'ping'), isNotEmpty);
      h.socket.receive({'type': 'remote-online'});
      async.flushMicrotasks();
      expect(h.connection.status.phase, LinkPhase.linking);
      expect(h.peers, hasLength(1));
      h.connection.dispose();
    });
  });

  group('the room server socket while the PC is offline', () {
    late List<Breadcrumb> notes;
    setUp(() {
      Trail.reset();
      notes = Trail.recorded = [];
    });
    tearDown(Trail.reset);

    List<Object?> failures() => notes.where((n) => n.message == 'failed').map((n) => n.data!['failures']).toList();
    Iterable<Breadcrumb> problems() => notes.where((n) => n.message?.startsWith('problem: ') ?? false);
    int pings(FakeSocket socket) => socket.sent.where((m) => m['type'] == 'ping').length;

    void offline(FakeAsync async, Harness h) {
      h.socket.receive({'type': 'remote-welcome', 'data': '{"iceServers":[]}'});
      h.socket.receive({'type': 'remote-offline'});
      async.flushMicrotasks();
      expect(h.connection.status.phase, LinkPhase.waitingForPc);
    }

    Harness waiting(FakeAsync async) {
      final h = Harness(pairedTarget);
      h.connection.start();
      async.flushMicrotasks();
      offline(async, h);
      return h;
    }

    test('is kept through a sleep that stopped the timers, when it still answers', () {
      fakeAsync((async) {
        final h = waiting(async);
        for (var i = 0; i < 5; i++) {
          // Asleep for five minutes: no timer runs, though time goes on.
          async.elapseBlocking(const Duration(minutes: 5));
          async.elapse(const Duration(seconds: 40));
          expect(h.connection.status.phase, LinkPhase.waitingForPc);
        }
        expect(h.sockets, hasLength(1), reason: 'the phone never hung up on a socket that works');
        expect(failures(), isEmpty);
        // The PC coming online is heard on it.
        h.socket.receive({'type': 'remote-online'});
        async.flushMicrotasks();
        expect(h.connection.status.phase, LinkPhase.linking);
        h.connection.dispose();
      });
    });

    test('that died during the sleep is given up 8 seconds after waking', () {
      fakeAsync((async) {
        final h = waiting(async);
        final socket = h.socket..answerPings = false;
        async.elapseBlocking(const Duration(minutes: 5));
        async.elapse(const Duration(seconds: 7));
        expect(pings(socket), 1, reason: 'the late check asks at once');
        expect(socket.closed, isFalse);
        async.elapse(const Duration(seconds: 2));
        expect(socket.closed, isTrue);
        async.elapse(const Duration(seconds: 2));
        expect(h.sockets, hasLength(2));
        h.connection.dispose();
      });
    });

    test('is asked again when the phone slept through the wait for its answer', () {
      fakeAsync((async) {
        final h = waiting(async);
        h.socket.answerPings = false;
        async.elapseBlocking(const Duration(minutes: 5));
        async.elapse(const Duration(seconds: 1));
        expect(pings(h.socket), 1);
        async.elapseBlocking(const Duration(minutes: 5));
        h.socket.answerPings = true;
        async.elapse(const Duration(seconds: 30));
        expect(h.sockets, hasLength(1));
        expect(h.connection.status.phase, LinkPhase.waitingForPc);
        h.connection.dispose();
      });
    });

    test('that goes silent with the phone awake is given up after two unanswered pings', () {
      fakeAsync((async) {
        final h = waiting(async);
        final socket = h.socket..answerPings = false;
        async.elapse(const Duration(seconds: 74));
        expect(socket.closed, isFalse);
        expect(pings(socket), 2);
        async.elapse(const Duration(seconds: 2));
        expect(socket.closed, isTrue);
        h.connection.dispose();
      });
    });

    test('that drops after a wait that lasted starts a new streak of failures', () {
      fakeAsync((async) {
        final h = waiting(async);
        for (var i = 0; i < 5; i++) {
          async.elapse(const Duration(minutes: 10));
          h.socket.drop();
          // The first retry comes after a second each time.
          async.elapse(const Duration(milliseconds: 1500));
          expect(h.sockets, hasLength(i + 2));
          offline(async, h);
        }
        expect(failures(), [1, 1, 1, 1, 1]);
        expect(problems(), isEmpty);
        h.connection.dispose();
      });
    });

    test('that keeps dropping soon after it opens is still a streak, asked less often and reported', () {
      fakeAsync((async) {
        final h = waiting(async);
        for (final backoff in [1, 2, 4, 8]) {
          async.elapse(const Duration(seconds: 5));
          h.socket.drop();
          async.elapse(Duration(seconds: backoff, milliseconds: 500));
          offline(async, h);
        }
        expect(failures(), [1, 2, 3, 4]);
        expect(problems().single.message, 'problem: room-socket-lost');
        h.connection.dispose();
      });
    });

    test('failures from before a wait that lasted are not in a row with a link that fails after it', () {
      fakeAsync((async) {
        final h = waiting(async);
        for (final backoff in [1, 2]) {
          h.socket.drop();
          async.elapse(Duration(seconds: backoff, milliseconds: 500));
          offline(async, h);
        }
        async.elapse(const Duration(minutes: 10));
        h.socket.receive({'type': 'remote-online'});
        // No answer within 20 seconds.
        async.elapse(const Duration(seconds: 20, milliseconds: 500));
        expect(failures(), [1, 2, 1]);
        expect(problems(), isEmpty);
        h.connection.dispose();
      });
    });
  });

  test('pairs with a code, stores the result and keeps signing the session as pair', () {
    fakeAsync((async) {
      final h = Harness(LinkTarget.pairing(PairLink(pcId: pcId, code: code, server: 'https://rooms.example.com', name: 'Study')));
      h.connection.start();
      async.flushMicrotasks();
      h.socket.receive({'type': 'remote-welcome', 'data': '{"iceServers":[]}'});
      h.socket.receive({'type': 'remote-online'});
      async.flushMicrotasks();
      final offer = h.socket.signals().first;
      expect(offer.phone, 'pair');
      expect(Signing.verify(code, 'phone', 'pair', offer.session, 'sdp', offer.payload, offer.auth), isTrue);

      h.pcSignal(code, 'pair', offer.session, 'sdp', jsonEncode({'type': 'answer', 'sdp': 'v=0'}));
      async.flushMicrotasks();
      h.peer.open();
      h.peer.receive({'type': 'welcome', 'protocol': 1, 'pc': 'Study PC', 'pcId': pcId});
      async.flushMicrotasks();
      expect(h.connection.status.phase, LinkPhase.pairing);
      expect(h.peer.sent.last, {'type': 'pair', 'name': 'Test phone'});

      h.peer.receive({'type': 'paired', 'phoneId': phoneId, 'secret': secret, 'pc': 'Study PC', 'pcId': pcId});
      async.flushMicrotasks();
      expect(h.connection.status.phase, LinkPhase.connected);
      expect(h.paired.single.phoneId, phoneId);
      expect(h.paired.single.secret, secret);
      expect(h.paired.single.server, 'https://rooms.example.com');
      expect(h.connection.pcName, 'Study PC');

      // The PC's late candidates for this session are still signed with the code, as "pair".
      h.pcSignal(code, 'pair', offer.session, 'ice', jsonEncode({'candidate': 'candidate:9 1 UDP 1 10.0.0.2 7000 typ host', 'mid': '0'}));
      async.flushMicrotasks();
      expect(h.peer.remoteCandidates.last.$1, contains('10.0.0.2'));

      // The next attempt uses the phone's own id and secret.
      h.peer.lose();
      async.elapse(const Duration(seconds: 2));
      h.socket.receive({'type': 'remote-welcome', 'data': '{"iceServers":[]}'});
      h.socket.receive({'type': 'remote-online'});
      async.flushMicrotasks();
      final next = h.socket.signals().first;
      expect(next.phone, phoneId);
      expect(Signing.verify(secret, 'phone', phoneId, next.session, 'sdp', next.payload, next.auth), isTrue);
      h.connection.dispose();
    });
  });

  test('a rejected hint stops retries and asks to pair again', () {
    fakeAsync((async) {
      final h = Harness(pairedTarget);
      h.connection.start();
      async.flushMicrotasks();
      h.socket.receive({'type': 'remote-welcome', 'data': '{"iceServers":[]}'});
      h.socket.receive({'type': 'remote-online'});
      async.flushMicrotasks();
      final session = h.socket.signals().first.session;
      h.pcSignal(secret, phoneId, session, 'rejected', 'unknown-phone', auth: '');
      async.flushMicrotasks();
      expect(h.connection.status.phase, LinkPhase.failed);
      expect(h.connection.status.message, 'This phone was removed from the PC. Pair it again.');
      expect(h.connection.status.needsPairing, isTrue);
      expect(h.connection.status.retryAt, isNull);
      async.elapse(const Duration(minutes: 5));
      expect(h.sockets, hasLength(1));
      h.connection.dispose();
    });
  });

  test('an expired pairing code says so', () {
    fakeAsync((async) {
      final h = Harness(LinkTarget.pairing(PairLink(pcId: pcId, code: code, server: 'https://rooms.example.com', name: 'Study')));
      h.connection.start();
      async.flushMicrotasks();
      h.socket.receive({'type': 'remote-welcome', 'data': '{"iceServers":[]}'});
      h.socket.receive({'type': 'remote-online'});
      async.flushMicrotasks();
      h.pcSignal(code, 'pair', h.socket.signals().first.session, 'rejected', 'pairing-expired', auth: '');
      async.flushMicrotasks();
      expect(h.connection.status.message, 'That code has expired');
      expect(h.connection.status.needsPairing, isTrue);
      h.connection.dispose();
    });
  });

  test('reconnects with backoff after the link drops, and at once on retryNow', () {
    fakeAsync((async) {
      final h = Harness(pairedTarget);
      void link() {
        h.socket.receive({'type': 'remote-welcome', 'data': '{"iceServers":[]}'});
        h.socket.receive({'type': 'remote-online'});
        async.flushMicrotasks();
        final session = h.socket.signals().first.session;
        h.pcSignal(secret, phoneId, session, 'sdp', jsonEncode({'type': 'answer', 'sdp': 'v=0'}));
        async.flushMicrotasks();
        h.peer.open();
        h.peer.receive({'type': 'welcome', 'protocol': 1, 'pc': 'Living room'});
        async.flushMicrotasks();
      }

      h.connection.start();
      async.flushMicrotasks();
      link();
      expect(h.connection.status.isConnected, isTrue);

      h.peer.lose();
      async.flushMicrotasks();
      expect(h.connection.status.phase, LinkPhase.failed);
      expect(h.connection.status.message, 'Lost the connection to the PC.');
      expect(h.connection.status.retryAt, isNotNull);
      expect(h.peers.first.closed, isTrue);
      expect(h.sockets.first.closed, isTrue);
      async.elapse(const Duration(milliseconds: 1100));
      expect(h.sockets, hasLength(2));
      link();
      expect(h.connection.status.isConnected, isTrue);

      // The socket fails twice: the waits grow.
      h.peer.lose();
      async.elapse(const Duration(milliseconds: 1100));
      h.socket.drop();
      async.flushMicrotasks();
      expect(h.connection.status.phase, LinkPhase.failed);
      async.elapse(const Duration(milliseconds: 1500));
      expect(h.sockets, hasLength(3), reason: 'second failure waits 2 s');
      async.elapse(const Duration(milliseconds: 600));
      expect(h.sockets, hasLength(4));

      h.socket.drop();
      async.flushMicrotasks();
      h.connection.retryNow();
      async.flushMicrotasks();
      expect(h.sockets, hasLength(5));
      h.connection.dispose();
    });
  });

  test('the room server refusing ends with its reason', () {
    fakeAsync((async) {
      final h = Harness(pairedTarget);
      h.connection.start();
      async.flushMicrotasks();
      h.socket.receive({'type': 'error', 'text': 'This phone app is older than the room server. Update BlackPearl Mobile.'});
      async.flushMicrotasks();
      expect(h.connection.status.phase, LinkPhase.failed);
      expect(h.connection.status.message, 'This phone app is older than the room server. Update BlackPearl Mobile.');
      expect(h.connection.status.retryAt!.difference(clock.now()).inSeconds, greaterThanOrEqualTo(29));
      h.connection.dispose();
    });
  });

  test('a PC that never answers times out with a hint', () {
    fakeAsync((async) {
      final h = Harness(pairedTarget);
      h.connection.start();
      async.flushMicrotasks();
      h.socket.receive({'type': 'remote-welcome', 'data': '{"iceServers":[]}'});
      h.socket.receive({'type': 'remote-online'});
      async.flushMicrotasks();
      async.elapse(const Duration(seconds: 19));
      expect(h.connection.status.phase, LinkPhase.linking);
      async.elapse(const Duration(milliseconds: 1500));
      expect(h.connection.status.phase, LinkPhase.failed);
      expect(h.connection.status.message, contains('Phone remote is on'));
      h.connection.dispose();
    });
  });

  test("a pairing code the PC doesn't answer isn't tried again: it asks for a new code", () {
    fakeAsync((async) {
      final h = Harness(LinkTarget.pairing(PairLink(pcId: pcId, code: code, server: 'https://rooms.example.com', name: 'Study')));
      h.connection.start();
      async.flushMicrotasks();
      h.socket.receive({'type': 'remote-welcome', 'data': '{"iceServers":[]}'});
      h.socket.receive({'type': 'remote-online'});
      async.flushMicrotasks();
      async.elapse(const Duration(seconds: 21));
      expect(h.connection.status.phase, LinkPhase.failed);
      expect(h.connection.status.needsPairing, isTrue);
      expect(h.connection.status.retryAt, isNull);
      expect(h.connection.halted, isTrue);
      async.elapse(const Duration(minutes: 5));
      expect(h.sockets, hasLength(1), reason: 'the dead code is not sent again');
      h.connection.dispose();
    });
  });

  test("a room server that answers without taking the connection says so, and asks again slowly", () {
    fakeAsync((async) {
      final connection = RemoteConnection(
        target: pairedTarget,
        identity: const PhoneIdentity(appVersion: '1.2.3', device: 'Test phone'),
        connectSocket: (uri) async => throw Exception("WebSocketException: Connection to 'https://rooms.example.com:0/remote#' was not upgraded to websocket, HTTP status code: 404"),
        createPeer: (servers, relay) async => FakePeer(servers, relay),
      );
      connection.start();
      async.flushMicrotasks();
      expect(connection.status.phase, LinkPhase.failed);
      expect(connection.status.message, contains("didn't take the connection"));
      expect(connection.status.retryAt!.difference(clock.now()).inSeconds, greaterThanOrEqualTo(29));
      connection.dispose();
    });
  });

  test("a sign-in page answering for the room server (hotel Wi-Fi) is the phone's internet, not the server", () {
    fakeAsync((async) {
      final connection = RemoteConnection(
        target: pairedTarget,
        identity: const PhoneIdentity(appVersion: '1.2.3', device: 'Test phone'),
        connectSocket: (uri) async => throw Exception("WebSocketException: Connection to 'https://rooms.example.com:0/remote#' was not upgraded to websocket, HTTP status code: 200"),
        createPeer: (servers, relay) async => FakePeer(servers, relay),
      );
      connection.start();
      async.flushMicrotasks();
      expect(connection.status.message, contains('Check your internet connection'));
      expect(connection.status.retryAt!.difference(clock.now()).inSeconds, lessThan(5));
      connection.dispose();
    });
  });

  test('coming back to the app while the link is still closing leaves it connecting, not stopped', () {
    fakeAsync((async) {
      final h = Harness(pairedTarget);
      h.connection.start();
      async.flushMicrotasks();
      h.socket.receive({'type': 'remote-welcome', 'data': '{"iceServers":[]}'});
      h.socket.receive({'type': 'remote-online'});
      async.flushMicrotasks();
      final closing = h.peer.closeGate = Completer<void>();
      // Back before the stop has finished closing the peer connection.
      unawaited(h.connection.stop());
      h.connection.resume();
      async.flushMicrotasks();
      closing.complete();
      async.flushMicrotasks();
      expect(h.connection.running, isTrue);
      expect(h.connection.status.phase, isNot(LinkPhase.idle));
      h.connection.dispose();
    });
  });

  test("the PC's protocol error is shown and not retried; other errors are notices", () {
    fakeAsync((async) {
      final h = Harness(pairedTarget);
      h.connection.start();
      async.flushMicrotasks();
      h.socket.receive({'type': 'remote-welcome', 'data': '{"iceServers":[]}'});
      h.socket.receive({'type': 'remote-online'});
      async.flushMicrotasks();
      h.pcSignal(secret, phoneId, h.socket.signals().first.session, 'sdp', jsonEncode({'type': 'answer', 'sdp': 'v=0'}));
      async.flushMicrotasks();
      h.peer.open();
      h.peer.receive({'type': 'welcome', 'protocol': 1});
      async.flushMicrotasks();
      final notices = <String?>[];
      h.connection.notice.addListener(() => notices.add(h.connection.notice.value));
      h.peer.receive({'type': 'error', 'code': 'not-allowed', 'message': 'Only Alex can control this video.'});
      expect(notices, contains('Only Alex can control this video.'));
      expect(h.connection.status.isConnected, isTrue);
      h.peer.receive({'type': 'error', 'code': 'protocol', 'message': 'Update BlackPearl Mobile to control this PC.'});
      async.flushMicrotasks();
      expect(h.connection.status.phase, LinkPhase.failed);
      expect(h.connection.status.retryAt, isNull);
      expect(h.connection.status.message, 'Update BlackPearl Mobile to control this PC.');
      h.connection.dispose();
    });
  });

  test('a room server socket that goes silent is replaced', () {
    fakeAsync((async) {
      final h = Harness(pairedTarget);
      h.connection.start();
      async.flushMicrotasks();
      h.socket.receive({'type': 'remote-welcome', 'data': '{"iceServers":[]}'});
      h.socket.receive({'type': 'remote-offline'});
      async.flushMicrotasks();
      h.socket.answerPings = false;
      async.elapse(const Duration(seconds: 50));
      expect(h.sockets, hasLength(1));
      async.elapse(const Duration(seconds: 30));
      expect(h.sockets.first.closed, isTrue);
      expect(h.sockets.length, 2, reason: 'a new socket after the silence and a short wait');
      h.connection.dispose();
    });
  });

  test('a failure only the user can fix stays stopped through resumes, network changes and backgrounding', () {
    fakeAsync((async) {
      final h = Harness(pairedTarget);
      h.connection.start();
      async.flushMicrotasks();
      h.socket.receive({'type': 'remote-welcome', 'data': '{"iceServers":[]}'});
      h.socket.receive({'type': 'remote-online'});
      async.flushMicrotasks();
      h.pcSignal(secret, phoneId, h.socket.signals().first.session, 'rejected', 'unknown-phone', auth: '');
      async.flushMicrotasks();
      expect(h.connection.status.needsPairing, isTrue);

      h.connection.resume();
      h.connection.networkChanged();
      async.elapse(const Duration(minutes: 1));
      unawaited(h.connection.stop());
      async.flushMicrotasks();
      h.connection.resume();
      async.elapse(const Duration(minutes: 1));
      expect(h.sockets, hasLength(1), reason: 'nothing starts again on its own');
      expect(h.connection.status.phase, LinkPhase.failed);
      expect(h.connection.status.needsPairing, isTrue, reason: '"Scan a new code" stays on screen');
      expect(h.connection.status.message, 'This phone was removed from the PC. Pair it again.');

      // The user asking does start again.
      h.connection.retryNow();
      async.flushMicrotasks();
      expect(h.sockets, hasLength(2));
      expect(h.connection.status.phase, LinkPhase.connecting);
      h.connection.dispose();
    });
  });

  test("a PC that welcomes but never pairs times out and asks for a new code", () {
    fakeAsync((async) {
      final h = Harness(LinkTarget.pairing(PairLink(pcId: pcId, code: code, server: 'https://rooms.example.com', name: 'Study')));
      h.connection.start();
      async.flushMicrotasks();
      h.socket.receive({'type': 'remote-welcome', 'data': '{"iceServers":[]}'});
      h.socket.receive({'type': 'remote-online'});
      async.flushMicrotasks();
      h.pcSignal(code, 'pair', h.socket.signals().first.session, 'sdp', jsonEncode({'type': 'answer', 'sdp': 'v=0'}));
      async.flushMicrotasks();
      h.peer.open();
      h.peer.receive({'type': 'welcome', 'protocol': 1, 'pc': 'Study PC'});
      async.flushMicrotasks();
      expect(h.connection.status.phase, LinkPhase.pairing);
      async.elapse(const Duration(seconds: 19));
      expect(h.connection.status.phase, LinkPhase.pairing);
      async.elapse(const Duration(seconds: 2));
      expect(h.connection.status.phase, LinkPhase.failed);
      expect(h.connection.status.message, "The PC didn't finish pairing this phone");
      expect(h.connection.status.needsPairing, isTrue);
      expect(h.peer.closed, isTrue);
      expect(h.paired, isEmpty);
      h.connection.dispose();
    });
  });

  test("an answer applied after a new session started neither fails nor marks the new session", () {
    fakeAsync((async) {
      final h = Harness(pairedTarget);
      h.connection.start();
      async.flushMicrotasks();
      h.socket.receive({'type': 'remote-welcome', 'data': '{"iceServers":[]}'});
      h.socket.receive({'type': 'remote-online'});
      async.flushMicrotasks();
      final first = h.peer;
      final gate = first.answerGate = Completer<void>();
      final firstSession = h.socket.signals().first.session;
      h.pcSignal(secret, phoneId, firstSession, 'sdp', jsonEncode({'type': 'answer', 'sdp': 'old'}));
      async.flushMicrotasks();

      // The PC comes online again: a new session with a new peer, while the old answer is still being applied.
      h.socket.receive({'type': 'remote-online'});
      async.flushMicrotasks();
      expect(h.peers, hasLength(2));
      final second = h.peer;
      final secondSession = h.socket.signals().where((s) => s.session != firstSession).first.session;

      gate.complete();
      async.flushMicrotasks();
      // The new session has no answer yet, so its candidates still wait.
      h.pcSignal(
        secret,
        phoneId,
        secondSession,
        'ice',
        jsonEncode({'candidate': 'candidate:3 1 UDP 1 192.168.1.6 6001 typ host', 'mid': '0'}),
      );
      async.flushMicrotasks();
      expect(second.remoteCandidates, isEmpty, reason: "the old session's answer doesn't count for the new one");
      h.pcSignal(secret, phoneId, secondSession, 'sdp', jsonEncode({'type': 'answer', 'sdp': 'new'}));
      async.flushMicrotasks();
      expect(second.answer, 'new');
      expect(second.remoteCandidates.single.$1, contains('192.168.1.6'));
      expect(h.connection.status.phase, LinkPhase.linking);
      h.connection.dispose();
    });
  });

  test("an old session's failed answer doesn't tear down the new one", () {
    fakeAsync((async) {
      final h = Harness(pairedTarget);
      h.connection.start();
      async.flushMicrotasks();
      h.socket.receive({'type': 'remote-welcome', 'data': '{"iceServers":[]}'});
      h.socket.receive({'type': 'remote-online'});
      async.flushMicrotasks();
      final gate = h.peer.answerGate = Completer<void>();
      h.pcSignal(secret, phoneId, h.socket.signals().first.session, 'sdp', jsonEncode({'type': 'answer', 'sdp': 'old'}));
      async.flushMicrotasks();
      h.socket.receive({'type': 'remote-online'});
      async.flushMicrotasks();
      final second = h.peer;

      gate.completeError(StateError('closed'));
      async.flushMicrotasks();
      expect(h.connection.status.phase, LinkPhase.linking);
      expect(second.closed, isFalse);
      expect(h.sockets.single.closed, isFalse);
      h.connection.dispose();
    });
  });

  group('media links (PHONE-REMOTE.md, "Media links")', () {
    // Links up over [path] with a PC whose welcome lists [features].
    void link(FakeAsync async, Harness h, NetworkPath path, List<String> features) {
      h.connection.start();
      async.flushMicrotasks();
      h.socket.receive({'type': 'remote-welcome', 'data': '{"iceServers":["stun:stun.example.com:3478"],"forceRelay":true}'});
      h.socket.receive({'type': 'remote-online'});
      async.flushMicrotasks();
      h.pcSignal(secret, phoneId, h.socket.signals().first.session, 'sdp', jsonEncode({'type': 'answer', 'sdp': 'v=0'}));
      async.flushMicrotasks();
      h.peer.currentPath = path;
      h.peer.open();
      h.peer.onMediaOpen?.call();
      h.peer.receive({'type': 'welcome', 'protocol': 1, 'pc': 'Living room', 'features': features});
      async.flushMicrotasks();
    }

    List<Map<String, dynamic>> signals(FakePeer peer) => peer.sent.where((m) => m['type'] == 'media-link').toList();

    test('away from home the phone opens four, signaled on the link, and reads video on them', () {
      fakeAsync((async) {
        final h = Harness(pairedTarget, mediaLinks: true);
        link(async, h, NetworkPath.relayed, ['ping', 'media-links']);
        expect(h.lanes, hasLength(4));
        expect(h.lanes.first.iceServers, ['stun:stun.example.com:3478']);
        expect(h.lanes.first.forceRelay, isTrue, reason: 'made as the link was');
        final sent = signals(h.peer);
        expect(sent.where((m) => m['sdp'] == 'v=0 lane offer').map((m) => m['link']), [1, 2, 3, 4]);
        expect(sent.where((m) => m['link'] == 1).toList(), [
          {'type': 'media-link', 'link': 1, 'sdp': 'v=0 lane offer'},
          {'type': 'media-link', 'link': 1, 'candidate': 'candidate:7 1 UDP 1 203.0.113.9 40000 typ relay', 'mid': '0'},
        ], reason: 'candidates found before the offer is out wait for it: the PC knows no media link until its offer');

        // A candidate before the answer waits for it.
        h.peer.receive({'type': 'media-link', 'link': 1, 'candidate': 'candidate:3 1 UDP 1 198.51.100.4 5000 typ relay', 'mid': '0'});
        async.flushMicrotasks();
        expect(h.lanes[0].remoteCandidates, isEmpty);
        h.peer.receive({'type': 'media-link', 'link': 1, 'sdp': 'v=0 lane answer'});
        async.flushMicrotasks();
        expect(h.lanes[0].answer, 'v=0 lane answer');
        expect(h.lanes[0].remoteCandidates, [('candidate:3 1 UDP 1 198.51.100.4 5000 typ relay', '0')]);

        // Open, it carries the reads, and the link's own channel none.
        h.lanes[0].open();
        h.lanes[1].open();
        final media = h.connection.media!;
        expect(media.lanes, 2);
        final reads = [for (var i = 0; i < 4; i++) media.read('file/x', i * 10, 10)];
        expect(h.lanes[0].sent.map((m) => m['offset']), [0, 20]);
        expect(h.lanes[1].sent.map((m) => m['offset']), [10, 30]);
        expect(h.peer.sent.where((m) => m['type'] == 'read'), isEmpty);
        // Nothing holds back reads for an answer while video doesn't share the link's connection.
        var answered = false;
        h.connection.ask('browse', {}).ignore();
        h.connection.answered(const Duration(seconds: 4)).then((_) => answered = true);
        async.flushMicrotasks();
        expect(answered, isTrue);
        for (final read in reads) {
          read.future.ignore();
        }
        h.connection.dispose();
        async.flushMicrotasks();
        expect(h.lanes.every((lane) => lane.closed), isTrue);
      });
    });

    test('one the PC closes is opened again, and one that fails later each time', () {
      fakeAsync((async) {
        final h = Harness(pairedTarget, mediaLinks: true);
        // Without pings, so the link stays up however long the test waits.
        link(async, h, NetworkPath.away, ['media-links']);
        expect(h.lanes, hasLength(4));
        h.lanes[0].open();
        h.peer.receive({'type': 'media-link', 'link': 1, 'closed': true});
        async.flushMicrotasks();
        expect(h.lanes[0].closed, isTrue);
        expect(signals(h.peer).where((m) => m['close'] == true), isEmpty, reason: 'the PC closed it; nothing to tell it');
        async.elapse(const Duration(seconds: 6));
        expect(h.lanes, hasLength(5));
        expect(signals(h.peer).where((m) => m['sdp'] != null).last['link'], 1);
        // Never opening in time counts as a failure; the link closes it and tells the PC.
        async.elapse(const Duration(seconds: 25));
        expect(signals(h.peer).where((m) => m['close'] == true).map((m) => m['link']), containsAll([1, 2, 3, 4]));
        final before = h.lanes.length;
        async.elapse(const Duration(seconds: 30));
        expect(h.lanes.length, greaterThan(before), reason: 'tried again after a wait');
        h.connection.dispose();
        async.flushMicrotasks();
      });
    });

    test('none at home, nor with a PC that takes none; and they close when the phone comes home', () {
      fakeAsync((async) {
        final home = Harness(pairedTarget, mediaLinks: true);
        link(async, home, NetworkPath.home, ['ping', 'media-links']);
        async.elapse(const Duration(seconds: 30));
        expect(home.lanes, isEmpty);
        home.connection.dispose();

        final older = Harness(pairedTarget, mediaLinks: true);
        link(async, older, NetworkPath.relayed, ['ping']);
        async.elapse(const Duration(seconds: 30));
        expect(older.lanes, isEmpty);
        older.connection.dispose();

        final moving = Harness(pairedTarget, mediaLinks: true);
        link(async, moving, NetworkPath.away, ['ping', 'media-links']);
        expect(moving.lanes, hasLength(4));
        moving.peer.currentPath = NetworkPath.home;
        async.elapse(const Duration(seconds: 11));
        expect(moving.lanes.every((lane) => lane.closed), isTrue);
        expect(signals(moving.peer).where((m) => m['close'] == true).map((m) => m['link']), [1, 2, 3, 4]);
        async.elapse(const Duration(seconds: 60));
        expect(moving.lanes, hasLength(4), reason: 'none opened again at home');
        moving.connection.dispose();
        async.flushMicrotasks();
      });
    });
  });

  group('checking the link (PHONE-REMOTE.md, "Checking the link")', () {
    // Links up with a PC whose welcome lists [features].
    void link(FakeAsync async, Harness h, List<String> features) {
      h.socket.receive({'type': 'remote-welcome', 'data': '{"iceServers":[]}'});
      h.socket.receive({'type': 'remote-online'});
      async.flushMicrotasks();
      h.pcSignal(secret, phoneId, h.socket.signals().first.session, 'sdp', jsonEncode({'type': 'answer', 'sdp': 'v=0'}));
      async.flushMicrotasks();
      h.peer.open();
      h.peer.receive({'type': 'welcome', 'protocol': 1, 'pc': 'Living room', 'features': features});
      async.flushMicrotasks();
    }

    // The failures the link reports from now on.
    List<String> watchLoss(Harness h) {
      final lost = <String>[];
      h.connection.addListener(() {
        if (h.connection.status.phase == LinkPhase.failed) lost.add(h.connection.status.message ?? '');
      });
      return lost;
    }

    List<Map<String, dynamic>> pings(FakePeer peer) => peer.sent.where((m) => m['type'] == 'ping').toList();
    void answer(FakePeer peer) {
      for (final ping in pings(peer)) {
        peer.receive({'type': 'pong', 'number': ping['number']});
      }
      peer.sent.removeWhere((m) => m['type'] == 'ping');
    }

    test('a PC that answers pings keeps the link; one that goes silent loses it, and the phone connects again', () {
      fakeAsync((async) {
        final h = Harness(pairedTarget);
        h.connection.start();
        async.flushMicrotasks();
        link(async, h, ['library', 'ping']);
        expect(h.connection.status.isConnected, isTrue);

        for (var i = 0; i < 12; i++) {
          async.elapse(const Duration(seconds: 10));
          expect(pings(h.peer), hasLength(1), reason: 'a ping every 10 seconds');
          answer(h.peer);
        }
        expect(h.connection.status.isConnected, isTrue, reason: 'two minutes of answered pings');

        // The link stops carrying anything; WebRTC still calls it connected.
        async.elapse(const Duration(seconds: 25));
        expect(h.connection.status.isConnected, isTrue, reason: 'not before 25 seconds of silence');
        final lost = watchLoss(h);
        async.elapse(const Duration(seconds: 4));
        expect(lost, isEmpty, reason: 'not before the check after 25 seconds of silence');
        async.elapse(const Duration(seconds: 7));
        expect(lost, ['Lost the connection to the PC.']);
        expect(h.peers.first.closed, isTrue);
        async.elapse(const Duration(seconds: 2));
        expect(h.sockets, hasLength(2), reason: 'it connects again, as after any lost link');
        h.connection.dispose();
      });
    });

    test("anything from the PC counts, not only pongs", () {
      fakeAsync((async) {
        final h = Harness(pairedTarget);
        h.connection.start();
        async.flushMicrotasks();
        link(async, h, ['ping']);
        for (var i = 0; i < 10; i++) {
          async.elapse(const Duration(seconds: 10));
          h.peer.receive({'type': 'state', 'media': false});
        }
        expect(h.connection.status.isConnected, isTrue);
        h.connection.dispose();
      });
    });

    test("a PC from before pings is never pinged, and its silence never ends the link", () {
      fakeAsync((async) {
        final h = Harness(pairedTarget);
        h.connection.start();
        async.flushMicrotasks();
        link(async, h, ['library']);
        async.elapse(const Duration(minutes: 10));
        expect(pings(h.peer), isEmpty);
        expect(h.connection.status.isConnected, isTrue);
        unawaited(h.connection.ask('browse', const {}).catchError((Object _) => <String, dynamic>{}));
        async.elapse(const Duration(seconds: 30));
        expect(pings(h.peer), isEmpty, reason: 'a request that times out sends no ping either');
        expect(h.connection.status.isConnected, isTrue);
        h.connection.dispose();
      });
    });

    test('a request that times out checks the link at once', () {
      fakeAsync((async) {
        // Silence alone would take ten minutes here: the request's check is what finds the lost link.
        final h = Harness(pairedTarget, linkSilence: const Duration(minutes: 10));
        h.connection.start();
        async.flushMicrotasks();
        link(async, h, ['ping']);
        Object? error;
        unawaited(h.connection.ask('browse', const {}).catchError((Object e) {
          error = e;
          return <String, dynamic>{};
        }));
        async.elapse(const Duration(seconds: 20));
        expect((error as RemoteRequestException?)?.code, 'timeout');
        expect(pings(h.peer), isNotEmpty);
        expect(h.connection.status.isConnected, isTrue);
        final lost = watchLoss(h);
        async.elapse(const Duration(seconds: 9));
        expect(lost, ['Lost the connection to the PC.']);
        h.connection.dispose();
      });
    });

    test('a request that times out on a live link keeps it', () {
      fakeAsync((async) {
        final h = Harness(pairedTarget, linkSilence: const Duration(minutes: 10));
        h.connection.start();
        async.flushMicrotasks();
        link(async, h, ['ping']);
        unawaited(h.connection.ask('browse', const {}).catchError((Object _) => <String, dynamic>{}));
        async.elapse(const Duration(seconds: 20, milliseconds: 1));
        answer(h.peer);
        async.elapse(const Duration(seconds: 10));
        expect(h.connection.status.isConnected, isTrue);
        h.connection.dispose();
      });
    });

    test('coming back to the app checks the link at once', () {
      fakeAsync((async) {
        final h = Harness(pairedTarget, linkSilence: const Duration(minutes: 10));
        h.connection.start();
        async.flushMicrotasks();
        link(async, h, ['ping']);
        final lost = watchLoss(h);
        h.connection.resume();
        expect(pings(h.peer), hasLength(1));
        async.elapse(const Duration(seconds: 7));
        expect(lost, isEmpty, reason: 'the PC has 8 seconds to answer');
        async.elapse(const Duration(seconds: 2));
        expect(lost, ['Lost the connection to the PC.']);
        h.connection.dispose();
      });
    });

    test('a check whose wait was cut by sleep asks again rather than judging', () {
      fakeAsync((async) {
        final h = Harness(pairedTarget, linkSilence: const Duration(minutes: 10));
        h.connection.start();
        async.flushMicrotasks();
        link(async, h, ['ping']);
        final lost = watchLoss(h);
        h.connection.resume();
        expect(pings(h.peer), hasLength(1));
        // The phone sleeps through the wait; its timer runs only once it wakes.
        async.elapseBlocking(const Duration(minutes: 2));
        async.elapse(const Duration(seconds: 1));
        expect(lost, isEmpty);
        expect(pings(h.peer).length, greaterThan(1), reason: 'it asks again');
        answer(h.peer);
        async.elapse(const Duration(seconds: 9));
        expect(lost, isEmpty);
        expect(h.connection.status.isConnected, isTrue);
        h.connection.dispose();
      });
    });

    test("silence while the app was frozen isn't taken for a lost link; the phone checks at once instead", () {
      fakeAsync((async) {
        final h = Harness(pairedTarget);
        h.connection.start();
        async.flushMicrotasks();
        link(async, h, ['ping']);
        async.elapse(const Duration(seconds: 10));
        answer(h.peer);
        // Frozen for five minutes: no timer runs, though time goes on.
        async.elapseBlocking(const Duration(minutes: 5));
        async.elapse(const Duration(seconds: 1));
        expect(h.connection.status.isConnected, isTrue, reason: 'the late check probes rather than judges');
        expect(pings(h.peer), isNotEmpty);
        for (var i = 0; i < 4; i++) {
          answer(h.peer);
          async.elapse(const Duration(seconds: 10));
        }
        expect(h.connection.status.isConnected, isTrue, reason: 'a PC that answers keeps the link after the app wakes');
        h.connection.dispose();
      });
    });
  });

  group("the app's log", () {
    late List<Breadcrumb> notes;
    setUp(() {
      Trail.reset();
      notes = Trail.recorded = [];
    });
    tearDown(Trail.reset);

    List<Breadcrumb> problems() => notes.where((n) => n.message?.startsWith('problem: ') ?? false).toList();
    String everything() => jsonEncode([
      for (final n in notes) {'message': n.message, 'data': n.data},
    ]);

    test('notes how a link came up, and nothing that names the PC, the server, the session or what plays', () {
      fakeAsync((async) {
        final h = Harness(pairedTarget);
        h.connection.start();
        async.flushMicrotasks();
        h.socket.receive({
          'type': 'remote-welcome',
          'data': jsonEncode({
            'iceServers': ['stun:stun.example.com:3478'],
            'forceRelay': false,
          }),
        });
        h.socket.receive({'type': 'remote-online'});
        async.flushMicrotasks();
        final session = h.socket.signals().first.session;
        h.pcSignal(secret, phoneId, session, 'sdp', jsonEncode({'type': 'answer', 'sdp': 'v=0'}));
        async.flushMicrotasks();
        h.peer.open();
        h.peer.receive({'type': 'welcome', 'protocol': 1, 'pc': 'Living room', 'features': ['ping']});
        async.flushMicrotasks();
        h.peer.receive({'type': 'state', 'media': true, 'title': 'Night Signal', 'playing': true, 'positionMs': 0, 'durationMs': 1});
        async.flushMicrotasks();

        expect(notes.map((n) => n.message), [
          'start',
          'connecting through the room server',
          'room server socket open',
          'room server: the PC is online',
          'offering a link',
          'the PC answered the offer',
          'channel open',
          'welcomed',
          'connected',
          'path',
        ]);
        expect(notes.every((n) => n.category == 'link'), isTrue);
        expect(notes[4].data, {'homeNetwork': false, 'relayOnly': false, 'iceServers': 1});
        expect(notes.last.data, {'path': 'home'});
        for (final private in ['Living room', 'example.com', 'Night Signal', 'Test phone', session, secret, phoneId, pcId]) {
          expect(everything(), isNot(contains(private)));
        }
        expect(problems(), isEmpty);
        h.connection.dispose();
      });
    });

    test('a link that keeps failing is reported once, at the third failure in a row, by its code', () {
      fakeAsync((async) {
        final h = Harness(pairedTarget);
        h.connection.start();
        async.flushMicrotasks();
        for (var i = 1; i <= 5; i++) {
          h.socket.receive({'type': 'remote-welcome', 'data': '{"iceServers":[]}'});
          h.socket.receive({'type': 'remote-online'});
          async.flushMicrotasks();
          // No answer within 20 seconds.
          async.elapse(const Duration(seconds: 20, milliseconds: 500));
          expect(h.connection.status.phase, LinkPhase.failed);
          expect(problems(), hasLength(i < 3 ? 0 : 1), reason: 'after failure $i');
          // The next attempt, after the backoff.
          async.elapse(const Duration(seconds: 16));
        }
        expect(problems().single.message, 'problem: no-answer');
        expect(problems().single.data, {'failures': 3, 'permanent': false, 'homeNetwork': false});
        expect(notes.where((n) => n.message == 'failed').map((n) => n.data!['failures']), [1, 2, 3, 4, 5]);
        h.connection.dispose();
      });
    });

    test('a streak that began without internet is reported once a reportable failure comes', () {
      fakeAsync((async) {
        final sockets = <FakeSocket>[];
        var refusals = 3;
        final connection = RemoteConnection(
          target: pairedTarget,
          identity: const PhoneIdentity(appVersion: '1.2.3', device: 'Test phone'),
          connectSocket: (uri) async {
            if (refusals-- > 0) throw const SocketException('Network is unreachable');
            return sockets.last = (sockets..add(FakeSocket())).last;
          },
          createPeer: (servers, relay) async => FakePeer(servers, relay),
        );
        connection.start();
        // Three failures without internet (retries after 1, 2 and 4 seconds), then the room server answers.
        async.elapse(const Duration(seconds: 8));
        expect(problems(), isEmpty);
        sockets.single.receive({'type': 'remote-welcome', 'data': '{"iceServers":[]}'});
        sockets.single.receive({'type': 'remote-online'});
        async.flushMicrotasks();
        async.elapse(const Duration(seconds: 20, milliseconds: 500));
        expect(problems().single.message, 'problem: no-answer');
        expect(problems().single.data, containsPair('failures', 4));
        connection.dispose();
      });
    });

    test("a phone without internet is noted but not reported, and the error's text stays out", () {
      fakeAsync((async) {
        final connection = RemoteConnection(
          target: pairedTarget,
          identity: const PhoneIdentity(appVersion: '1.2.3', device: 'Test phone'),
          connectSocket: (uri) async => throw SocketException('Failed host lookup: ${uri.host}'),
          createPeer: (_, _) async => throw UnimplementedError(),
        );
        connection.start();
        async.elapse(const Duration(minutes: 3));
        expect(connection.status.phase, LinkPhase.failed);
        final failed = notes.where((n) => n.message == 'failed').toList();
        expect(failed.length, greaterThan(3));
        expect(failed.map((n) => n.data!['why']).toSet(), {'room-unreachable'});
        expect(problems(), isEmpty);
        expect(everything(), isNot(contains('example.com')));
        connection.dispose();
      });
    });

    test("what the room server says when it refuses stays out of the log", () {
      fakeAsync((async) {
        final h = Harness(pairedTarget);
        h.connection.start();
        async.flushMicrotasks();
        h.socket.receive({'type': 'error', 'text': 'Room 4F2K for Anna at rooms.example.com is full'});
        async.flushMicrotasks();
        expect(notes.last.data, containsPair('why', 'room-error'));
        expect(everything(), isNot(contains('Anna')));
        expect(everything(), isNot(contains('4F2K')));
        h.connection.dispose();
      });
    });

    test('a request that times out is reported by its name only, once per half hour', () {
      fakeAsync((async) {
        final h = Harness(pairedTarget, linkSilence: const Duration(minutes: 10));
        h.connection.start();
        async.flushMicrotasks();
        h.socket.receive({'type': 'remote-welcome', 'data': '{"iceServers":[]}'});
        h.socket.receive({'type': 'remote-online'});
        async.flushMicrotasks();
        h.pcSignal(secret, phoneId, h.socket.signals().first.session, 'sdp', jsonEncode({'type': 'answer', 'sdp': 'v=0'}));
        async.flushMicrotasks();
        h.peer.open();
        h.peer.receive({'type': 'welcome', 'protocol': 1, 'pc': 'Living room'});
        async.flushMicrotasks();
        for (var i = 0; i < 2; i++) {
          unawaited(h.connection.ask('watch', const {'id': 'Night Signal'}).catchError((Object _) => <String, dynamic>{}));
          async.elapse(const Duration(seconds: 20, milliseconds: 500));
        }
        expect(problems().single.message, 'problem: request-timeout');
        expect(problems().single.data, {'request': 'watch'});
        expect(everything(), isNot(contains('Night Signal')));
        h.connection.dispose();
      });
    });

    test("polled requests that go unanswered are one note, not a problem, and keep other requests' reports", () {
      fakeAsync((async) {
        final h = Harness(pairedTarget, linkSilence: const Duration(minutes: 10));
        h.connection.start();
        async.flushMicrotasks();
        h.socket.receive({'type': 'remote-welcome', 'data': '{"iceServers":[]}'});
        h.socket.receive({'type': 'remote-online'});
        async.flushMicrotasks();
        h.pcSignal(secret, phoneId, h.socket.signals().first.session, 'sdp', jsonEncode({'type': 'answer', 'sdp': 'v=0'}));
        async.flushMicrotasks();
        h.peer.open();
        h.peer.receive({'type': 'welcome', 'protocol': 1, 'pc': 'Living room'});
        async.flushMicrotasks();
        Future<void> clock() => h.connection
            .ask('clock', const {}, timeout: const Duration(seconds: 3), polled: true)
            .then((_) {}, onError: (Object _) {});
        int clockNotes() => notes.where((n) => n.message == 'request timed out' && n.data!['request'] == 'clock').length;

        for (var i = 0; i < 5; i++) {
          unawaited(clock());
          async.elapse(const Duration(seconds: 3, milliseconds: 100));
        }
        expect(clockNotes(), 1);
        expect(problems(), isEmpty);

        // Answered once, the next unanswered run is noted again.
        unawaited(clock());
        async.flushMicrotasks();
        final asked = h.peer.sent.lastWhere((m) => m['type'] == 'clock');
        h.peer.receive({'type': 'clock', 'request': asked['request'], 'positionMs': 1000, 'playing': true});
        async.flushMicrotasks();
        unawaited(clock());
        async.elapse(const Duration(seconds: 3, milliseconds: 100));
        expect(clockNotes(), 2);

        unawaited(h.connection.ask('watch', const {'id': 'Night Signal'}).catchError((Object _) => <String, dynamic>{}));
        async.elapse(const Duration(seconds: 20, milliseconds: 500));
        expect(problems().single.data, {'request': 'watch'});
        h.connection.dispose();
      });
    });
  });
}
