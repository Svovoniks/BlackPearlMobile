import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../connection/remote_link.dart';
import '../protocol/titles.dart';
import 'pebbles.dart';
import 'sheet_parts.dart';
import 'theme.dart';

/// Acquire: asks the PC's acquisition plugins for a missing episode, season or film, step by step as the PC's own
/// Acquire picker. It searches straight away (or opens the provider page saved for the title), opens the provider title
/// that is clearly this one, and ticks the best release of each episode; nothing downloads before Download. Answers
/// the plugin's message once the PC has handed the releases over, or null when closed first.
Future<String?> showAcquireSheet(BuildContext context, {required RemoteLink link, required AcquireTarget target}) => showModalBottomSheet<String>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  builder: (context) => AcquireSheet(link: link, target: target),
);

/// Whether the PC offers Acquire.
bool canAcquire(RemoteLink link) => link.features.contains('acquire');

class AcquireSheet extends StatefulWidget {
  const AcquireSheet({super.key, required this.link, required this.target});
  final RemoteLink link;
  final AcquireTarget target;

  @override
  State<AcquireSheet> createState() => _AcquireSheetState();
}

class _AcquireSheetState extends State<AcquireSheet> {
  AcquireSetup? _setup;
  String? _loadError;
  AcquirePlugin? _plugin;

  final _query = TextEditingController();
  final _filter = TextEditingController();
  final _source = TextEditingController();
  final _offset = TextEditingController(text: '0');
  int _quality = 1080;

  /// 0: automatic; 1: the season starts at episode 1 on the provider; 2: an absolute episode offset.
  int _numbering = 0;
  bool _showOptions = false;
  bool _remember = true;

  AcquireResults? _results;

  /// The provider titles last listed, to go back to from one title's releases.
  AcquireResults? _titles;
  String? _pickedTitle;
  final Set<String> _ticked = {};
  bool _busy = false;
  bool _failed = false;
  bool _downloading = false;
  String _status = '';
  int _generation = 0;
  Timer? _reload;

  RemoteLink get link => widget.link;
  bool get _movie => _setup?.movie ?? widget.target.level == 'movie';

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _generation++;
    _reload?.cancel();
    _query.dispose();
    _filter.dispose();
    _source.dispose();
    _offset.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() => _loadError = null);
    try {
      final setup = AcquireSetup.fromJson(await link.ask('acquire-options', widget.target.toJson()));
      if (!mounted) return;
      setState(() => _setup = setup);
      final start = setup.plugins.where((p) => p.id == setup.plugin).firstOrNull ?? setup.plugins.firstOrNull;
      if (start != null) _choose(start);
    } on RemoteRequestException catch (e) {
      if (mounted) setState(() => _loadError = e.message);
    }
  }

  // Another provider's titles and picked title mean nothing to this one, so its list starts empty.
  void _choose(AcquirePlugin plugin) {
    _reload?.cancel();
    _generation++;
    final options = plugin.options;
    setState(() {
      _plugin = plugin;
      _query.text = options.query.isEmpty ? _setup?.title ?? '' : options.query;
      _source.text = options.sourceUrl ?? '';
      _filter.text = options.filter;
      _quality = options.quality;
      _numbering = options.episodeOffset != null ? 2 : options.providerSeason != null ? 1 : 0;
      _offset.text = '${options.episodeOffset ?? 0}';
      _results = null;
      _titles = null;
      _pickedTitle = null;
      _ticked.clear();
      _busy = false;
      _failed = false;
      _status = '';
    });
    if (plugin.interactive) unawaited(_browse(_source.text.trim().isEmpty ? 'search' : 'releases', autoPick: true));
  }

  AcquireOptions? _options() {
    final offset = int.tryParse(_offset.text.trim());
    if (_numbering == 2 && offset == null) return null;
    return AcquireOptions(
      query: _query.text.trim(),
      sourceUrl: _source.text.trim().isEmpty ? null : _source.text.trim(),
      resolution: _quality,
      filter: _filter.text.trim(),
      episodeOffset: _numbering == 2 ? offset : null,
      providerSeason: _numbering == 1 ? _setup?.season : null,
    );
  }

  /// Lists a title's releases, or reloads those shown with the current options; `search` lists provider titles.
  Future<void> _browse(String action, {AcquireChoice? title, bool autoPick = false}) async {
    final plugin = _plugin;
    if (plugin == null || !plugin.interactive) return;
    _reload?.cancel();
    if (title != null) {
      _query.text = title.title;
      _source.text = title.id;
      _pickedTitle = title.title;
    }
    if (action == 'search') {
      _source.text = '';
      _pickedTitle = null;
    }
    final options = _options();
    if (options == null) {
      setState(() => _status = 'Enter a whole number for the episode offset.');
      return;
    }
    if (options.query.isEmpty) {
      setState(() => _status = 'Enter a title to search for.');
      return;
    }
    final generation = ++_generation;
    setState(() {
      _busy = true;
      _failed = false;
      _results = null;
      _ticked.clear();
      _status = action == 'search' ? 'Looking on ${plugin.name}…' : _pickedTitle == null ? 'Loading releases…' : 'Loading the releases of $_pickedTitle…';
    });
    try {
      final answer = await link.ask(
        'acquire-browse',
        {...widget.target.toJson(), 'plugin': plugin.id, 'action': action, 'options': options.toJson()},
        timeout: plugin.wait,
      );
      if (!mounted || generation != _generation) return;
      final results = AcquireResults.fromJson(answer);
      // A title that is clearly this one goes straight to its releases, without showing the titles first.
      final best = results.titles ? results.choices.where((c) => c.id == results.best).firstOrNull : null;
      if (autoPick && best != null) {
        _titles = results;
        unawaited(_browse('releases', title: best));
        return;
      }
      setState(() {
        _busy = false;
        _results = results;
        _failed = !results.success;
        if (results.titles) _titles = results;
        if (results.releases) _ticked.addAll(results.picks);
        _status = results.success && results.titles && autoPick && results.choices.length > 1
            ? 'Several titles could be this one. Tap the right one to see its releases.'
            : results.message;
      });
    } on RemoteRequestException catch (e) {
      // Replaced by a newer list the phone asked for, which answers instead.
      if (!mounted || generation != _generation || e.code == 'replaced') return;
      setState(() {
        _busy = false;
        _failed = true;
        _status = e.message;
      });
    }
  }

  // Changed release options reload the releases shown, or those of a typed provider page, once typing pauses.
  void _optionsChanged() {
    _reload?.cancel();
    if (_results?.titles ?? false) return;
    if (_results?.releases != true && _source.text.trim().isEmpty) return;
    _reload = Timer(const Duration(milliseconds: 600), () => unawaited(_browse('releases')));
    setState(() {});
  }

  List<AcquireChoice> get _selected => [for (final c in _results?.choices ?? const <AcquireChoice>[]) if (_ticked.contains(c.id)) c];

  /// Why Download waits, or what it will do; and whether it may.
  (bool, String) _verdict() {
    final plugin = _plugin;
    if (plugin == null) return (false, '');
    if (!plugin.interactive) return (!_downloading, "${plugin.name} gets the video for you. It doesn't list releases first.");
    final results = _results;
    // Until releases are listed, the list itself says what's happening; while changed options wait to reload them, the
    // ticks are of releases the new options may not list.
    if (results == null || !results.releases) return (false, '');
    if (_reload?.isActive ?? false) return (false, 'Updating releases…');
    if (_options() == null) return (false, 'Enter a whole number for the episode offset.');
    final selected = _selected;
    if (selected.isEmpty) {
      return (false, results.picks.isEmpty ? _status : _movie ? 'Tick a release, or use Select best match.' : 'Tick releases, or use Select best matches.');
    }
    final episodes = selected.where((c) => !c.assignable).toList();
    final packs = selected.length - episodes.length;
    if (episodes.any((c) => !c.matches)) {
      return (false, 'Only releases of a requested episode, season packs and specials can be downloaded. Change the quality, filter or numbering if needed.');
    }
    if (episodes.map((c) => c.episode).toSet().length != episodes.length) return (false, 'Choose one release per episode, or use Select best matches.');
    final single = selected.length == 1 && selected.single.assignable;
    return (
      !_downloading && !_busy,
      single
          ? 'It has no episode number, so check it is the episode or season you want.'
          : '${_count(selected.length, 'release')} ticked${packs == 0 ? '' : ', with ${_count(packs, 'season pack or special', 'season packs or specials')}'}. Nothing downloads until you choose Download.',
    );
  }

  static String _count(int n, String one, [String? many]) => '$n ${n == 1 ? one : many ?? '${one}s'}';

  Future<void> _download() async {
    final plugin = _plugin;
    final options = _options();
    if (plugin == null || options == null) return;
    setState(() {
      _downloading = true;
      _status = 'Asking ${plugin.name}…';
    });
    try {
      final answer = await link.ask(
        'acquire-start',
        {
          ...widget.target.toJson(),
          'plugin': plugin.id,
          'options': options.toJson(),
          'selected': [for (final c in _selected) c.id],
          'remember': _remember,
        },
        timeout: plugin.wait,
      );
      if (!mounted) return;
      final message = answer['message'] is String ? answer['message'] as String : '';
      if (answer['success'] == true) {
        Navigator.of(context).pop(message.isEmpty ? '${plugin.name} is getting it.' : message);
        return;
      }
      setState(() {
        _downloading = false;
        _status = message.isEmpty ? "${plugin.name} couldn't get it." : message;
      });
    } on RemoteRequestException catch (e) {
      if (!mounted) return;
      setState(() {
        _downloading = false;
        _status = e.message;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final setup = _setup;
    final height = MediaQuery.sizeOf(context).height;
    return SizedBox(
      height: height * 0.92,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Padding(padding: EdgeInsets.only(top: 10, bottom: 6), child: SheetGrip()),
          Padding(padding: const EdgeInsets.fromLTRB(20, 4, 12, 0), child: _heading(setup)),
          Expanded(child: setup == null ? _loading() : _body(setup)),
        ],
      ),
    );
  }

  Widget _heading(AcquireSetup? setup) {
    final subtitle = setup == null
        ? ''
        : setup.movie
        ? [?setup.year?.toString(), 'Film', 'on ${link.pcName}'].join(' · ')
        : [
            setup.title,
            if (setup.season != null) 'Season ${setup.season}',
            if (setup.aired > 0) '${setup.aired} missing',
            if (setup.upcoming > 0) '${setup.upcoming} upcoming',
          ].join(' · ');
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(setup?.heading ?? 'Acquire', style: display(24), maxLines: 2, overflow: TextOverflow.ellipsis),
              if (subtitle.isNotEmpty) ...[
                const SizedBox(height: 4),
                Text(subtitle, style: const TextStyle(fontSize: 13, color: Palette.muted, height: 1.35)),
              ],
            ],
          ),
        ),
        const SizedBox(width: 8),
        const SheetClose(),
      ],
    );
  }

  Widget _loading() {
    final error = _loadError;
    if (error == null) return const Center(child: CircularProgressIndicator(color: Palette.accent, strokeWidth: 2.5));
    return _message(Icons.error_outline_rounded, "Couldn't start Acquire", error, action: ('Try again', _load));
  }

  Widget _message(IconData icon, String title, String text, {(String, VoidCallback)? action}) => Padding(
    padding: const EdgeInsets.all(28),
    child: Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Icon(icon, color: Palette.accent, size: 30),
        const SizedBox(height: 12),
        Text(title, textAlign: TextAlign.center, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
        const SizedBox(height: 6),
        Text(text, textAlign: TextAlign.center, style: const TextStyle(fontSize: 13.5, color: Palette.muted, height: 1.4)),
        if (action != null) ...[
          const SizedBox(height: 16),
          Pebble(width: 160, onTap: action.$2, child: Text(action.$1, style: const TextStyle(fontWeight: FontWeight.w600))),
        ],
      ],
    ),
  );

  Widget _body(AcquireSetup setup) {
    final plugin = _plugin;
    if (plugin == null) {
      final kind = switch (setup.contentType) {
        'anime' => 'anime',
        'movie' => 'films',
        _ => 'shows',
      };
      return _message(
        Icons.extension_off_outlined,
        'No plugin gets $kind',
        'Install an acquisition plugin that gets $kind in BlackPearl on the PC, under Settings › Plugins.',
      );
    }
    final (canDownload, hint) = _verdict();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(20, 14, 20, 12),
            children: [
              if (setup.plugins.length > 1) ...[
                const SheetLabel('Provider'),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [for (final p in setup.plugins) _ProviderChip(plugin: p, selected: p.id == plugin.id, onTap: () => _choose(p))],
                ),
                const SizedBox(height: 16),
              ],
              if (!plugin.interactive)
                _message(Icons.download_rounded, '${plugin.name} gets the video for you', "It doesn't list releases first. Choose Acquire to send it the request.")
              else ...[
                _searchRow(plugin),
                const SizedBox(height: 12),
                _optionsRow(setup),
                if (_showOptions) _moreOptions(setup),
                const SizedBox(height: 6),
                ..._list(setup, plugin),
              ],
            ],
          ),
        ),
        _footer(plugin, canDownload, hint),
      ],
    );
  }

  Widget _searchRow(AcquirePlugin plugin) => Row(
    children: [
      Expanded(
        child: SheetField(
          controller: _query,
          label: 'Title on ${plugin.name}',
          icon: Icons.search_rounded,
          onSubmitted: (_) => unawaited(_browse('search')),
        ),
      ),
      const SizedBox(width: 8),
      Pebble(
        height: 48,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        enabled: !_downloading,
        onTap: () => unawaited(_browse('search')),
        child: const Text('Search', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
      ),
    ],
  );

  Widget _optionsRow(AcquireSetup setup) => Row(
    children: [
      Expanded(
        child: SheetSegments<int>(
          label: 'Quality',
          scrolls: true,
          choices: const [(1080, '1080p'), (720, '720p'), (2160, '2160p'), (480, '480p'), (0, 'Any')],
          selected: _quality,
          onChanged: (value) {
            setState(() => _quality = value);
            _optionsChanged();
          },
        ),
      ),
      const SizedBox(width: 8),
      Pebble(
        height: 46,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        onTap: () => setState(() => _showOptions = !_showOptions),
        semanticLabel: _showOptions ? 'Hide options' : 'More options',
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.tune_rounded, size: 18),
            const SizedBox(width: 6),
            Text(_showOptions ? 'Less' : 'Options', style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w500)),
          ],
        ),
      ),
    ],
  );

  Widget _moreOptions(AcquireSetup setup) {
    final suggested = _selected.map((c) => c.suggestedFilter).whereType<String>().firstOrNull;
    return Padding(
      padding: const EdgeInsets.only(top: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SheetField(controller: _filter, label: 'Release filter', hint: 'Show <<episode_number>> 1080p', onChanged: (_) => _optionsChanged()),
          Row(
            children: [
              const Expanded(
                child: Text('Write <<variable>> where release names change, such as the episode.', style: TextStyle(fontSize: 12, color: Palette.muted)),
              ),
              TextButton(
                onPressed: suggested == null
                    ? null
                    : () {
                        _filter.text = suggested;
                        _optionsChanged();
                      },
                child: const Text('Use ticked release'),
              ),
            ],
          ),
          const SizedBox(height: 10),
          SheetField(controller: _source, label: 'Provider page', hint: 'Optional: a show page or search address', onChanged: (_) => _optionsChanged()),
          if (!setup.movie) ...[
            const SizedBox(height: 14),
            const SheetLabel('Episode numbering'),
            SheetSegments<int>(
              label: 'Episode numbering',
              scrolls: true,
              choices: const [(0, 'Automatic'), (1, 'Season starts at 1'), (2, 'Offset')],
              selected: _numbering,
              onChanged: (value) {
                setState(() => _numbering = value);
                _optionsChanged();
              },
            ),
            if (_numbering == 2) ...[
              const SizedBox(height: 10),
              SheetField(controller: _offset, label: 'Added to each episode number', number: true, onChanged: (_) => _optionsChanged()),
            ],
          ],
          const SizedBox(height: 6),
        ],
      ),
    );
  }

  List<Widget> _list(AcquireSetup setup, AcquirePlugin plugin) {
    final results = _results;
    final busy = _busy || (_reload?.isActive ?? false);
    final header = <Widget>[
      if (results != null && results.releases && _titles != null && (_titles!.choices.length > 1))
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            onPressed: () => setState(() {
              _generation++;
              _results = _titles;
              _ticked.clear();
              _status = '';
            }),
            icon: const Icon(Icons.arrow_back_rounded, size: 18),
            label: Text('Titles on ${plugin.name}'),
          ),
        ),
    ];
    if (busy || results == null) {
      return [
        ...header,
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 36),
          child: busy
              ? Column(
                  children: [
                    const CircularProgressIndicator(color: Palette.accent, strokeWidth: 2.5),
                    const SizedBox(height: 14),
                    Text(_status, textAlign: TextAlign.center, style: const TextStyle(color: Palette.muted, fontSize: 13)),
                  ],
                )
              : Text(
                  _failed ? _status : 'Search ${plugin.name} to list its titles.',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: _failed ? Palette.danger : Palette.muted, fontSize: 13.5),
                ),
        ),
      ];
    }
    if (results.choices.isEmpty) {
      return [
        ...header,
        _message(
          Icons.search_off_rounded,
          !results.success ? "Couldn't get results from ${plugin.name}" : results.titles ? 'No matching titles' : 'No releases to show',
          !results.success ? results.message : results.titles ? 'Try a shorter or different search title.' : 'Try another quality, filter or provider.',
        ),
      ];
    }
    if (results.titles) {
      return [
        Padding(
          padding: const EdgeInsets.fromLTRB(2, 6, 2, 8),
          child: Text(
            _status.isNotEmpty ? _status : '${results.choices.length} titles on ${plugin.name} · tap the one that is this ${setup.movie ? 'film' : 'show'}',
            style: const TextStyle(fontSize: 12.5, color: Palette.muted),
          ),
        ),
        for (final title in results.choices)
          _TitleRow(choice: title, best: title.id == results.best, onTap: () => unawaited(_browse('releases', title: title))),
      ];
    }
    // Releases, grouped by the episode each provides: requested episodes first, in the order ranking gave them.
    final groups = <String, List<AcquireChoice>>{};
    for (final c in results.choices) {
      groups.putIfAbsent(c.code ?? '', () => []).add(c);
    }
    final covered = {for (final c in results.choices) if (c.matches) _episodeNumber(c.episode ?? '', setup)};
    final waiting = setup.episodes.where((e) => !covered.contains(e.episode)).toList();
    final picks = results.picks.length;
    return [
      ...header,
      Row(
        children: [
          Expanded(
            child: Text(
              '${_pickedTitle ?? 'Releases'} · ${results.choices.length}${results.total > results.choices.length ? ' of ${results.total}' : ''}',
              style: const TextStyle(fontSize: 13, color: Palette.muted),
            ),
          ),
          if (picks > 0)
            TextButton(
              onPressed: () => setState(() {
                _ticked
                  ..clear()
                  ..addAll(results.picks);
              }),
              child: Text(setup.movie ? 'Select best match' : 'Select best matches · $picks'),
            ),
        ],
      ),
      for (final MapEntry(key: code, value: choices) in groups.entries) ...[
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 12, 4, 4),
          child: Text(
            code.isEmpty ? (setup.movie ? 'Releases' : 'Packs and other releases') : _episodeLabel(code, setup),
            style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
          ),
        ),
        for (final c in choices)
          _ReleaseRow(
            choice: c,
            ticked: _ticked.contains(c.id),
            onTap: _downloading
                ? null
                : () => setState(() {
                    if (!_ticked.remove(c.id)) _ticked.add(c.id);
                  }),
          ),
      ],
      if (!setup.movie)
        for (final e in waiting)
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              decoration: BoxDecoration(color: Palette.well, borderRadius: BorderRadius.circular(14)),
              child: Text(
                'Episode ${e.episode}${e.upcoming && e.airDate != null ? ' · airs ${airDateLabel(e.airDate)}' : ''} · no matching release yet.',
                style: const TextStyle(fontSize: 13, color: Palette.muted),
              ),
            ),
          ),
    ];
  }

  // A plugin gives the requested episode as S01E03, or as the episode's number alone. Another season's episode is none
  // of the request's.
  static int? _episodeNumber(String episode, AcquireSetup setup) {
    final code = RegExp(r'^[sS](\d+)[eE](\d+)').firstMatch(episode);
    if (code != null) return setup.season == null || int.parse(code.group(1)!) == setup.season ? int.parse(code.group(2)!) : null;
    return int.tryParse(episode.trim());
  }

  static String _episodeLabel(String code, AcquireSetup setup) {
    final number = _episodeNumber(code, setup);
    final title = setup.episodes.where((e) => e.episode == number).firstOrNull?.title;
    final known = number != null && setup.episodes.any((e) => e.episode == number);
    final label = number == null ? code : 'Episode $number';
    return [label, ?title, if (!known) 'not requested'].join(' · ');
  }

  Widget _footer(AcquirePlugin plugin, bool canDownload, String hint) {
    final count = _selected.length;
    final label = _downloading
        ? 'Asking ${plugin.name}…'
        : !plugin.interactive
        ? 'Acquire with ${plugin.name}'
        : count == 0
        ? 'Download'
        : 'Download ${_count(count, 'release')}';
    return Container(
      padding: EdgeInsets.fromLTRB(20, 10, 20, 16 + MediaQuery.paddingOf(context).bottom),
      decoration: const BoxDecoration(color: Palette.surface, boxShadow: [BoxShadow(color: Color(0x59000000), blurRadius: 24, offset: Offset(0, -10))]),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (hint.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Text(hint, style: TextStyle(fontSize: 12.5, color: _failed && hint == _status ? Palette.danger : Palette.muted, height: 1.35)),
            ),
          if (plugin.interactive)
            SheetSwitch(title: 'Remember these options for ${_setup?.title ?? 'this title'}', value: _remember, onChanged: (value) => setState(() => _remember = value)),
          const SizedBox(height: 6),
          Pebble(
            lit: true,
            height: 54,
            enabled: canDownload,
            onTap: () => unawaited(_download()),
            semanticLabel: label,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                if (_downloading)
                  const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2, color: Palette.accentInk))
                else
                  const Icon(Icons.download_rounded, size: 20),
                const SizedBox(width: 10),
                Flexible(child: Text(label, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700))),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _ProviderChip extends StatelessWidget {
  const _ProviderChip({required this.plugin, required this.selected, required this.onTap});
  final AcquirePlugin plugin;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    selected: selected,
    child: InkWell(
      borderRadius: BorderRadius.circular(20),
      onTap: onTap,
      child: Container(
        height: 40,
        padding: EdgeInsets.fromLTRB(selected ? 10 : 14, 0, 14, 0),
        decoration: BoxDecoration(
          color: selected ? Palette.accentSoft : Palette.elevated,
          borderRadius: BorderRadius.circular(20),
          border: selected ? Border.all(color: Palette.accent, width: 1.5) : null,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (selected) ...[const Icon(Icons.check_rounded, size: 16, color: Palette.accent), const SizedBox(width: 6)],
            Text(plugin.name, style: TextStyle(fontSize: 14, fontWeight: selected ? FontWeight.w600 : FontWeight.w500, color: selected ? Palette.accent : Palette.ink)),
          ],
        ),
      ),
    ),
  );
}

class _TitleRow extends StatelessWidget {
  const _TitleRow({required this.choice, required this.best, required this.onTap});
  final AcquireChoice choice;
  final bool best;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 4),
    child: Material(
      color: best ? Palette.elevated : Colors.transparent,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16), side: best ? const BorderSide(color: Palette.accent, width: 1.5) : BorderSide.none),
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 8,
                      runSpacing: 4,
                      children: [
                        Text(choice.title, style: TextStyle(fontSize: 15, fontWeight: best ? FontWeight.w600 : FontWeight.w500)),
                        if (best)
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                            decoration: BoxDecoration(color: Palette.accent, borderRadius: BorderRadius.circular(6)),
                            child: const Text('Best match', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: Palette.accentInk)),
                          ),
                      ],
                    ),
                    if (choice.detail.isNotEmpty) ...[
                      const SizedBox(height: 3),
                      Text(choice.detail, style: const TextStyle(fontSize: 12.5, color: Palette.muted)),
                    ],
                  ],
                ),
              ),
              Icon(Icons.chevron_right_rounded, color: best ? Palette.accent : Palette.muted),
            ],
          ),
        ),
      ),
    ),
  );
}

class _ReleaseRow extends StatelessWidget {
  const _ReleaseRow({required this.choice, required this.ticked, this.onTap});
  final AcquireChoice choice;
  final bool ticked;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    // A release of an episode that wasn't asked for, or in another quality, is dimmed: it can be ticked, not downloaded.
    final dimmed = !choice.matches && !choice.assignable;
    // The plugin's own detail says how the release compares with the request; without one, the phone says it.
    final note = [
      if (choice.detail.isNotEmpty) choice.detail else if (choice.matches) 'matches' else if (!choice.assignable) 'not what was asked for',
      if (choice.assignable) 'no episode number',
    ].join(' · ');
    return Semantics(
      checked: ticked,
      child: Padding(
        padding: const EdgeInsets.only(bottom: 2),
        child: Material(
          color: ticked ? Palette.elevated : Colors.transparent,
          borderRadius: BorderRadius.circular(14),
          child: InkWell(
            borderRadius: BorderRadius.circular(14),
            onTap: onTap,
            child: Opacity(
              opacity: dimmed && !ticked ? 0.6 : 1,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
                child: Row(
                  children: [
                    TickBox(ticked: ticked, dimmed: dimmed),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(choice.title, style: const TextStyle(fontSize: 12.5, height: 1.35, fontFamily: 'monospace', color: Color(0xFFDCE4DE))),
                          const SizedBox(height: 3),
                          Text(
                            note,
                            style: TextStyle(fontSize: 12, color: ticked && dimmed ? const Color(0xFFE8C66A) : choice.matches ? Palette.accent : Palette.muted),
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
    );
  }
}
