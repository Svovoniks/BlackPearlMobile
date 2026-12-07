import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../connection/remote_link.dart';
import '../connection/transport.dart';
import '../protocol/library.dart';
import '../ui/library_screen.dart';
import '../ui/search_screen.dart';
import 'preview.dart';

/// A stand-in PC for Acquire and Add titles (`--preview=missing`, `--preview=add-title`, and the tests): a show with
/// two episodes on disk, a missing one and an upcoming one, a plugin that lists two titles and then releases, and a
/// metadata provider that finds a show already in the library, a new show and a film. With [versions] (`--preview=versions`),
/// the show's episodes are on the PC in two releases.
class TitlesStandIn {
  TitlesStandIn({this.delay = const Duration(milliseconds: 400), this.versions = false});

  /// How long each answer takes, as a PC running a plugin would.
  final Duration delay;
  final bool versions;
  final List<(String, Map<String, dynamic>)> asked = [];
  bool added = false;

  /// The release the show's seasons list, as the PC last said or was told.
  String chosen = '1080p WEB';
  static const releases = ['1080p WEB', '720p HDTV'];

  late final FakeRemoteLink link = FakeRemoteLink(pcName: 'Living room PC', status: const LinkStatus(LinkPhase.connected, path: NetworkPath.home))
    ..offered = {'library', 'watch', 'mark-watched', 'missing', 'acquire', 'add-title', if (versions) 'versions'}
    ..answer = answer;

  static const show = LibraryEntry(id: 'harbor-1', title: 'Harbor Lights', caption: 'Show · 2023', level: 'series', kind: 'Show', year: 2023);
  static const season = LibraryEntry(id: 'harbor-1', title: 'Season 1', caption: '2 episodes · 2 missing/upcoming', level: 'season', season: 1, kind: 'Show');

  static Map<String, dynamic> _episode(int n, String title, {String? airDate}) => {
    'id': 'harbor-$n',
    'title': 'Episode $n · $title',
    'caption': 'Harbor Lights · S01 E0$n',
    'level': 'episode',
    'season': 1,
    'episode': n,
    'kind': 'Show',
    'runtimeMinutes': 48,
    'playable': airDate == null,
    'placeholder': airDate != null,
    'airDate': airDate,
  };

  Future<Map<String, dynamic>> answer(String type, Map<String, dynamic> fields) async {
    asked.add((type, fields));
    await Future<void>.delayed(delay);
    switch (type) {
      case 'browse':
        final missing = fields['missing'] == true;
        final entries = fields['season'] == 1
            ? [_episode(1, 'Static'), _episode(2, 'Low Tide'), if (missing) _episode(3, 'Dead Air', airDate: '2024-01-05'), if (missing) _episode(4, 'Frequency', airDate: '2099-01-05')]
            : fields['parentId'] != null
            ? [
                {'id': 'harbor-1', 'title': 'Season 1', 'caption': '2 episodes · 1 missing', 'level': 'season', 'season': 1, 'kind': 'Show'},
                if (missing) {'id': 'harbor-s2', 'title': 'Season 2', 'caption': '0 episodes · Upcoming', 'level': 'season', 'season': 2, 'kind': 'Show', 'placeholder': true, 'airDate': '2099-03-01'},
              ]
            : [
                {'id': 'harbor-1', 'title': 'Harbor Lights', 'caption': 'Show · 2023 · 1 missing', 'level': 'series', 'kind': 'Show', 'year': 2023},
                if (missing)
                  {'id': 'quiet', 'title': 'The Long Quiet', 'caption': 'Movie · 2024 · Missing', 'level': 'movie', 'kind': 'Movie', 'year': 2024, 'placeholder': true, 'airDate': '2024-03-01'},
              ];
        return {'type': 'page', 'total': entries.length, 'page': 0, 'pageSize': 40, 'location': 'Harbor Lights', 'entries': entries};
      case 'versions' when versions:
        return {'type': 'versions', 'versions': releases, 'chosen': chosen};
      case 'choose-version' when versions && releases.contains(fields['version']):
        chosen = fields['version'] as String;
        return {'type': 'done'};
      case 'acquire-options':
        final movie = fields['level'] == 'movie';
        return {
          'type': 'acquire-options',
          'name': movie ? 'The Long Quiet (2024)' : 'Harbor Lights S01',
          'scope': movie ? 'movie' : fields['level'] == 'season' ? 'season' : 'episode',
          'title': movie ? 'The Long Quiet' : 'Harbor Lights',
          'year': movie ? 2024 : 2023,
          'season': movie ? null : 1,
          'contentType': movie ? 'movie' : 'show',
          'episodes': movie
              ? []
              : [
                  if (fields['level'] == 'season' || fields['id'] == 'harbor-3') {'season': 1, 'episode': 3, 'title': 'Dead Air', 'airDate': '2024-01-05', 'upcoming': false},
                  if (fields['level'] == 'season' || fields['id'] == 'harbor-4') {'season': 1, 'episode': 4, 'title': 'Frequency', 'airDate': '2099-01-05', 'upcoming': true},
                ],
          'episodeCount': movie ? 0 : fields['level'] == 'season' ? 2 : 1,
          'plugins': [
            {'id': 'subsplease', 'name': 'SubsPlease', 'interactive': true, 'timeoutSeconds': 120, 'options': {'query': movie ? 'The Long Quiet' : 'Harbor Lights', 'filter': ''}},
            {'id': 'tokyo', 'name': 'TokyoToshokan', 'interactive': true, 'timeoutSeconds': 120, 'options': {'query': movie ? 'The Long Quiet' : 'Harbor Lights', 'filter': ''}},
          ],
          'plugin': 'subsplease',
        };
      case 'acquire-browse':
        if (fields['action'] == 'search') {
          return {
            'type': 'acquire-results',
            'success': true,
            'message': '3 titles',
            'stage': 'shows',
            'choices': [
              {'id': 'show-1', 'title': 'Harbor Lights', 'detail': '2023 · 12 episodes listed'},
              {'id': 'show-2', 'title': 'Harbor Lights: Rebroadcast', 'detail': '2024 · 4 episodes listed'},
              {'id': 'show-3', 'title': 'Under the Harbor Lights', 'detail': '2019'},
            ],
            'total': 3,
            'picks': [],
            // The stand-in finds more than one, so the titles show rather than opening the first.
            'best': null,
          };
        }
        final quality = (fields['options'] as Map)['resolution'];
        final choices = [
          {'id': 'e3-1080', 'title': '[SubsPlease] Harbor Lights - 03 (1080p) [5C1A9E2B].mkv', 'detail': '1.4 GB', 'matches': quality == 1080 || quality == 0, 'episode': 'S01E03', 'code': 'S01E03', 'resolution': 1080, 'suggestedFilter': '[SubsPlease] Harbor Lights - <<episode_number>> (1080p)'},
          {'id': 'e3-720', 'title': '[SubsPlease] Harbor Lights - 03 (720p) [0D77F310].mkv', 'detail': '700 MB', 'matches': quality == 720 || quality == 0, 'episode': 'S01E03', 'code': 'S01E03', 'resolution': 720},
          {'id': 'e3-v2', 'title': '[SubsPlease] Harbor Lights - 03v2 (1080p) [E1F0C2D8].mkv', 'detail': '1.4 GB', 'matches': quality == 1080 || quality == 0, 'episode': 'S01E03', 'code': 'S01E03', 'resolution': 1080},
          {'id': 'batch', 'title': '[SubsPlease] Harbor Lights (01-02) (1080p) [Batch]', 'detail': '2.8 GB', 'matches': false, 'code': null, 'resolution': 1080, 'assignable': true},
        ];
        choices.sort((a, b) => (b['matches'] == true ? 1 : 0) - (a['matches'] == true ? 1 : 0));
        return {
          'type': 'acquire-results',
          'success': true,
          'message': '${choices.length} releases',
          'stage': 'releases',
          'choices': choices,
          'total': choices.length,
          'picks': [for (final c in choices) if (c['matches'] == true) c['id']].take(1).toList(),
          'best': null,
        };
      case 'acquire-start':
        return {'type': 'acquire-done', 'success': true, 'message': 'Sent Harbor Lights S01E03 to qBittorrent'};
      case 'title-search':
        return {
          'type': 'title-results',
          'results': [
            {'key': 'tmdb:tv:600', 'title': 'Harbor Lights', 'year': '2025', 'kind': 'Show', 'type': 'tv', 'provider': 'tmdb', 'overview': 'A ferry crew on a fog-bound coast.', 'upcoming': false, 'poster': null, 'existing': added ? {'id': 'fog-1', 'title': 'Harbor Lights', 'caption': 'Show · 2025', 'level': 'series', 'kind': 'Show'} : null},
            {'key': 'wikipedia:movie:700', 'title': 'Harbor Lights', 'year': '1998', 'kind': 'Movie', 'type': 'movie', 'provider': 'wikipedia', 'overview': 'A film.', 'upcoming': false, 'poster': null, 'existing': null},
            {'key': 'tvmaze:tv:501', 'title': 'Harbor Lights', 'year': '2023', 'kind': 'Show', 'type': 'tv', 'provider': 'tvmaze', 'overview': '', 'upcoming': false, 'poster': null, 'existing': {'id': 'harbor-1', 'title': 'Harbor Lights', 'caption': 'Show · 2023 · 1 missing', 'level': 'series', 'kind': 'Show', 'year': 2023}},
            {'key': 'tmdb:tv:900', 'title': 'Under the Harbor Lights', 'year': '2022', 'kind': 'Anime', 'type': 'tv', 'provider': 'tmdb', 'overview': '', 'upcoming': false, 'poster': null, 'existing': null},
          ],
          'warnings': [],
        };
      case 'title-details':
        final movie = fields['key'] == 'wikipedia:movie:700';
        return {
          'type': 'title-details',
          'key': fields['key'],
          'title': 'Harbor Lights',
          'year': movie ? '1998' : '2025',
          'kind': movie ? 'Movie' : 'Show',
          'provider': movie ? 'wikipedia' : 'tmdb',
          'overview': 'A ferry crew on a fog-bound coast starts hearing a radio station that went off the air in 1983.',
          'movie': movie,
          'runtimeMinutes': movie ? 104 : null,
          'seasons': movie
              ? []
              : [
                  {'number': 1, 'episodes': 8, 'aired': 8},
                  {'number': 2, 'episodes': 6, 'aired': 0},
                  {'number': 0, 'episodes': 2, 'aired': 2},
                ],
          'existing': null,
        };
      case 'title-add':
        added = true;
        return {
          'type': 'title-added',
          'entry': {'id': 'fog-1', 'title': 'Harbor Lights', 'caption': 'Show · 2025 · Missing', 'level': 'series', 'kind': 'Show', 'year': 2025, 'placeholder': true},
          'already': false,
        };
    }
    throw const RemoteRequestException('gone', 'The stand-in PC has nothing for that.');
  }
}

/// `--preview=missing`: a season with a missing and an upcoming episode; `--preview=versions`: the same season, whose
/// episodes the PC has in two releases; `--preview=add-title`: Search, on Add titles.
Widget titlesPreview(String screen) {
  final standIn = TitlesStandIn(versions: screen == 'versions');
  final actions = LibraryActions(watchHere: (entry, {bool fromStart = false, queue}) async {}, playOnPc: (entry, {bool fromStart = false, queue}) async => null);
  if (screen == 'missing' || screen == 'versions') return ShowScreen(link: standIn.link, show: TitlesStandIn.show, season: TitlesStandIn.season, actions: actions);
  return Scaffold(body: SearchScreen(link: standIn.link, actions: actions));
}
