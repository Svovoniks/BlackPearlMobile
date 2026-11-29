import 'package:blackpearl_mobile/playback/phone_audio.dart';

/// Android's side, as the app sees it: what it was asked, and what it answers a request for the phone's sound.
class RecordingAudio extends PhoneAudio {
  RecordingAudio() : super(now: () => clockMs);
  static int clockMs = 0;
  final List<(String, Object?)> calls = [];
  String answer = 'granted';

  Iterable<String> get methods => calls.map((c) => c.$1);
  int get requests => methods.where((m) => m == 'request').length;

  @override
  Future<T?> invoke<T>(String method, [Object? arguments]) async {
    calls.add((method, arguments));
    return (method == 'request' ? answer : null) as T?;
  }
}
