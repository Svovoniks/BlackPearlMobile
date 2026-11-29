import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';

import '../playback/phone_playback.dart';
import '../playback/track_languages.dart';
import '../protocol/library.dart';
import 'library_screen.dart';
import 'queue_widgets.dart';
import 'theme.dart';

/// A page of the player's options.
enum PlayerOptionsTab { upNext, audio, subtitles, quality }

/// Opens the player's options on [tab]: beside the video in landscape, so the picture stays in view, and as a short
/// sheet in portrait.
/// [insets]: where the camera cutout and the system bars are, which Flutter doesn't report while the player hides the bars.
Future<void> showPlayerOptions(BuildContext context, PhonePlayback playback, {PlayerOptionsTab tab = PlayerOptionsTab.audio, EdgeInsets insets = EdgeInsets.zero}) {
  final size = MediaQuery.sizeOf(context);
  if (size.width > size.height) {
    return showGeneralDialog<void>(
      context: context,
      barrierDismissible: true,
      barrierLabel: 'Close',
      barrierColor: const Color(0x55000000),
      transitionDuration: const Duration(milliseconds: 220),
      // Sized from the screen as it is now, so turning the phone with the panel open keeps it in proportion.
      pageBuilder: (context, _, _) => Align(
        alignment: Alignment.centerRight,
        child: SizedBox(
          width: (MediaQuery.sizeOf(context).width * 0.42).clamp(320.0, 420.0).clamp(0.0, MediaQuery.sizeOf(context).width * 0.9),
          height: double.infinity,
          child: Material(
            color: Palette.surface,
            borderRadius: const BorderRadius.horizontal(left: Radius.circular(26)),
            clipBehavior: Clip.antiAlias,
            // Clear of a cutout on the panel's side, which the panel would otherwise cover with its tabs and rows, and of
            // the bars ([insets] holds both, or else the safe area does).
            child: insets == EdgeInsets.zero
                ? SafeArea(left: false, child: PlayerOptionsPanel(playback: playback, initialTab: tab))
                : Padding(
                    padding: EdgeInsets.only(top: insets.top, right: insets.right, bottom: insets.bottom),
                    child: MediaQuery.removePadding(
                      context: context,
                      removeTop: true,
                      removeRight: true,
                      removeBottom: true,
                      child: PlayerOptionsPanel(playback: playback, initialTab: tab),
                    ),
                  ),
          ),
        ),
      ),
      transitionBuilder: (context, animation, _, child) => SlideTransition(
        position: Tween(begin: const Offset(1, 0), end: Offset.zero).animate(CurvedAnimation(parent: animation, curve: Curves.easeOutCubic, reverseCurve: Curves.easeInCubic)),
        child: child,
      ),
    );
  }
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    constraints: BoxConstraints(maxHeight: size.height * 0.62),
    builder: (context) => Padding(
      padding: EdgeInsets.only(bottom: insets.bottom),
      child: PlayerOptionsPanel(playback: playback, initialTab: tab),
    ),
  );
}

/// Audio, subtitles and quality, one page each, with what plays now ticked.
class PlayerOptionsPanel extends StatefulWidget {
  const PlayerOptionsPanel({super.key, required this.playback, this.initialTab = PlayerOptionsTab.audio});
  final PhonePlayback playback;
  final PlayerOptionsTab initialTab;

  @override
  State<PlayerOptionsPanel> createState() => _PlayerOptionsPanelState();
}

class _PlayerOptionsPanelState extends State<PlayerOptionsPanel> {
  late PlayerOptionsTab _tab = widget.initialTab;
  final List<StreamSubscription<Object?>> _subscriptions = [];
  String? _audio, _subtitle;
  Player? _player;

  PhonePlayback get playback => widget.playback;

  @override
  void initState() {
    super.initState();
    playback.addListener(_changed);
    playback.pending.addListener(_changed);
    _changed();
  }

  @override
  void dispose() {
    playback.removeListener(_changed);
    playback.pending.removeListener(_changed);
    for (final subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    super.dispose();
  }

  void _changed() {
    final player = playback.player;
    if (!identical(player, _player)) {
      _player = player;
      for (final subscription in _subscriptions) {
        unawaited(subscription.cancel());
      }
      _subscriptions.clear();
      if (player != null) {
        // Tracks arrive once the video has opened, which can be after the panel.
        void refresh(Object? _) => unawaited(_readSelection());
        _subscriptions
          ..add(player.stream.tracks.listen(refresh))
          ..add(player.stream.track.listen(refresh));
      }
    }
    unawaited(_readSelection());
    if (mounted) setState(() {});
  }

  Future<void> _readSelection() async {
    final selected = await playback.selectedTracks();
    if (!mounted) return;
    setState(() {
      _audio = selected.audio;
      _subtitle = selected.subtitle;
    });
  }

  @override
  Widget build(BuildContext context) {
    final stream = playback.stream;
    final tracks = playback.tracks;
    final tabs = [
      if (playback.link.features.contains('queues')) PlayerOptionsTab.upNext,
      PlayerOptionsTab.audio,
      PlayerOptionsTab.subtitles,
      if (stream != null && stream.qualities.length > 1) PlayerOptionsTab.quality,
    ];
    final tab = tabs.contains(_tab) ? _tab : tabs.first;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 6, 8),
          child: Row(
            children: [
              Expanded(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      for (final each in tabs)
                        Padding(
                          padding: const EdgeInsets.only(right: 4),
                          child: OptionTab(
                            label: switch (each) {
                              PlayerOptionsTab.upNext => 'Up next',
                              PlayerOptionsTab.audio => 'Audio',
                              PlayerOptionsTab.subtitles => 'Subtitles',
                              PlayerOptionsTab.quality => 'Quality',
                            },
                            selected: each == tab,
                            onTap: () => setState(() => _tab = each),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              IconButton(
                tooltip: 'Close',
                onPressed: () => Navigator.of(context).maybePop(),
                icon: const Icon(Icons.close_rounded, color: Palette.muted),
              ),
            ],
          ),
        ),
        Flexible(
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 160),
            child: KeyedSubtree(
              key: ValueKey(tab),
              child: switch (tab) {
                PlayerOptionsTab.upNext => UpNextList(playback: playback),
                PlayerOptionsTab.audio => _audioPage(),
                PlayerOptionsTab.subtitles => _subtitlePage(tracks, stream),
                PlayerOptionsTab.quality => _qualityPage(stream!),
              },
            ),
          ),
        ),
      ],
    );
  }

  Widget _list(List<Widget> children) => ListView(
    shrinkWrap: true,
    padding: const EdgeInsets.fromLTRB(10, 0, 10, 16),
    children: children,
  );

  Widget _audioPage() {
    final audio = playback.audioTracks;
    if (audio.isEmpty) return _list([const OptionNote('The audio tracks show once the video has opened.')]);
    final labels = audioLabels(audio);
    // Another track of a conversion shows as picked while the PC converts with it.
    final ticked = playback.pending.value?.audio ?? _audio;
    return _list([
      for (var i = 0; i < audio.length; i++)
        OptionRow(
          label: labels[i],
          selected: audio[i].id == ticked || audio.length == 1,
          onTap: () => unawaited(playback.chooseAudio(audio[i])),
        ),
    ]);
  }

  Widget _subtitlePage(Tracks tracks, StreamInfo? stream) {
    final subtitles = playback.subtitleTracks;
    final labels = subtitleLabels(subtitles);
    // Subtitles a conversion switches to show as picked while the PC converts for them.
    final ticked = switch (playback.pending.value?.subtitle) {
      null => _subtitle,
      'no' => null,
      final switching => switching,
    };
    return _list([
      OptionRow(
        label: const TrackLabel('Off', null),
        selected: ticked == null,
        onTap: () => unawaited(playback.chooseSubtitle(null)),
      ),
      for (var i = 0; i < subtitles.length; i++)
        OptionRow(
          label: labels[i],
          selected: subtitles[i].id == ticked,
          onTap: () => unawaited(playback.chooseSubtitle(subtitles[i])),
        ),
      // A PC that lists a conversion's subtitles says when the file has none.
      if (subtitles.isEmpty && stream != null)
        stream.hls && stream.sourceSubtitles == null
            ? OptionNote(
                'A converted stream carries no subtitles. The original file has them.',
                action: stream.qualities.contains('original') ? 'Play the original file' : null,
                onAction: () => unawaited(playback.changeQuality('original')),
              )
            : const OptionNote('This video has no subtitles.'),
    ]);
  }

  Widget _qualityPage(StreamInfo stream) {
    final pending = playback.pending.value?.quality;
    return _list([
      for (final quality in stream.qualities)
        OptionRow(
          label: TrackLabel(
            qualityLabel(quality),
            pending == quality
                ? 'Switching…'
                : quality == 'original'
                ? 'The file as it is, the best picture'
                : 'Converted by the PC as you watch',
          ),
          selected: pending == null ? stream.quality == quality : pending == quality,
          busy: pending == quality,
          onTap: () => unawaited(playback.changeQuality(quality)),
        ),
      const OptionNote('A lower quality plays smoother on a slow connection. Away from home the player starts at the quality in Settings.'),
    ]);
  }
}

/// A page's pill at the top of an options panel; the phone player's and the Remote tab's tracks.
class OptionTab extends StatelessWidget {
  const OptionTab({super.key, required this.label, required this.selected, required this.onTap});
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  // The pill is some 37 dp high: the touch takes a fingertip's height around it, the height of the close button
  // beside it.
  Widget build(BuildContext context) => GestureDetector(
    behavior: HitTestBehavior.opaque,
    onTap: onTap,
    child: ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 48),
      child: Center(
        widthFactor: 1,
        child: Semantics(
          button: true,
          selected: selected,
          child: Material(
            color: selected ? Palette.accent : Palette.elevated,
            shape: const StadiumBorder(),
            child: InkWell(
              customBorder: const StadiumBorder(),
              onTap: onTap,
              child: Padding(
                // Four pages fit beside the close button in the landscape panel.
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                child: Text(
                  label,
                  style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: selected ? Palette.accentInk : Palette.ink),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

/// One choice with a tick: a track or a quality.
class OptionRow extends StatelessWidget {
  const OptionRow({super.key, required this.label, required this.selected, required this.onTap, this.busy = false, this.enabled = true});
  final TrackLabel label;
  final bool selected;
  final bool busy;

  /// False shows the row dimmed, and taps do nothing.
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 2),
    child: Semantics(
      selected: selected,
      button: true,
      enabled: enabled,
      child: Opacity(
        opacity: enabled ? 1 : 0.5,
        child: Material(
          color: selected ? Palette.accentSoft : Colors.transparent,
          borderRadius: BorderRadius.circular(14),
          child: InkWell(
            borderRadius: BorderRadius.circular(14),
            onTap: enabled ? onTap : null,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 52),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                child: Row(
                  children: [
                    SizedBox(
                      width: 22,
                      height: 22,
                      child: busy
                          ? const Padding(
                              padding: EdgeInsets.all(2),
                              child: CircularProgressIndicator(strokeWidth: 2.2, color: Palette.accent),
                            )
                          : selected
                          ? const Icon(Icons.check_circle_rounded, color: Palette.accent, size: 22)
                          : const Icon(Icons.circle_outlined, color: Color(0x669BA89F), size: 22),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            label.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 15, fontWeight: selected ? FontWeight.w600 : FontWeight.w500, color: Palette.ink),
                          ),
                          if (label.detail != null)
                            Text(
                              label.detail!,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: 12.5, color: Palette.muted),
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

/// A muted line under an options page's choices, with an optional action.
class OptionNote extends StatelessWidget {
  const OptionNote(this.text, {super.key, this.action, this.onAction});
  final String text;
  final String? action;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(text, style: const TextStyle(color: Palette.muted, fontSize: 13, height: 1.35)),
        if (action != null)
          TextButton(
            style: TextButton.styleFrom(foregroundColor: Palette.accent, padding: EdgeInsets.zero),
            onPressed: onAction,
            child: Text(action!),
          ),
      ],
    ),
  );
}

/// What plays after this video: the show's episodes, or one of the PC's queues. Choosing a list makes Previous, Next and
/// up next follow it, as the PC's queue menu does; choosing a video plays it. In the options sheet, or under the video
/// in the player's upright layout ([inSheet] false), where choosing a video leaves the list in place.
class UpNextList extends StatefulWidget {
  const UpNextList({super.key, required this.playback, this.inSheet = true});
  final PhonePlayback playback;
  final bool inSheet;

  @override
  State<UpNextList> createState() => _UpNextListState();
}

class _UpNextListState extends State<UpNextList> {
  List<QueueSummary>? _queues;
  late String? _selected = widget.playback.followed?.id;
  LibraryListing? _listing;
  bool _following = false;
  // Scrolled to the playing video's row once the list is there.
  final ScrollController _scroll = ScrollController();

  PhonePlayback get playback => widget.playback;

  @override
  void initState() {
    super.initState();
    unawaited(loadQueues(playback.link).then((queues) {
      if (mounted) setState(() => _queues = queues);
    }, onError: (Object _) {
      if (mounted) setState(() => _queues = const []);
    }));
    unawaited(_open(follow: false));
  }

  @override
  void dispose() {
    _listing?.dispose();
    _scroll.dispose();
    super.dispose();
  }

  QueueRef? get _queue {
    final selected = _selected;
    if (selected == null) return null;
    final known = _queues?.where((q) => q.id == selected).firstOrNull;
    if (known != null) return known.ref;
    final followed = playback.followed;
    return followed != null && followed.id == selected ? QueueRef(id: followed.id, name: followed.name) : QueueRef(id: selected, name: 'Queue');
  }

  // Loads the chosen list; once it is whole, the player follows it when [follow].
  Future<void> _open({required bool follow}) async {
    final stream = playback.stream;
    if (stream == null) return;
    _listing?.dispose();
    final selected = _selected;
    final listing = _listing = LibraryListing(playback.link, selected != null ? BrowseRequest(queue: selected) : BrowseRequest(episodesOf: stream.id))
      ..addListener(() {
        if (mounted) setState(() {});
      });
    setState(() => _following = follow);
    await loadWholeList(listing, mustHave: stream.id);
    if (!mounted || !identical(listing, _listing)) return;
    if (follow && listing.error == null) playback.followList(_queue, listing.entries);
    setState(() => _following = false);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) showQueueRow(_scroll, listing.entries.indexWhere(_current), queueRowExtentOf(context));
    });
  }

  bool _current(LibraryEntry entry) {
    final stream = playback.stream;
    if (stream == null || entry.id != stream.id) return false;
    final place = stream.queue?.id == _selected ? stream.queue?.index : null;
    return place == null || entry.index == place;
  }

  @override
  Widget build(BuildContext context) {
    final listing = _listing;
    final entries = listing?.entries ?? const <LibraryEntry>[];
    final next = playback.nextEpisode;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: ListChooser(
            queues: _queues,
            selected: _selected,
            loading: _following,
            onSelect: (queue) {
              if (queue?.id == _selected) return;
              setState(() => _selected = queue?.id);
              unawaited(_open(follow: true));
            },
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 2, 20, 8),
          child: Text(
            next != null ? 'Next: ${next.title}' : (_selected == null ? 'Nothing comes after this video.' : 'This is the last video of the queue.'),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 12.5, color: Palette.muted),
          ),
        ),
        Flexible(
          child: listing == null || (entries.isEmpty && listing.loading)
              ? const Padding(padding: EdgeInsets.all(28), child: Center(child: CircularProgressIndicator(color: Palette.accent, strokeWidth: 2.5)))
              : entries.isEmpty
              ? Padding(
                  padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
                  child: Text(
                    listing.error ?? (_selected == null ? 'This video has no episodes around it.' : 'This queue is empty. Add videos to it on the PC.'),
                    style: const TextStyle(color: Palette.muted, fontSize: 13.5, height: 1.35),
                  ),
                )
              : Builder(
                  builder: (context) {
                    // One row is the playing one, also when the video is in the list twice. Rows are built as they
                    // scroll into view, so pictures load a screen at a time.
                    final at = entries.indexWhere(_current);
                    return ListView.builder(
                      controller: _scroll,
                      shrinkWrap: true,
                      padding: const EdgeInsets.fromLTRB(10, 0, 10, 16),
                      itemExtent: queueRowExtentOf(context),
                      itemCount: entries.length,
                      itemBuilder: (context, i) => _row(entries[i], current: i == at),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _row(LibraryEntry entry, {required bool current}) {
                    return QueueEntryRow(
                      link: playback.link,
                      entry: entry,
                      current: current,
                      onTap: current
                          ? null
                          : () {
                              if (widget.inSheet) Navigator.of(context).maybePop();
                              unawaited(playback.playListed(entry, _queue?.at(entry.index)));
                            },
                    );
  }
}
