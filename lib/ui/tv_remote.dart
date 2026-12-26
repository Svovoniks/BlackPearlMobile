import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../connection/tv_controller.dart';
import '../protocol/remote_state.dart' show formatClock;
import 'pairing_screen.dart' show cameraScanningAvailable;
import 'theme.dart';

Future<void> tvAction(BuildContext context, TvController tv, String action, [Object? value]) async {
  try {
    await tv.command(action, value);
  } catch (e) {
    if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.toString())));
  }
}

Future<void> chooseDisplay(BuildContext context, TvController tv, Future<void> Function(String) choose) async {
  unawaited(tv.refresh());
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (sheet) {
      Future<void> pick(String id) async {
        Navigator.pop(sheet);
        await choose(id);
      }

      return SafeArea(
        child: SingleChildScrollView(
          child: ListenableBuilder(
            listenable: tv,
            builder: (context, _) => Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.all(20),
                  child: Text('Play on', style: display(24)),
                ),
                ListTile(leading: const Icon(Icons.phone_android), title: const Text('This phone'), onTap: () => pick('phone')),
                ListTile(leading: const Icon(Icons.desktop_windows), title: Text(tv.link.pcName), onTap: () => pick('pc')),
                for (final item in tv.targets)
                  ListTile(
                    leading: const Icon(Icons.tv),
                    title: Text(item['name'] as String),
                    subtitle: Text(item['session'] == null ? 'Open BlackPearl on the TV' : 'Connected'),
                    trailing: tv.selected == item['id'] ? const Icon(Icons.check) : null,
                    onTap: () => pick(item['id'] as String),
                  ),
                if (tv.error != null)
                  Padding(
                    padding: const EdgeInsets.all(16),
                    child: Text(tv.error!, style: const TextStyle(color: Palette.muted)),
                  ),
                ListTile(
                  leading: const Icon(Icons.qr_code_scanner),
                  title: const Text('Pair a TV'),
                  onTap: () async {
                    final value = await Navigator.of(context).push<String>(MaterialPageRoute(builder: (_) => const _TvCode()));
                    if (value == null || !context.mounted) return;
                    try {
                      await tv.link.ask('tv-enroll', {'code': value});
                      if (!context.mounted) return;
                      Navigator.pop(context);
                      if (sheet.mounted) {
                        ScaffoldMessenger.of(sheet)
                            .showSnackBar(const SnackBar(content: Text('Approved. Choose the TV under Play on once it connects.')));
                      }
                    } catch (e) {
                      if (context.mounted) {
                        await showDialog<void>(
                          context: context,
                          builder: (d) => AlertDialog(
                            content: Text(e.toString()),
                            actions: [TextButton(onPressed: () => Navigator.pop(d), child: const Text('OK'))],
                          ),
                        );
                      }
                    }
                  },
                ),
                ListTile(leading: const Icon(Icons.refresh), title: const Text('Refresh TVs'), onTap: tv.refresh),
              ],
            ),
          ),
        ),
      );
    },
  );
}

class _TvCode extends StatefulWidget {
  const _TvCode();
  @override
  State<_TvCode> createState() => _TvCodeState();
}

class _TvCodeState extends State<_TvCode> {
  bool used = false;
  String? error;
  void submit(String? input) {
    if (used || !mounted || input == null) return;
    final code = TvController.codeFrom(input);
    if (code == null) {
      setState(() => error = 'Use the code shown by BlackPearl on your TV.');
      return;
    }
    used = true;
    Navigator.pop(context, code);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Pair a TV')),
    body: ListView(
      padding: const EdgeInsets.all(20),
      children: [
        const Text('Open BlackPearl on the TV. Enter your PC address there, then scan the QR code to give the TV access to this library.'),
        const SizedBox(height: 20),
        if (cameraScanningAvailable)
          AspectRatio(aspectRatio: 1, child: MobileScanner(onDetect: (capture) => submit(capture.barcodes.firstOrNull?.rawValue))),
        TextField(
          decoration: InputDecoration(labelText: 'Or type the pairing code and press Done', errorText: error),
          onSubmitted: submit,
          textInputAction: TextInputAction.done,
          autocorrect: false,
        ),
      ],
    ),
  );
}

class TvRemote extends StatefulWidget {
  const TvRemote({super.key, required this.tv, required this.openLibrary, this.handoff});
  final TvController tv;
  final VoidCallback openLibrary;
  final Future<void> Function()? handoff;
  @override
  State<TvRemote> createState() => _TvRemoteState();
}

class _TvRemoteState extends State<TvRemote> {
  double? drag;
  bool transferring = false;

  Future<void> _handoff() async {
    if (transferring) return;
    setState(() => transferring = true);
    try {
      await widget.handoff?.call();
    } finally {
      if (mounted) setState(() => transferring = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final tv = widget.tv;
    return SafeArea(
      child: ListenableBuilder(
        listenable: tv,
        builder: (context, _) {
          final s = tv.state;
          final duration = (s['duration'] as num? ?? 0).toDouble();
          final position = (s['position'] as num? ?? 0).toDouble();
          final playing = s['playing'] == true;
          final video = s['id'] != null;
          Widget button(String label, IconData icon, String action, [Object? value]) => IconButton(
            icon: Icon(icon),
            tooltip: label,
            iconSize: 28,
            onPressed: tv.online ? () => tvAction(context, tv, action, value) : null,
          );
          Widget pad(String key, IconData icon) => button(key, icon, 'key', key);
          Widget row(List<Widget> children) => Row(mainAxisAlignment: MainAxisAlignment.center, children: children);
          return ListView(
            padding: const EdgeInsets.fromLTRB(18, 24, 18, 24),
            children: [
              Text(tv.name, style: display(27), textAlign: TextAlign.center),
              const SizedBox(height: 12),
              if (!tv.online) ...[
                Text(tv.error ?? 'Open BlackPearl on the TV to reconnect.', textAlign: TextAlign.center),
                TextButton(onPressed: tv.refresh, child: const Text('Try again')),
              ] else ...[
                if (widget.handoff != null)
                  FilledButton(onPressed: transferring ? null : _handoff, child: Text(transferring ? 'Starting on TV…' : 'Continue on TV')),
                if (s['loading'] == true)
                  const LinearProgressIndicator()
                else if (video) ...[
                  Text(s['title'] as String? ?? '', style: display(20), textAlign: TextAlign.center),
                  if (duration > 0)
                    Slider(
                      max: duration,
                      value: (drag ?? position).clamp(0.0, duration),
                      onChanged: (v) => setState(() => drag = v),
                      onChangeEnd: (v) {
                        setState(() => drag = null);
                        tvAction(context, tv, 'seek', v.round());
                      },
                    ),
                  if (duration > 0)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 15),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text(formatClock((drag ?? position).round()), style: const TextStyle(color: Palette.muted)),
                          Text(formatClock(duration.round()), style: const TextStyle(color: Palette.muted)),
                        ],
                      ),
                    ),
                  const SizedBox(height: 8),
                  row([
                    button('Previous', Icons.skip_previous, 'previous'),
                    button('Back 10 seconds', Icons.replay_10, 'skip', -10000),
                    button(playing ? 'Pause' : 'Play', playing ? Icons.pause : Icons.play_arrow, 'toggle'),
                    button('Forward 10 seconds', Icons.forward_10, 'skip', 10000),
                    button('Next', Icons.skip_next, 'next'),
                  ]),
                  row([
                    button('Stop', Icons.stop, 'stop'),
                    button(
                      'Loop ${['off', 'all', 'one'][(s['loop'] as int?) ?? 0]}',
                      s['loop'] == 2 ? Icons.repeat_one : Icons.repeat,
                      'loop',
                    ),
                    for (final kind in ['audio', 'subtitle'])
                      PopupMenuButton<int>(
                        enabled: (s[kind] as List? ?? const []).isNotEmpty,
                        tooltip: kind == 'audio' ? 'Audio' : 'Subtitles',
                        icon: Icon(kind == 'audio' ? Icons.audiotrack : Icons.subtitles),
                        initialValue: s['${kind}Id'] as int?,
                        onSelected: (id) => tvAction(context, tv, kind, id),
                        itemBuilder: (_) => [
                          if (kind == 'subtitle') const PopupMenuItem(value: -1, child: Text('Off')),
                          for (final track in (s[kind] as List? ?? const []).whereType<TvData>())
                            PopupMenuItem(value: track['id'] as int, child: Text(track['name'] as String)),
                        ],
                      ),
                  ]),
                ] else
                  TextField(
                    maxLength: 100,
                    textInputAction: TextInputAction.search,
                    decoration: const InputDecoration(prefixIcon: Icon(Icons.search), hintText: 'Search on TV'),
                    onSubmitted: (v) => tvAction(context, tv, 'search', v),
                  ),
                const SizedBox(height: 18),
                row([pad('Up', Icons.keyboard_arrow_up)]),
                row([
                  pad('Left', Icons.keyboard_arrow_left),
                  FilledButton(onPressed: () => tvAction(context, tv, 'key', 'OK'), child: const Text('OK')),
                  pad('Right', Icons.keyboard_arrow_right),
                ]),
                row([pad('Down', Icons.keyboard_arrow_down)]),
                row([pad('Back', Icons.arrow_back), TextButton(onPressed: widget.openLibrary, child: const Text('Browse library'))]),
              ],
            ],
          );
        },
      ),
    );
  }
}
