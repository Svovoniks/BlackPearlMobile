import 'package:flutter/foundation.dart';

import 'library.dart';

/// Getting what the PC's library is missing (PHONE-REMOTE.md, "Getting what's missing"): Acquire runs the PC's
/// acquisition plugins for a missing episode, season or film, and Add titles looks a show or film up and adds it.

String? _text(Object? value) => value is String && value.isNotEmpty ? value : null;
int? _number(Object? value) => value is num && value.isFinite ? value.round() : null;
List<Object?> _list(Object? value) => value is List ? value : const [];

/// What Acquire is for: a placeholder `episode` or `movie` by its entry id, or a `season` by any entry of its show.
@immutable
class AcquireTarget {
  const AcquireTarget({required this.id, required this.level, this.season});
  final String id;
  final String level;
  final int? season;

  factory AcquireTarget.of(LibraryEntry entry) =>
      AcquireTarget(id: entry.id, level: entry.level == 'season' ? 'season' : entry.level == 'movie' ? 'movie' : 'episode', season: entry.season);

  Map<String, dynamic> toJson() => {'id': id, 'level': level, 'season': season};
}

/// A plugin's search and release options, as the PC's Acquire picker has them.
@immutable
class AcquireOptions {
  const AcquireOptions({this.query = '', this.sourceUrl, this.resolution, this.filter = '', this.episodeOffset, this.providerSeason});
  final String query;
  final String? sourceUrl;

  /// 0 for any quality; null for the picker's 1080p.
  final int? resolution;
  final String filter;
  final int? episodeOffset;
  final int? providerSeason;

  /// The quality as the picker shows it: 1080p when none was saved.
  int get quality => resolution ?? 1080;

  AcquireOptions copyWith({String? query, String? Function()? sourceUrl, int? resolution, String? filter, int? Function()? episodeOffset, int? Function()? providerSeason}) =>
      AcquireOptions(
        query: query ?? this.query,
        sourceUrl: sourceUrl != null ? sourceUrl() : this.sourceUrl,
        resolution: resolution ?? this.resolution,
        filter: filter ?? this.filter,
        episodeOffset: episodeOffset != null ? episodeOffset() : this.episodeOffset,
        providerSeason: providerSeason != null ? providerSeason() : this.providerSeason,
      );

  static AcquireOptions fromJson(Object? value, {String fallbackQuery = ''}) {
    if (value is! Map) return AcquireOptions(query: fallbackQuery);
    return AcquireOptions(
      query: _text(value['query']) ?? fallbackQuery,
      sourceUrl: _text(value['sourceUrl']),
      resolution: _number(value['resolution']),
      filter: value['filter'] is String ? value['filter'] as String : '',
      episodeOffset: _number(value['episodeOffset']),
      providerSeason: _number(value['providerSeason']),
    );
  }

  Map<String, dynamic> toJson() => {
    'query': query.trim(),
    'sourceUrl': sourceUrl?.trim().isEmpty ?? true ? null : sourceUrl!.trim(),
    'resolution': quality,
    'filter': filter.trim(),
    'episodeOffset': episodeOffset,
    'providerSeason': providerSeason,
  };
}

@immutable
class AcquirePlugin {
  const AcquirePlugin({required this.id, required this.name, this.description = '', this.interactive = false, this.timeoutSeconds = 120, required this.options});
  final String id;
  final String name;
  final String description;

  /// It lists titles and releases to pick from; one that isn't is just sent the request.
  final bool interactive;
  final int timeoutSeconds;

  /// What the PC's picker would start it with.
  final AcquireOptions options;

  /// How long the phone waits for one of its runs: the PC stops it after [timeoutSeconds].
  Duration get wait => Duration(seconds: timeoutSeconds.clamp(5, 3600) + 20);
}

@immutable
class AcquireEpisode {
  const AcquireEpisode({required this.season, required this.episode, this.title, this.airDate, this.upcoming = false});
  final int season;
  final int episode;
  final String? title;
  final String? airDate;
  final bool upcoming;
}

/// What the PC would acquire, and with which plugins.
@immutable
class AcquireSetup {
  const AcquireSetup({
    required this.name,
    required this.scope,
    required this.title,
    this.year,
    this.season,
    this.contentType = 'show',
    this.episodes = const [],
    this.episodeCount = 0,
    this.plugins = const [],
    this.plugin,
  });
  final String name;

  /// `episode`, `season` or `movie`.
  final String scope;
  final String title;
  final int? year;
  final int? season;
  final String contentType;
  final List<AcquireEpisode> episodes;
  final int episodeCount;
  final List<AcquirePlugin> plugins;

  /// The plugin to start with: the one used last for this title, or the first that lists releases.
  final String? plugin;

  bool get movie => scope == 'movie';
  int get aired => episodes.where((e) => !e.upcoming).length;
  int get upcoming => episodes.where((e) => e.upcoming).length;

  /// The picker's heading: what is being acquired.
  String get heading {
    if (movie) return 'Acquire $title';
    final numbers = episodes.map((e) => e.episode).toList()..sort();
    if (numbers.length == 1) return 'Acquire episode ${numbers.single}';
    if (numbers.isNotEmpty && episodeCount == numbers.length && numbers.last - numbers.first == numbers.length - 1) {
      return 'Acquire episodes ${numbers.first}–${numbers.last}';
    }
    return 'Acquire $episodeCount episodes';
  }

  static AcquireSetup fromJson(Map<String, dynamic> json) {
    final title = _text(json['title']) ?? '';
    return AcquireSetup(
      name: _text(json['name']) ?? title,
      scope: _text(json['scope']) ?? 'episode',
      title: title,
      year: _number(json['year']),
      season: _number(json['season']),
      contentType: _text(json['contentType']) ?? 'show',
      episodes: [
        for (final e in _list(json['episodes']))
          if (e is Map && _number(e['episode']) != null)
            AcquireEpisode(
              season: _number(e['season']) ?? 0,
              episode: _number(e['episode'])!,
              title: _text(e['title']),
              airDate: _text(e['airDate']),
              upcoming: e['upcoming'] == true,
            ),
      ],
      episodeCount: _number(json['episodeCount']) ?? _list(json['episodes']).length,
      plugins: [
        for (final p in _list(json['plugins']))
          if (p is Map && _text(p['id']) != null)
            AcquirePlugin(
              id: _text(p['id'])!,
              name: _text(p['name']) ?? _text(p['id'])!,
              description: _text(p['description']) ?? '',
              interactive: p['interactive'] == true,
              timeoutSeconds: _number(p['timeoutSeconds']) ?? 120,
              options: AcquireOptions.fromJson(p['options'], fallbackQuery: title),
            ),
      ],
      plugin: _text(json['plugin']),
    );
  }
}

/// A provider title, or one of its releases.
@immutable
class AcquireChoice {
  const AcquireChoice({required this.id, required this.title, this.detail = '', this.matches = false, this.episode, this.code, this.resolution, this.suggestedFilter, this.assignable = false});
  final String id;
  final String title;
  final String detail;

  /// A release of a requested episode, in the quality and filter asked for.
  final bool matches;

  /// The requested episode it provides.
  final String? episode;

  /// The episode it provides, requested or not, as `S01E03`.
  final String? code;
  final int? resolution;
  final String? suggestedFilter;

  /// A season pack or special with no episode number: never ticked by itself, but it may be.
  final bool assignable;
}

@immutable
class AcquireResults {
  const AcquireResults({required this.success, this.message = '', this.stage, this.choices = const [], this.total = 0, this.picks = const [], this.best});
  final bool success;
  final String message;

  /// `shows` for provider titles, `releases`, or null when there is nothing to list.
  final String? stage;
  final List<AcquireChoice> choices;
  final int total;

  /// The best release of each episode, as Select best matches ticks them.
  final List<String> picks;

  /// The provider title that is clearly this one.
  final String? best;

  bool get titles => stage == 'shows';
  bool get releases => stage == 'releases';

  static AcquireResults fromJson(Map<String, dynamic> json) => AcquireResults(
    success: json['success'] == true,
    message: _text(json['message']) ?? '',
    stage: _text(json['stage']),
    choices: [
      for (final c in _list(json['choices']))
        if (c is Map && _text(c['id']) != null)
          AcquireChoice(
            id: _text(c['id'])!,
            title: _text(c['title']) ?? _text(c['id'])!,
            detail: _text(c['detail']) ?? '',
            matches: c['matches'] == true,
            episode: _text(c['episode']),
            code: _text(c['code']) ?? _text(c['episode']),
            resolution: _number(c['resolution']),
            suggestedFilter: _text(c['suggestedFilter']),
            assignable: c['assignable'] == true,
          ),
    ],
    total: _number(json['total']) ?? 0,
    picks: [for (final id in _list(json['picks'])) if (id is String) id],
    best: _text(json['best']),
  );
}

/// What the PC's metadata providers found for Add titles.
@immutable
class TitleResult {
  const TitleResult({required this.key, required this.title, this.year, this.kind = 'Movie', this.movie = true, this.provider = '', this.overview = '', this.upcoming = false, this.poster, this.existing});
  final String key;
  final String title;
  final String? year;

  /// `Movie`, `Show` or `Anime`.
  final String kind;
  final bool movie;
  final String provider;
  final String overview;
  final bool upcoming;

  /// The poster's token for `art/<token>/<width>`.
  final String? poster;

  /// The library's entry, when the PC has this title already.
  final LibraryEntry? existing;

  String get source => providerName(provider);

  String get caption => [kind == 'Movie' ? 'Film' : kind, ?year, if (upcoming) 'Upcoming'].join(' · ');

  static TitleResult? fromJson(Object? value) {
    if (value is! Map || _text(value['key']) == null) return null;
    return TitleResult(
      key: _text(value['key'])!,
      title: _text(value['title']) ?? 'Untitled',
      year: _text(value['year']),
      kind: _text(value['kind']) ?? 'Movie',
      movie: value['type'] == 'movie',
      provider: _text(value['provider']) ?? '',
      overview: _text(value['overview']) ?? '',
      upcoming: value['upcoming'] == true,
      poster: _text(value['poster']),
      existing: LibraryEntry.fromJson(value['existing']),
    );
  }
}

String providerName(String provider) => switch (provider) {
  'tmdb' => 'TMDB',
  'tvmaze' => 'TVmaze',
  'wikipedia' => 'Wikipedia',
  _ => provider,
};

@immutable
class TitleSeason {
  const TitleSeason({required this.number, this.episodes = 0, this.aired = 0});
  final int number;

  /// Its episodes with a date, and how many of them have aired.
  final int episodes;
  final int aired;

  String get name => number == 0 ? 'Specials' : 'Season $number';
  String get detail => episodes == 0
      ? 'not announced'
      : aired == 0
      ? '$episodes ${episodes == 1 ? 'episode' : 'episodes'} · upcoming'
      : aired < episodes
      ? '$episodes episodes · ${episodes - aired} upcoming'
      : '$episodes ${episodes == 1 ? 'episode' : 'episodes'}';
}

@immutable
class TitleDetails {
  const TitleDetails({
    required this.key,
    required this.title,
    this.year,
    this.kind = 'Movie',
    this.movie = true,
    this.provider = '',
    this.overview = '',
    this.runtimeMinutes,
    this.releaseDate,
    this.upcoming = false,
    this.poster,
    this.seasons = const [],
    this.existing,
  });
  final String key;
  final String title;
  final String? year;
  final String kind;
  final bool movie;
  final String provider;
  final String overview;
  final int? runtimeMinutes;
  final String? releaseDate;
  final bool upcoming;
  final String? poster;
  final List<TitleSeason> seasons;
  final LibraryEntry? existing;

  static TitleDetails fromJson(Map<String, dynamic> json) => TitleDetails(
    key: _text(json['key']) ?? '',
    title: _text(json['title']) ?? 'Untitled',
    year: _text(json['year']),
    kind: _text(json['kind']) ?? 'Movie',
    movie: json['movie'] == true,
    provider: _text(json['provider']) ?? '',
    overview: _text(json['overview']) ?? '',
    runtimeMinutes: _number(json['runtimeMinutes']),
    releaseDate: _text(json['releaseDate']),
    upcoming: json['upcoming'] == true,
    poster: _text(json['poster']),
    seasons: [
      for (final s in _list(json['seasons']))
        if (s is Map && _number(s['number']) != null) TitleSeason(number: _number(s['number'])!, episodes: _number(s['episodes']) ?? 0, aired: _number(s['aired']) ?? 0),
    ],
    existing: LibraryEntry.fromJson(json['existing']),
  );
}
