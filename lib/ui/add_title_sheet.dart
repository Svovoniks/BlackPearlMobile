import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../connection/remote_link.dart';
import '../protocol/library.dart';
import '../protocol/titles.dart';
import 'artwork.dart';
import 'pebbles.dart';
import 'sheet_parts.dart';
import 'theme.dart';

/// Add titles' sheet: what the PC's Add title asks once a title is chosen. Its kind, and for a show the seasons whose
/// episodes count as missing, whether new seasons join them, and how much was watched already. Answers the library entry
/// to open, and whether the library had it already; null when closed first.
Future<(LibraryEntry, bool)?> showAddTitleSheet(BuildContext context, {required RemoteLink link, required TitleResult result}) =>
    showModalBottomSheet<(LibraryEntry, bool)>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (context) => AddTitleSheet(link: link, result: result),
    );

/// Whether the PC offers Add titles.
bool canAddTitles(RemoteLink link) => link.features.contains('add-title');

class AddTitleSheet extends StatefulWidget {
  const AddTitleSheet({super.key, required this.link, required this.result});
  final RemoteLink link;
  final TitleResult result;

  @override
  State<AddTitleSheet> createState() => _AddTitleSheetState();
}

class _AddTitleSheetState extends State<AddTitleSheet> {
  TitleDetails? _details;
  String? _loadError;
  late String _kind = widget.result.kind;
  final Set<int> _tracked = {};
  bool _follow = true;
  int _watchedThrough = 0;
  bool _seen = false;
  bool _adding = false;
  String? _error;

  RemoteLink get link => widget.link;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    setState(() => _loadError = null);
    try {
      final details = TitleDetails.fromJson(await link.ask('title-details', {'key': widget.result.key}));
      if (!mounted) return;
      setState(() {
        _details = details;
        _kind = details.kind;
        // Every numbered season counts at first, as on the PC; specials only when chosen.
        _tracked
          ..clear()
          ..addAll(details.seasons.where((s) => s.number > 0).map((s) => s.number));
      });
    } on RemoteRequestException catch (e) {
      if (mounted) setState(() => _loadError = e.message);
    }
  }

  Future<void> _add() async {
    final details = _details;
    if (details == null) return;
    setState(() {
      _adding = true;
      _error = null;
    });
    try {
      final answer = await link.ask('title-add', {
        'key': details.key,
        'kind': _kind,
        if (!details.movie) ...{'seasons': (_tracked.toList()..sort()), 'addNewSeasons': _follow, 'watchedThrough': _watchedThrough},
        if (details.movie) 'seen': _seen,
      }, timeout: const Duration(seconds: 60));
      if (!mounted) return;
      final entry = LibraryEntry.fromJson(answer['entry']);
      if (entry == null) {
        setState(() {
          _adding = false;
          _error = "The PC added it, but couldn't say where. Find it in Library.";
        });
        return;
      }
      Navigator.of(context).pop((entry, answer['already'] == true));
    } on RemoteRequestException catch (e) {
      if (!mounted) return;
      setState(() {
        _adding = false;
        _error = e.message;
      });
    }
  }

  /// What adding it will show, as the PC's Add title says it.
  String _summary(TitleDetails details) {
    if (details.movie) {
      return details.upcoming && details.releaseDate != null
          ? 'Shows as Upcoming until ${airDateLabel(details.releaseDate)}, then as Missing until the PC finds its file.'
          : 'Shows as Missing until the PC finds its file.';
    }
    if (_tracked.isEmpty) return 'Choose at least one season to track.';
    final seasons = details.seasons.where((s) => _tracked.contains(s.number));
    final aired = seasons.fold(0, (sum, s) => sum + s.aired);
    final upcoming = seasons.fold(0, (sum, s) => sum + s.episodes - s.aired);
    return '$aired ${aired == 1 ? 'episode' : 'episodes'} will show as Missing${upcoming > 0 ? ', $upcoming as Upcoming' : ''}.';
  }

  @override
  Widget build(BuildContext context) {
    final details = _details;
    final result = widget.result;
    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.92),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Padding(padding: EdgeInsets.only(top: 10, bottom: 10), child: SheetGrip()),
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _heading(details, result),
                    const SizedBox(height: 18),
                    if (details == null)
                      _loadError == null
                          ? const Padding(
                              padding: EdgeInsets.symmetric(vertical: 30),
                              child: Center(child: CircularProgressIndicator(color: Palette.accent, strokeWidth: 2.5)),
                            )
                          : Column(
                              children: [
                                Text(_loadError!, textAlign: TextAlign.center, style: const TextStyle(color: Palette.danger, fontSize: 13.5)),
                                const SizedBox(height: 12),
                                Pebble(width: 160, onTap: _load, child: const Text('Try again', style: TextStyle(fontWeight: FontWeight.w600))),
                              ],
                            )
                    else if (details.existing != null)
                      const Text('This title is in the library on the PC already.', style: TextStyle(color: Palette.muted, fontSize: 14))
                    else
                      ..._choices(details),
                  ],
                ),
              ),
            ),
            if (details != null) _footer(details),
          ],
        ),
      ),
    );
  }

  Widget _heading(TitleDetails? details, TitleResult result) {
    final seasons = details?.seasons.where((s) => s.number > 0).length ?? 0;
    final facts = [
      ?(details?.year ?? result.year),
      if (details != null && details.movie && (details.runtimeMinutes ?? 0) > 0) '${details.runtimeMinutes} min',
      if (details != null && !details.movie && seasons > 0) '$seasons ${seasons == 1 ? 'season' : 'seasons'}',
      providerName(details?.provider ?? result.provider),
    ].join(' · ');
    final overview = details?.overview ?? result.overview;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 72,
          child: AspectRatio(
            aspectRatio: 2 / 3,
            child: Artwork(link: link, token: details?.poster ?? result.poster, width: 256, icon: result.movie ? Icons.movie_outlined : Icons.tv_rounded, radius: 10),
          ),
        ),
        const SizedBox(width: 14),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(details?.title ?? result.title, style: display(23), maxLines: 3, overflow: TextOverflow.ellipsis),
              const SizedBox(height: 4),
              Text(facts, style: const TextStyle(fontSize: 13, color: Palette.muted)),
              if (overview.isNotEmpty) ...[
                const SizedBox(height: 8),
                Text(overview, maxLines: 4, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13, color: Color(0xFFB8C3BB), height: 1.4)),
              ],
            ],
          ),
        ),
        const SizedBox(width: 6),
        const SheetClose(),
      ],
    );
  }

  List<Widget> _choices(TitleDetails details) {
    final watchable = details.seasons.where((s) => s.number > 0 && s.aired > 0).toList();
    return [
      Row(
        children: [
          const Expanded(child: Text('Kind', style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w500))),
          SheetSegments<String>(
            label: 'Kind',
            choices: details.movie ? const [('Movie', 'Film'), ('Anime', 'Anime')] : const [('Show', 'Show'), ('Anime', 'Anime')],
            selected: _kind,
            onChanged: _adding ? null : (value) => setState(() => _kind = value),
          ),
        ],
      ),
      const SizedBox(height: 18),
      if (details.movie)
        SheetSwitch(title: "I've already seen it", value: _seen, onChanged: _adding ? null : (value) => setState(() => _seen = value))
      else if (details.seasons.isEmpty)
        const Text(
          'This source has no episode list for the show. Search again and choose its TMDB or TVmaze result to track episodes.',
          style: TextStyle(fontSize: 13.5, color: Palette.muted, height: 1.4),
        )
      else ...[
        const SheetLabel('Seasons to track'),
        for (final season in details.seasons)
          Semantics(
            checked: _tracked.contains(season.number),
            child: Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Material(
                color: _tracked.contains(season.number) ? Palette.elevated : Colors.transparent,
                borderRadius: BorderRadius.circular(14),
                child: InkWell(
                  borderRadius: BorderRadius.circular(14),
                  onTap: _adding
                      ? null
                      : () => setState(() {
                          if (!_tracked.remove(season.number)) _tracked.add(season.number);
                        }),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
                    child: Row(
                      children: [
                        TickBox(ticked: _tracked.contains(season.number)),
                        const SizedBox(width: 12),
                        Expanded(child: Text(season.name, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w500))),
                        Text(season.detail, style: const TextStyle(fontSize: 12.5, color: Palette.muted)),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        const SizedBox(height: 8),
        SheetSwitch(
          title: 'Follow new seasons',
          about: 'New episodes appear as Upcoming, then as Missing once they air.',
          value: _follow,
          onChanged: _adding ? null : (value) => setState(() => _follow = value),
        ),
        if (watchable.isNotEmpty) ...[
          const SizedBox(height: 14),
          const SheetLabel('Already watched'),
          SheetSegments<int>(
            label: 'Already watched',
            scrolls: true,
            choices: [(0, 'Nothing yet'), for (final s in watchable) (s.number, 'Through season ${s.number}')],
            selected: _watchedThrough,
            onChanged: _adding ? null : (value) => setState(() => _watchedThrough = value),
          ),
        ],
      ],
    ];
  }

  Widget _footer(TitleDetails details) {
    if (details.existing != null) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(20, 4, 20, 16),
        child: Pebble(
          lit: true,
          height: 54,
          onTap: () => Navigator.of(context).pop((details.existing!, true)),
          child: const Text('Open it', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
        ),
      );
    }
    final ready = details.movie || (details.seasons.isNotEmpty && _tracked.isNotEmpty);
    return Container(
      padding: const EdgeInsets.fromLTRB(20, 10, 20, 16),
      decoration: const BoxDecoration(color: Palette.surface, boxShadow: [BoxShadow(color: Color(0x40000000), blurRadius: 20, offset: Offset(0, -8))]),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(_error ?? _summary(details), style: TextStyle(fontSize: 12.5, color: _error != null ? Palette.danger : Palette.muted, height: 1.35)),
          const SizedBox(height: 10),
          Pebble(
            lit: true,
            height: 54,
            enabled: ready && !_adding,
            onTap: () => unawaited(_add()),
            semanticLabel: 'Add to library',
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                if (_adding)
                  const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2, color: Palette.accentInk))
                else
                  const Icon(Icons.add_rounded, size: 22),
                const SizedBox(width: 10),
                Text(_adding ? 'Adding…' : 'Add to library', style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
