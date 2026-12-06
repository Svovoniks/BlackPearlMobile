import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../app_model.dart';
import '../background/background_link.dart';
import '../connection/remote_link.dart';
import '../protocol/library.dart' show qualityLabel;
import '../storage/app_settings.dart';
import '../update/app_update.dart';
import 'pebbles.dart';
import 'theme.dart';

/// The Settings tab: the background connection, the quality away from home, how the player turns, crash reports, the
/// PC in use, and app updates.
///
/// Laid out for one hand: the title takes the top of the screen, which a thumb reaches worst, and the settings sit
/// below it as short rows. What a setting does is behind its ⓘ, in a sheet, rather than under every row.
class SettingsScreen extends StatelessWidget {
  const SettingsScreen({super.key, required this.model, required this.link, required this.onChoosePc, this.updater});
  final AppModel model;
  final RemoteLink link;
  final VoidCallback onChoosePc;

  /// Checks for and installs app updates; null where the app doesn't update itself.
  final AppUpdater? updater;

  @override
  Widget build(BuildContext context) {
    final settings = model.settings;
    // A taller phone leaves more of its top to the title, down to where the thumb reaches.
    final top = (MediaQuery.sizeOf(context).height * 0.11).clamp(40.0, 120.0);
    return Scaffold(
      body: SafeArea(
        bottom: false,
        child: ListenableBuilder(
          listenable: settings,
          builder: (context, _) => ListView(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
            children: [
              Padding(
                padding: EdgeInsets.fromLTRB(4, top, 4, 14),
                child: Text('Settings', style: display(34)),
              ),
              SettingsGroup(
                children: [
                  SettingSwitch(
                    icon: Icons.wifi_rounded,
                    title: 'Stay connected',
                    about: BackgroundLink.supported
                        ? 'The phone keeps its connection to ${link.pcName} after you close the app, so the lock screen and '
                              'the notification show what plays there with its play buttons, and the app opens already connected. '
                              'Android shows the notification while this is on; its Disconnect button drops the connection until you open the app again.'
                        : 'Only BlackPearl on Android stays connected in the background.',
                    value: settings.backgroundLink,
                    onChanged: BackgroundLink.supported ? settings.setBackgroundLink : null,
                  ),
                  if (BackgroundLink.supported)
                    SettingSwitch(
                      icon: Icons.volume_up_rounded,
                      title: 'Volume keys control the PC',
                      about:
                          "While the PC plays, the phone's volume buttons change the PC's volume, also with the screen locked. "
                          "Off, they change the phone's own. They are always the phone's while it plays the PC's sound or a video itself. "
                          'Needs Stay connected.',
                      value: settings.volumeKeys,
                      // Android gives the volume buttons to what its media controls show, which the connection above keeps there.
                      onChanged: settings.backgroundLink ? settings.setVolumeKeys : null,
                    ),
                ],
              ),
              const SizedBox(height: 12),
              SettingsGroup(
                children: [
                  SettingRow(
                    icon: Icons.hd_outlined,
                    title: 'Quality away from home',
                    about:
                        "What the phone asks for when it isn't on the PC's network. The PC converts the video as you watch; "
                        'at home the phone plays the file itself. The player can change it for one video.',
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
                    child: QualityChoice(value: settings.awayQuality, onChanged: settings.setAwayQuality),
                  ),
                  SettingSwitch(
                    icon: Icons.screen_rotation_rounded,
                    title: 'Turn with the phone',
                    about:
                        "On, the player turns as the phone does, as Android's Auto-rotate says. Off, each video opens in "
                        'its own shape, sideways for a wide video and upright for a tall one, and keeps it however you '
                        'hold the phone.',
                    value: settings.followPhoneRotation,
                    onChanged: settings.setFollowPhoneRotation,
                  ),
                ],
              ),
              const SizedBox(height: 12),
              SettingsGroup(
                children: [
                  SettingSwitch(
                    icon: Icons.shield_outlined,
                    title: 'Send crash reports',
                    about:
                        'Errors, crashes, how long startup and opening videos take, and how fast the connection to the PC is '
                        "go to BlackPearl's developer through Sentry. File paths, titles, addresses and names are removed first. "
                        'Each time you use the app is also counted, under a random number made for this installation, so the '
                        'developer knows how many people use BlackPearl.',
                    value: settings.crashReports,
                    onChanged: settings.setCrashReports,
                  ),
                  // It rides on crash reports: with those off it shows off and can't be turned on.
                  SettingSwitch(
                    key: const ValueKey('app-log'),
                    icon: Icons.notes_rounded,
                    title: "Send the app's log",
                    about:
                        'Crash reports also say what the app did just before, such as connecting to the PC, opening a '
                        "video or updating, and a connection or update that keeps failing is reported. Only the app's own "
                        'notes, never titles, names or addresses. Needs crash reports.',
                    value: settings.crashReports && settings.appLog,
                    onChanged: settings.crashReports ? settings.setAppLog : null,
                  ),
                ],
              ),
              const SizedBox(height: 12),
              SettingsGroup(
                children: [
                  SettingRow(
                    icon: Icons.computer_rounded,
                    title: link.pcName,
                    trailing: _SmallButton(label: 'Change', semanticLabel: 'Choose a PC', onTap: onChoosePc),
                  ),
                  if (updater != null) AppUpdates(updater: updater!),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// A panel holding a few rows of settings.
class SettingsGroup extends StatelessWidget {
  const SettingsGroup({super.key, required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Slab(
    padding: const EdgeInsets.symmetric(vertical: 4),
    // A clear Material of its own, so a row's ripple shows over the panel rather than under it.
    child: Material(
      type: MaterialType.transparency,
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children),
    ),
  );
}

/// One setting's line: its icon, its name, an ⓘ that says what it does, and whatever controls it at the end.
class SettingRow extends StatelessWidget {
  const SettingRow({super.key, required this.icon, required this.title, this.about, this.trailing, this.onTap, this.enabled = true});
  final IconData icon;
  final String title;

  /// What the setting does, shown in a sheet from the ⓘ beside its name. None: no ⓘ.
  final String? about;
  final Widget? trailing;

  /// A tap anywhere on the row but its ⓘ.
  final VoidCallback? onTap;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final about = this.about;
    final row = ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 56),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 4, 10, 4),
        child: Row(
          children: [
            Icon(icon, size: 22, color: enabled ? Palette.muted : Palette.muted.withValues(alpha: 0.5)),
            const SizedBox(width: 14),
            Expanded(
              child: Row(
                children: [
                  Flexible(
                    child: Text(
                      title,
                      style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w500, color: enabled ? Palette.ink : Palette.muted),
                    ),
                  ),
                  if (about != null) InfoButton(title: title, about: about),
                ],
              ),
            ),
            if (trailing != null) ...[const SizedBox(width: 8), trailing!],
          ],
        ),
      ),
    );
    if (onTap == null) return row;
    return InkWell(onTap: enabled ? onTap : null, child: row);
  }
}

/// A setting that is on or off. The whole row flips it, not only the switch.
class SettingSwitch extends StatelessWidget {
  const SettingSwitch({super.key, required this.icon, required this.title, required this.about, required this.value, required this.onChanged});
  final IconData icon;
  final String title;
  final String about;
  final bool value;

  /// Null: shown as it is, and can't be changed.
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    final onChanged = this.onChanged;
    // Not merged into one node: the ⓘ stays a button of its own for a screen reader, and the switch says its name.
    return SettingRow(
      icon: icon,
      title: title,
      about: about,
      enabled: onChanged != null,
      onTap: onChanged == null ? null : () => onChanged(!value),
      trailing: Semantics(
        label: title,
        child: Switch(
          value: value,
          onChanged: onChanged,
          activeThumbColor: Palette.accentInk,
          activeTrackColor: Palette.accent,
        ),
      ),
    );
  }
}

/// The ⓘ beside a setting's name: what it does, in a sheet that rises to the thumb.
class InfoButton extends StatelessWidget {
  const InfoButton({super.key, required this.title, required this.about});
  final String title;
  final String about;

  @override
  Widget build(BuildContext context) => IconButton(
    onPressed: () => showSettingInfo(context, title, about),
    tooltip: 'About $title',
    icon: const Icon(Icons.info_outline_rounded, size: 19),
    color: const Color(0xFF86938A),
    visualDensity: VisualDensity.compact,
  );
}

/// The sheet that says what a setting does.
Future<void> showSettingInfo(BuildContext context, String title, String about) => showModalBottomSheet<void>(
  context: context,
  useSafeArea: true,
  isScrollControlled: true,
  builder: (sheet) => SingleChildScrollView(
    padding: const EdgeInsets.fromLTRB(20, 10, 20, 20),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Center(
          child: Container(
            width: 38,
            height: 5,
            decoration: BoxDecoration(color: const Color(0xFF3A433D), borderRadius: BorderRadius.circular(3)),
          ),
        ),
        const SizedBox(height: 16),
        Text(title, style: display(22)),
        const SizedBox(height: 10),
        Text(about, style: const TextStyle(color: Color(0xFFB8C3BB), fontSize: 15, height: 1.5)),
        const SizedBox(height: 20),
        PebbleButton(label: 'Got it', lit: true, onTap: () => Navigator.of(sheet).pop()),
      ],
    ),
  ),
);

/// The qualities away from home, side by side for one tap.
class QualityChoice extends StatelessWidget {
  const QualityChoice({super.key, required this.value, required this.onChanged});
  final String value;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      for (final (i, quality) in AppSettings.qualities.indexed) ...[
        if (i > 0) const SizedBox(width: 6),
        Expanded(
          child: _QualityChip(
            label: quality == 'original' ? 'Original' : qualityLabel(quality),
            semanticLabel: qualityLabel(quality),
            selected: quality == value,
            onTap: () => onChanged(quality),
          ),
        ),
      ],
    ],
  );
}

class _QualityChip extends StatelessWidget {
  const _QualityChip({required this.label, required this.semanticLabel, required this.selected, required this.onTap});
  final String label;
  final String semanticLabel;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    selected: selected,
    inMutuallyExclusiveGroup: true,
    label: semanticLabel,
    excludeSemantics: true,
    child: Material(
      color: selected ? Palette.accent : Palette.elevated,
      shape: const StadiumBorder(),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: SizedBox(
          height: 46,
          child: Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6),
              // Four share a narrow phone: a label too long at large text shrinks rather than breaks.
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  label,
                  maxLines: 1,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                    color: selected ? Palette.accentInk : const Color(0xFFC9D3CB),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

/// A small pebble at the end of a row.
class _SmallButton extends StatelessWidget {
  const _SmallButton({required this.label, required this.onTap, this.semanticLabel});
  final String label;
  final String? semanticLabel;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => Pebble(
    height: 40,
    tapArea: Pebble.fingertip,
    padding: const EdgeInsets.symmetric(horizontal: 16),
    semanticLabel: semanticLabel,
    onTap: onTap,
    enabled: onTap != null,
    child: semanticLabel == null ? Text(label) : ExcludeSemantics(child: Text(label)),
  );
}

/// The app's version, and a way to check for a newer one now instead of waiting for the next automatic check.
class AppUpdates extends StatefulWidget {
  const AppUpdates({super.key, required this.updater});
  final AppUpdater updater;

  @override
  State<AppUpdates> createState() => _AppUpdatesState();
}

class _AppUpdatesState extends State<AppUpdates> {
  /// What the last check from here found, and the release on offer then. A later automatic check that finds another
  /// release makes the answer out of date, so it goes.
  String? _result;
  String? _resultRelease;

  Future<void> _check() async {
    final result = await widget.updater.check(manual: true);
    // A newer version also shows in the banner at the top of the screen.
    if (mounted && result != null) {
      setState(() {
        _result = result;
        _resultRelease = widget.updater.release?.version;
      });
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.updater,
    builder: (context, _) {
      final updater = widget.updater;
      final result = updater.release?.version == _resultRelease ? _result : null;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SettingRow(
            icon: Icons.system_update_rounded,
            title: 'BlackPearl Mobile ${updater.currentVersion}',
            about: 'The app looks for a newer version when you open it, and offers it at the top of the screen.',
            trailing: _SmallButton(
              label: 'Check',
              semanticLabel: 'Check for updates',
              onTap: updater.checking ? null : () => unawaited(_check()),
            ),
          ),
          // Below the row, the last in the list, so nothing moves under the finger when the answer comes.
          if (updater.checking || result != null)
            Padding(
              padding: EdgeInsets.fromLTRB(52, 0, 16, 12),
              child: Text(updater.checking ? 'Checking…' : result!, style: const TextStyle(color: Palette.muted, fontSize: 13, height: 1.35)),
            ),
        ],
      );
    },
  );
}
