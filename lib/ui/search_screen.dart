import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../connection/remote_link.dart';
import '../protocol/library.dart';
import '../protocol/titles.dart';
import 'add_title_sheet.dart';
import 'artwork.dart';
import 'library_screen.dart';
import 'pebbles.dart';
import 'theme.dart';

/// The Search tab: the PC's library searched by title, as posters; or, on PCs that offer Add titles, the PC's metadata
/// providers searched for a show or film to add. It opens on the library each time.
class SearchScreen extends StatefulWidget {
  const SearchScreen({super.key, required this.link, required this.actions, this.changed, this.chosen, this.active = true});
  final RemoteLink link;
  final LibraryActions actions;

  /// Fires when playback elsewhere changed resume points or watched marks: the results load again.
  final Listenable? changed;

  /// Fires when the Search tab is tapped, before the tab shows. With nothing searched yet, or tapped while it already
  /// shows, the field takes the keyboard; coming back to earlier results leaves them in view.
  final Listenable? chosen;

  /// Whether this tab is the one showing. Leaving it puts the keyboard away.
  final bool active;

  @override
  State<SearchScreen> createState() => _SearchScreenState();
}

class _SearchScreenState extends State<SearchScreen> {
  final TextEditingController _query = TextEditingController();
  final FocusNode _focus = FocusNode();
  Timer? _debounce;
  LibraryListing? _listing;
  bool _wasConnected = false;
  LinkPhase? _phase;

  /// Searching for titles to add rather than the library.
  bool _adding = false;
  List<TitleResult>? _titles;
  List<String> _warnings = const [];
  bool _titlesLoading = false;
  String? _titlesError;
  int _titlesAsked = 0;

  /// The words [_titles] were found for.
  String _titlesFor = '';

  RemoteLink get link => widget.link;
  String get _text => _query.text.trim();
  bool get _addOffered => canAddTitles(link);

  @override
  void initState() {
    super.initState();
    link.addListener(_linkChanged);
    widget.changed?.addListener(_playbackChanged);
    widget.chosen?.addListener(_tabChosen);
    _wasConnected = link.status.isConnected;
    _phase = link.status.phase;
  }

  @override
  void didUpdateWidget(SearchScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.link != link) {
      oldWidget.link.removeListener(_linkChanged);
      link.addListener(_linkChanged);
      _wasConnected = link.status.isConnected;
      _phase = link.status.phase;
      _search();
    }
    if (oldWidget.changed != widget.changed) {
      oldWidget.changed?.removeListener(_playbackChanged);
      widget.changed?.addListener(_playbackChanged);
    }
    if (oldWidget.chosen != widget.chosen) {
      oldWidget.chosen?.removeListener(_tabChosen);
      widget.chosen?.addListener(_tabChosen);
    }
    if (oldWidget.active && !widget.active) _focus.unfocus();
  }

  @override
  void dispose() {
    link.removeListener(_linkChanged);
    widget.changed?.removeListener(_playbackChanged);
    widget.chosen?.removeListener(_tabChosen);
    _debounce?.cancel();
    _query.dispose();
    _focus.dispose();
    _listing?.dispose();
    super.dispose();
  }

  void _tabChosen() {
    // Search opens on the library: coming back to the tab after Add titles shows the library's results for the words.
    if (!widget.active && _adding) {
      _adding = false;
      _search();
    }
    // Heard before the tab shows: [widget.active] still says whether it was showing already.
    if (_text.isNotEmpty && !widget.active) return;
    // A tab out of sight takes no focus, so the field asks once it shows.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _focus.requestFocus();
      _query.selection = TextSelection(baseOffset: 0, extentOffset: _query.text.length);
    });
  }

  void _linkChanged() {
    final connected = link.status.isConnected;
    if (connected == _wasConnected) {
      if (link.status.phase != _phase && mounted) setState(() => _phase = link.status.phase);
      return;
    }
    _phase = link.status.phase;
    _wasConnected = connected;
    // Back after a drop: a search that failed or never ran asks again.
    final listing = _listing;
    if (connected && (_adding ? _titles == null || _titlesError != null : listing == null || listing.error != null || !listing.started)) _search();
    // A PC that no longer offers Add titles shows the library again.
    if (_adding && connected && !_addOffered) {
      _adding = false;
      _search();
    }
    if (mounted) setState(() {});
  }

  void _playbackChanged() {
    final listing = _listing;
    if (listing != null && listing.started) unawaited(listing.reload());
  }

  void _changed(String _) {
    _debounce?.cancel();
    // A lookup on the providers costs more than one in the library: it waits for a longer pause in typing.
    _debounce = Timer(Duration(milliseconds: _adding ? 500 : 300), _search);
    setState(() {});
  }

  void _setMode(bool adding) {
    if (adding == _adding) return;
    setState(() => _adding = adding);
    _search();
  }

  void _search() {
    _debounce?.cancel();
    if (_adding) {
      unawaited(_searchTitles());
      return;
    }
    _listing?.dispose();
    _listing = null;
    if (_text.isNotEmpty && link.status.isConnected && link.features.contains('library')) {
      final listing = _listing = LibraryListing(link, BrowseRequest(query: _text));
      unawaited(listing.load());
    }
    if (mounted) setState(() {});
  }

  Future<void> _searchTitles() async {
    final asked = ++_titlesAsked;
    final text = _text;
    if (text.length < 2 || !link.status.isConnected || !_addOffered) {
      setState(() {
        _titles = null;
        _titlesLoading = false;
        _titlesError = null;
      });
      return;
    }
    setState(() {
      _titlesLoading = true;
      _titlesError = null;
    });
    try {
      final answer = await link.ask('title-search', {'query': text}, timeout: const Duration(seconds: 40));
      if (!mounted || asked != _titlesAsked) return;
      final results = answer['results'];
      final warnings = answer['warnings'];
      setState(() {
        _titlesLoading = false;
        _titlesFor = text;
        _titles = results is List ? results.map(TitleResult.fromJson).whereType<TitleResult>().toList() : const [];
        _warnings = warnings is List ? warnings.whereType<String>().toList() : const [];
      });
    } on RemoteRequestException catch (e) {
      // Replaced by the search for what was typed since, which answers instead.
      if (!mounted || asked != _titlesAsked || e.code == 'replaced') return;
      setState(() {
        _titlesLoading = false;
        _titlesError = e.message;
      });
    }
  }

  // A title the library has already opens; another opens the Add sheet, and once added, its page.
  Future<void> _openTitle(TitleResult result) async {
    final existing = result.existing;
    if (existing != null) {
      await _openEntry(existing);
      return;
    }
    _focus.unfocus();
    // The PC looks titles up one at a time for a phone: a search typed just before would stop the sheet's, and the sheet's
    // would stop one still running, so the list waits for the sheet and searches again after it if it must.
    _debounce?.cancel();
    _titlesAsked++;
    if (_titlesLoading) setState(() => _titlesLoading = false);
    final messenger = ScaffoldMessenger.maybeOf(context);
    final added = await showAddTitleSheet(context, link: link, result: result);
    if (!mounted) return;
    if (added == null) {
      if (_titlesFor != _text) unawaited(_searchTitles());
      return;
    }
    final (entry, already) = added;
    messenger
      ?..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(already ? '${entry.title} is in the library on ${link.pcName} already.' : 'Added ${entry.title} to the library on ${link.pcName}.'),
          duration: const Duration(seconds: 4),
        ),
      );
    // The results learn it is in the library now.
    unawaited(_searchTitles());
    await _openEntry(entry);
  }

  void _clear() {
    _query.clear();
    _search();
    _focus.requestFocus();
  }

  Future<void> _openEntry(LibraryEntry entry) => openLibraryEntry(context, link: link, entry: entry, actions: widget.actions, changed: widget.changed);

  void _holdEntry(LibraryEntry entry) => unawaited(showQuickActions(context, link: link, entry: entry, actions: widget.actions));

  @override
  Widget build(BuildContext context) => Scaffold(
    body: SafeArea(
      bottom: false,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: SizedBox(
              height: 48,
              child: Align(alignment: Alignment.centerLeft, child: Text('Search', style: display(28), maxLines: 1, overflow: TextOverflow.ellipsis)),
            ),
          ),
          const SizedBox(height: 6),
          if (_addOffered) ...[
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: _SearchToggle(adding: _adding, onChanged: _setMode),
            ),
            const SizedBox(height: 10),
          ],
          Padding(padding: const EdgeInsets.symmetric(horizontal: 16), child: _field()),
          const SizedBox(height: 8),
          Expanded(
            // Scrolling the results puts the keyboard away, so they show whole.
            child: NotificationListener<ScrollStartNotification>(
              onNotification: (notification) {
                if (notification.dragDetails != null && notification.metrics.axis == Axis.vertical) _focus.unfocus();
                return false;
              },
              child: _body(),
            ),
          ),
        ],
      ),
    ),
  );

  Widget _field() => SizedBox(
    height: 48,
    child: TextField(
      controller: _query,
      focusNode: _focus,
      onChanged: _changed,
      onSubmitted: (_) => _search(),
      textInputAction: TextInputAction.search,
      style: const TextStyle(color: Palette.ink, fontSize: 16),
      decoration: InputDecoration(
        hintText: _adding ? 'Search for a show or film to add' : 'Search ${link.pcName}',
        hintStyle: const TextStyle(color: Palette.muted),
        prefixIcon: const Icon(Icons.search_rounded, color: Palette.muted),
        suffixIcon: _query.text.isEmpty
            ? null
            : IconButton(tooltip: 'Clear', icon: const Icon(Icons.close_rounded, color: Palette.muted), onPressed: _clear),
        filled: true,
        fillColor: Palette.well,
        contentPadding: EdgeInsets.zero,
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(24), borderSide: BorderSide.none),
      ),
    ),
  );

  Widget _body() => _adding ? _titlesBody() : _libraryBody();

  Widget _titlesBody() {
    if (!link.status.isConnected) return libraryUnavailable(link, hasEntries: false) ?? const SizedBox();
    final titles = _titles;
    if (_text.length < 2) {
      return const LibraryMessage(
        icon: Icons.add_circle_outline_rounded,
        title: 'Add a title',
        text: 'Find a show or film the PC has no files of yet. It shows as Missing until the PC finds them, and Acquire can get them.',
      );
    }
    if (_titlesLoading && titles == null || titles == null && _titlesError == null) {
      return const Center(child: CircularProgressIndicator(color: Palette.accent, strokeWidth: 2.5));
    }
    if (_titlesError != null) {
      return LibraryMessage(icon: Icons.error_outline_rounded, title: "Couldn't search for titles", text: _titlesError!, action: ('Try again', _search));
    }
    if (titles!.isEmpty) {
      return LibraryMessage(
        icon: Icons.search_off_rounded,
        title: 'Nothing found',
        text: ["Can't find it? Try its original title or the year.", ..._warnings].join(' '),
      );
    }
    return ListView(
      padding: EdgeInsets.fromLTRB(16, 4, 16, 24 + MediaQuery.paddingOf(context).bottom),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(2, 0, 2, 6),
          child: Text(
            ['Found through ${link.pcName}', ..._warnings].join(' · '),
            style: const TextStyle(fontSize: 12.5, color: Palette.muted),
          ),
        ),
        for (final result in titles) _TitleResultRow(link: link, result: result, onTap: () => unawaited(_openTitle(result))),
        const Padding(
          padding: EdgeInsets.fromLTRB(2, 10, 2, 0),
          child: Text("Can't find it? Try its original title or the year.", style: TextStyle(fontSize: 12.5, color: Palette.muted)),
        ),
      ],
    );
  }

  Widget _libraryBody() {
    final listing = _listing;
    final unavailable = libraryUnavailable(link, hasEntries: listing?.entries.isNotEmpty ?? false);
    if (unavailable != null) return unavailable;
    if (_text.isEmpty) {
      return const LibraryMessage(icon: Icons.search_rounded, title: 'Search the library', text: 'Titles, shows and episodes on the PC.');
    }
    // Typed, and the search is about to start.
    if (listing == null) return const Center(child: CircularProgressIndicator(color: Palette.accent, strokeWidth: 2.5));
    return ListenableBuilder(
      listenable: listing,
      builder: (context, _) {
        if (listing.entries.isEmpty) {
          if (listing.loading || !listing.started) return const Center(child: CircularProgressIndicator(color: Palette.accent, strokeWidth: 2.5));
          if (listing.error != null) {
            return LibraryMessage(icon: Icons.error_outline_rounded, title: "Couldn't search the library", text: listing.error!, action: ('Try again', _search));
          }
          if (_addOffered) {
            return LibraryMessage(
              icon: Icons.search_off_rounded,
              title: 'Nothing found',
              text: "Not in the library? Look it up to add it, and Acquire can get it.",
              action: ('Search in Add titles', () => _setMode(true)),
            );
          }
          return const LibraryMessage(icon: Icons.search_off_rounded, title: 'Nothing found', text: 'Try another word.');
        }
        return RefreshIndicator(
          color: Palette.accent,
          backgroundColor: Palette.elevated,
          onRefresh: listing.reload,
          child: PosterGrid(link: link, listing: listing, onOpen: _openEntry, onHold: _holdEntry),
        );
      },
    );
  }
}

/// Library or Add titles, under the tab's heading.
class _SearchToggle extends StatelessWidget {
  const _SearchToggle({required this.adding, required this.onChanged});
  final bool adding;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.all(4),
    decoration: BoxDecoration(color: Palette.well, borderRadius: BorderRadius.circular(16)),
    child: Row(
      children: [
        for (final (value, label, icon) in const [(false, 'Library', Icons.video_library_outlined), (true, 'Add titles', Icons.add_rounded)])
          Expanded(
            child: Semantics(
              button: true,
              selected: value == adding,
              excludeSemantics: true,
              label: label,
              child: InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: () => onChanged(value),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 150),
                  height: 40,
                  decoration: BoxDecoration(
                    color: value == adding ? Palette.accentSoft : Colors.transparent,
                    borderRadius: BorderRadius.circular(12),
                    border: value == adding ? Border.all(color: const Color(0xFF3E5A45), width: 1.5) : null,
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(icon, size: 18, color: value == adding ? Palette.accent : const Color(0xFFB8C3BB)),
                      const SizedBox(width: 8),
                      Flexible(
                        child: Text(
                          label,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: value == adding ? Palette.accent : const Color(0xFFB8C3BB)),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
      ],
    ),
  );
}

/// A show or film the providers found: In library opens the library's, Add opens the Add sheet.
class _TitleResultRow extends StatelessWidget {
  const _TitleResultRow({required this.link, required this.result, required this.onTap});
  final RemoteLink link;
  final TitleResult result;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final inLibrary = result.existing != null;
    return InkWell(
      borderRadius: BorderRadius.circular(14),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(
          children: [
            SizedBox(
              width: 56,
              height: 84,
              child: Artwork(link: link, token: result.poster, width: 168, icon: result.movie ? Icons.movie_outlined : Icons.tv_rounded, radius: 9),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(result.title, maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
                  const SizedBox(height: 3),
                  Text(result.caption, style: const TextStyle(fontSize: 12.5, color: Palette.muted)),
                  const SizedBox(height: 2),
                  Text(result.source, style: const TextStyle(fontSize: 12, color: Color(0xFF7D8A81))),
                ],
              ),
            ),
            const SizedBox(width: 8),
            Pebble(
              height: 40,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              color: inLibrary ? null : Palette.accentSoft,
              onTap: onTap,
              semanticLabel: inLibrary ? 'Open ${result.title}, in the library already' : 'Add ${result.title} to the library',
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(inLibrary ? Icons.check_rounded : Icons.add_rounded, size: 18, color: inLibrary ? const Color(0xFFB8C3BB) : Palette.accent),
                  const SizedBox(width: 6),
                  Text(
                    inLibrary ? 'In library' : 'Add',
                    style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: inLibrary ? const Color(0xFFB8C3BB) : Palette.accent),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
