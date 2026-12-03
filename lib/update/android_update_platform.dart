import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import '../diagnostics/trail.dart';
import 'app_update.dart';

/// Releases come from the public GitHub repository; MainActivity hands the APK to Android's installer. Android installs
/// it only if it is signed with the same key as this app, so a changed file can't replace the app.
class AndroidUpdatePlatform implements UpdatePlatform {
  AndroidUpdatePlatform({required this.appVersion, this.retryDelays = defaultRetryDelays});
  final String appVersion;

  /// The waits before each new try of a download that broke off, as when the phone moves from Wi-Fi to mobile data.
  /// Each try carries on from the bytes already saved. A try that received something starts the count again, so only a
  /// download that gets nowhere this many times in a row fails.
  final List<Duration> retryDelays;
  static const defaultRetryDelays = [
    Duration(seconds: 2),
    Duration(seconds: 4),
    Duration(seconds: 8),
    Duration(seconds: 16),
  ];

  static const _channel = MethodChannel('blackpearl/updates');
  static final _latest = Uri.parse('https://api.github.com/repos/Svovoniks/BlackPearlMobile/releases/latest');

  HttpClient _client() => HttpClient()
    ..connectionTimeout = const Duration(seconds: 15)
    ..userAgent = 'BlackPearlMobile/$appVersion';

  @override
  Future<Object?> latestRelease() async {
    final client = _client();
    try {
      final request = await client.getUrl(_latest).timeout(const Duration(seconds: 20));
      request.headers.set(HttpHeaders.acceptHeader, 'application/vnd.github+json');
      final response = await request.close().timeout(const Duration(seconds: 20));
      final body = await response.transform(utf8.decoder).join().timeout(const Duration(seconds: 20));
      if (response.statusCode != 200) throw HttpException('GitHub answered ${response.statusCode}', uri: _latest);
      return jsonDecode(body);
    } finally {
      client.close(force: true);
    }
  }

  @override
  Future<void> download(Uri url, String path, void Function(int received) progress) async {
    final part = File('$path.part');
    try {
      if (await part.exists()) await part.delete();
      var saved = 0, misses = 0, tries = 1;
      while (true) {
        try {
          await _downloadFrom(url, part, saved, progress);
          break;
        } catch (e) {
          final before = saved;
          saved = await part.exists() ? await part.length() : 0;
          if (saved > before) misses = 0;
          if (!_retryable(e) || misses >= retryDelays.length) rethrow;
          Trail.note('update', 'download broke off, trying again', {'error': e.runtimeType.toString(), 'try': ++tries});
          await Future<void>.delayed(retryDelays[misses++]);
        }
      }
      await part.rename(path);
    } catch (_) {
      try {
        await part.delete();
      } catch (_) {}
      rethrow;
    }
  }

  /// One try: asks for the file from byte [offset] on, which [part] already holds, and adds what arrives to [part]. A
  /// server that sends the whole file instead has it written from the start.
  Future<void> _downloadFrom(Uri url, File part, int offset, void Function(int received) progress) async {
    final client = _client();
    IOSink? sink;
    try {
      // GitHub redirects the download to its file storage; HttpClient follows that, and asks it for the same range.
      final request = await client.getUrl(url).timeout(const Duration(seconds: 30));
      if (offset > 0) request.headers.set(HttpHeaders.rangeHeader, 'bytes=$offset-');
      final response = await request.close().timeout(const Duration(seconds: 30));
      var received = 0;
      if (offset > 0 && response.statusCode == HttpStatus.partialContent && _rangeStart(response) == offset) {
        received = offset;
      } else if (offset > 0 &&
          response.statusCode == HttpStatus.requestedRangeNotSatisfiable &&
          _rangeTotal(response) == offset) {
        // The last try had saved the whole file, and broke off only after that.
        return;
      } else if (response.statusCode != HttpStatus.ok) {
        throw _StatusException(response.statusCode, url);
      }
      sink = part.openWrite(mode: received > 0 ? FileMode.append : FileMode.write);
      // A failed write shows in close() below; unheard, it would also escape as an uncaught error.
      sink.done.ignore();
      // A stalled download fails instead of hanging.
      await for (final chunk in response.timeout(const Duration(seconds: 30))) {
        sink.add(chunk);
        received += chunk.length;
        progress(received);
      }
      // A full phone shows only here, as the file's writes fail.
      final written = sink;
      sink = null;
      await written.close();
    } catch (_) {
      // What arrived stays in the file for the next try. A file that can't be written fails the download instead of the
      // connection's error, as it isn't worth another try.
      final written = sink;
      sink = null;
      if (written != null) {
        try {
          await written.close();
        } on FileSystemException {
          rethrow;
        } catch (_) {}
      }
      rethrow;
    } finally {
      client.close(force: true);
    }
  }

  /// Where the answer's `Content-Range: bytes 100-999/1000` starts, and the whole file's length in it.
  static int? _rangeStart(HttpClientResponse response) => int.tryParse(
    RegExp(r'^bytes (\d+)-').firstMatch(response.headers.value(HttpHeaders.contentRangeHeader) ?? '')?.group(1) ?? '',
  );
  static int? _rangeTotal(HttpClientResponse response) => int.tryParse(
    RegExp(r'/(\d+)$').firstMatch(response.headers.value(HttpHeaders.contentRangeHeader) ?? '')?.group(1) ?? '',
  );

  /// A connection that broke, stalled or never opened, or a server error, may work on the next try. A missing file, a
  /// full phone or a refused certificate won't; a handshake cut off by a network switch may.
  static bool _retryable(Object error) => switch (error) {
    _StatusException(:final status) => status >= 500 || status == HttpStatus.tooManyRequests,
    HandshakeException(:final message, :final osError) when '$message $osError'.toUpperCase().contains('CERTIFICATE') =>
      false,
    SocketException() || HttpException() || TimeoutException() || TlsException() => true,
    _ => false,
  };

  @override
  Future<String> updateFolder() async => (await _channel.invokeMethod<String>('updateFolder'))!;

  @override
  Future<bool> canInstall() async => await _channel.invokeMethod<bool>('canInstall') ?? false;

  @override
  Future<void> allowInstalls() => _channel.invokeMethod<void>('allowInstalls');

  @override
  Future<void> install(String path) => _channel.invokeMethod<void>('install', {'path': path});
}

/// The download answered [status] instead of the file.
class _StatusException extends HttpException {
  _StatusException(this.status, Uri url) : super('The download answered $status', uri: url);
  final int status;
}
