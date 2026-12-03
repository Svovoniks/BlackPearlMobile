import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:blackpearl_mobile/update/android_update_platform.dart';
import 'package:flutter_test/flutter_test.dart';

final file = List<int>.generate(50000, (i) => i * 13 % 251);

/// A download server on this computer. [answer] gets each request's Range start (0 without one) and the request number,
/// and says what to do.
class FakeServer {
  FakeServer._(this._server);
  final HttpServer _server;
  final ranges = <String?>[];
  late Future<void> Function(HttpRequest request, int offset, int number) answer;

  static Future<FakeServer> start() async {
    final server = FakeServer._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));
    server._server.listen((request) async {
      final range = request.headers.value(HttpHeaders.rangeHeader);
      server.ranges.add(range);
      final offset = int.tryParse(RegExp(r'^bytes=(\d+)-$').firstMatch(range ?? '')?.group(1) ?? '') ?? 0;
      await server.answer(request, offset, server.ranges.length);
    });
    return server;
  }

  Uri get url => Uri.parse('http://${_server.address.host}:${_server.port}/BlackPearl.apk');
  Future<void> close() => _server.close(force: true);

  /// Sends the file from [offset] as a 206 (or the whole file as a 200), cutting the connection after [cutAfter] bytes.
  /// [promised] more bytes than it has are announced, so a cut after the last one still breaks off.
  static Future<void> send(HttpRequest request, int offset, {int? cutAfter, int promised = 0}) async {
    final response = request.response;
    final body = file.sublist(offset);
    if (offset > 0) {
      response.statusCode = HttpStatus.partialContent;
      response.headers.set(HttpHeaders.contentRangeHeader, 'bytes $offset-${file.length - 1}/${file.length}');
    }
    response.contentLength = body.length + promised;
    response.persistentConnection = false;
    if (cutAfter == null) {
      response.add(body);
      await response.close();
      return;
    }
    final socket = await response.detachSocket();
    socket.add(body.sublist(0, cutAfter.clamp(0, body.length)));
    await socket.flush();
    socket.destroy();
  }
}

/// Takes the first 10,000 bytes into the real file, then fails as Android does on a full phone. Like a real file, the
/// error shows only when the file is closed.
class FullPhone implements StreamConsumer<List<int>> {
  FullPhone(this.real);
  final File real;
  static const room = 10000;

  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    var written = 0;
    await for (final chunk in stream) {
      if (written + chunk.length > room) {
        real.writeAsBytesSync(chunk.sublist(0, room - written), mode: FileMode.append);
        throw FileSystemException('write failed', real.path, const OSError('No space left on device', 28));
      }
      real.writeAsBytesSync(chunk, mode: FileMode.append);
      written += chunk.length;
    }
  }

  @override
  Future<void> close() async {}
}

class FullPhoneFile implements File {
  FullPhoneFile(this.real);
  final File real;
  @override
  String get path => real.path;
  @override
  IOSink openWrite({FileMode mode = FileMode.write, Encoding encoding = utf8}) => IOSink(FullPhone(real));
  @override
  Future<bool> exists() => real.exists();
  @override
  Future<int> length() => real.length();
  @override
  Future<File> rename(String newPath) => real.rename(newPath);
  @override
  Future<FileSystemEntity> delete({bool recursive = false}) => real.delete(recursive: recursive);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late Directory folder;
  late FakeServer server;
  late String path;
  final noWait = [Duration.zero, Duration.zero];

  setUp(() async {
    folder = await Directory.systemTemp.createTemp('update-download');
    path = '${folder.path}${Platform.pathSeparator}BlackPearl.apk';
    server = await FakeServer.start();
  });
  tearDown(() async {
    await server.close();
    await folder.delete(recursive: true);
  });

  test('a download that breaks off carries on from the bytes it already has', () async {
    server.answer = (request, offset, number) => FakeServer.send(request, offset, cutAfter: number == 1 ? 20000 : null);
    final progress = <int>[];
    await AndroidUpdatePlatform(appVersion: '1', retryDelays: noWait).download(server.url, path, progress.add);
    expect(await File(path).readAsBytes(), file);
    expect(server.ranges, [null, 'bytes=20000-']);
    expect(progress.last, file.length);
    for (var i = 1; i < progress.length; i++) {
      expect(progress[i], greaterThanOrEqualTo(progress[i - 1]), reason: 'progress never goes back');
    }
    expect(File('$path.part').existsSync(), isFalse);
  });

  test('a server that sends the whole file again is written from the start', () async {
    server.answer = (request, offset, number) => FakeServer.send(request, 0, cutAfter: number == 1 ? 20000 : null);
    await AndroidUpdatePlatform(appVersion: '1', retryDelays: noWait).download(server.url, path, (_) {});
    expect(await File(path).readAsBytes(), file);
    expect(server.ranges, [null, 'bytes=20000-']);
  });

  test('a download that keeps breaking off finishes while each try brings more', () async {
    server.answer = (request, offset, number) => FakeServer.send(request, offset, cutAfter: 7000);
    await AndroidUpdatePlatform(appVersion: '1', retryDelays: [Duration.zero]).download(server.url, path, (_) {});
    expect(await File(path).readAsBytes(), file);
    expect(server.ranges.length, 8);
  });

  test('a try that broke off after the last byte counts as done', () async {
    server.answer = (request, offset, number) async {
      if (number == 1) return FakeServer.send(request, 0, cutAfter: file.length, promised: 1);
      request.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      request.response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */${file.length}');
      await request.response.close();
    };
    await AndroidUpdatePlatform(appVersion: '1', retryDelays: noWait).download(server.url, path, (_) {});
    expect(await File(path).readAsBytes(), file);
    expect(server.ranges, [null, 'bytes=${file.length}-']);
  });

  test('a download that gets nowhere fails after its retries, and leaves no part file', () async {
    server.answer = (request, offset, number) => FakeServer.send(request, offset, cutAfter: 0);
    await expectLater(
      AndroidUpdatePlatform(appVersion: '1', retryDelays: noWait).download(server.url, path, (_) {}),
      throwsA(isA<HttpException>()),
    );
    expect(server.ranges.length, 3);
    expect(File(path).existsSync() || File('$path.part').existsSync(), isFalse);
  });

  test("a server error is tried again; a missing file isn't", () async {
    server.answer = (request, offset, number) async {
      if (number == 1) {
        request.response.statusCode = HttpStatus.badGateway;
        return request.response.close();
      }
      return FakeServer.send(request, offset);
    };
    await AndroidUpdatePlatform(appVersion: '1', retryDelays: noWait).download(server.url, path, (_) {});
    expect(await File(path).readAsBytes(), file);

    server.ranges.clear();
    await File(path).delete();
    server.answer = (request, offset, number) async {
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
    };
    await expectLater(
      AndroidUpdatePlatform(appVersion: '1', retryDelays: noWait).download(server.url, path, (_) {}),
      throwsA(isA<HttpException>()),
    );
    expect(server.ranges.length, 1);
  });

  test('nothing listening fails after its retries', () async {
    final url = server.url;
    await server.close();
    await expectLater(
      AndroidUpdatePlatform(appVersion: '1', retryDelays: noWait).download(url, path, (_) {}),
      throwsA(isA<SocketException>()),
    );
    server = await FakeServer.start();
  });

  test('a full phone fails at once with its own error, and leaves no file', () async {
    // Slowly, so the writes fail while the file still arrives, as with a real APK.
    server.answer = (request, offset, number) async {
      final response = request.response..contentLength = file.length;
      for (var at = 0; at < file.length; at += 5000) {
        response.add(file.sublist(at, at + 5000));
        await response.flush();
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await response.close();
    };
    Object? error;
    await IOOverrides.runZoned(
      () async {
        try {
          await AndroidUpdatePlatform(appVersion: '1', retryDelays: noWait).download(server.url, path, (_) {});
        } catch (e) {
          error = e;
        }
      },
      createFile: (name) {
        final real = Zone.root.run(() => File(name));
        return name.endsWith('.part') ? FullPhoneFile(real) : real;
      },
    );
    expect(error, isA<FileSystemException>().having((e) => e.osError?.errorCode, 'errno', 28));
    expect(server.ranges.length, 1);
    expect(File(path).existsSync() || File('$path.part').existsSync(), isFalse);
  });
}
