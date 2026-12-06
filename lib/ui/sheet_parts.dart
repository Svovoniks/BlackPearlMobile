import 'package:material_ui/material_ui.dart';

import 'theme.dart';

/// Small parts the Acquire and Add sheets share.

/// A placeholder's date, as `Jan 5, 2024`; the date as given when it isn't one.
String airDateLabel(String? date) {
  final day = DateTime.tryParse(date ?? '');
  if (day == null) return date ?? '';
  const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
  return '${months[day.month - 1]} ${day.day}, ${day.year}';
}

/// The grip at the top of a sheet.
class SheetGrip extends StatelessWidget {
  const SheetGrip({super.key});

  @override
  Widget build(BuildContext context) => Center(
    child: Container(width: 38, height: 4, decoration: BoxDecoration(color: Palette.muted.withValues(alpha: 0.4), borderRadius: BorderRadius.circular(2))),
  );
}

/// A small uppercase heading over a group of controls.
class SheetLabel extends StatelessWidget {
  const SheetLabel(this.text, {super.key});
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Text(text.toUpperCase(), style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600, letterSpacing: 0.6, color: Palette.muted)),
  );
}

/// A round close button for a sheet's corner.
class SheetClose extends StatelessWidget {
  const SheetClose({super.key, this.onTap});
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: 'Close',
    style: IconButton.styleFrom(backgroundColor: Palette.elevated, fixedSize: const Size(44, 44)),
    onPressed: onTap ?? () => Navigator.of(context).maybePop(),
    icon: const Icon(Icons.close_rounded, size: 20, color: Palette.ink),
  );
}

/// One choice of a few, side by side in a well.
class SheetSegments<T> extends StatelessWidget {
  const SheetSegments({super.key, required this.label, required this.choices, required this.selected, required this.onChanged, this.scrolls = false});
  final String label;
  final List<(T, String)> choices;
  final T selected;
  final ValueChanged<T>? onChanged;

  /// Wider than the screen: it scrolls sideways rather than squeezing its labels.
  final bool scrolls;

  @override
  Widget build(BuildContext context) {
    final row = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final (value, text) in choices)
          Semantics(
            button: true,
            selected: value == selected,
            label: '$label: $text',
            excludeSemantics: true,
            child: InkWell(
              borderRadius: BorderRadius.circular(11),
              onTap: onChanged == null ? null : () => onChanged!(value),
              child: Container(
                constraints: const BoxConstraints(minHeight: 40, minWidth: 48),
                padding: const EdgeInsets.symmetric(horizontal: 14),
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: value == selected ? Palette.accentSoft : Colors.transparent,
                  borderRadius: BorderRadius.circular(11),
                  border: value == selected ? Border.all(color: const Color(0xFF3E5A45), width: 1.5) : null,
                ),
                child: Text(
                  text,
                  style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: value == selected ? Palette.accent : const Color(0xFFB8C3BB)),
                ),
              ),
            ),
          ),
      ],
    );
    final well = Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(color: Palette.well, borderRadius: BorderRadius.circular(14)),
      child: row,
    );
    return scrolls ? SingleChildScrollView(scrollDirection: Axis.horizontal, child: well) : well;
  }
}

/// A square tick, filled while ticked.
class TickBox extends StatelessWidget {
  const TickBox({super.key, required this.ticked, this.dimmed = false});
  final bool ticked;
  final bool dimmed;

  @override
  Widget build(BuildContext context) => AnimatedContainer(
    duration: const Duration(milliseconds: 120),
    width: 24,
    height: 24,
    decoration: BoxDecoration(
      color: ticked ? Palette.accent : Colors.transparent,
      borderRadius: BorderRadius.circular(7),
      border: Border.all(color: ticked ? Palette.accent : Palette.muted.withValues(alpha: dimmed ? 0.5 : 0.9), width: 2),
    ),
    child: ticked ? const Icon(Icons.check_rounded, size: 17, color: Palette.accentInk) : null,
  );
}

/// A setting with a switch, the whole row taking the tap.
class SheetSwitch extends StatelessWidget {
  const SheetSwitch({super.key, required this.title, this.about, required this.value, required this.onChanged});
  final String title;
  final String? about;
  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) => MergeSemantics(
    child: InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: onChanged == null ? null : () => onChanged!(!value),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 52),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(title, style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w500)),
                  if (about != null) ...[
                    const SizedBox(height: 2),
                    Text(about!, style: const TextStyle(fontSize: 12.5, color: Palette.muted, height: 1.35)),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 12),
            Switch(value: value, onChanged: onChanged, activeThumbColor: Palette.accentInk, activeTrackColor: Palette.accent),
          ],
        ),
      ),
    ),
  );
}

/// A text field on the sheet's well.
class SheetField extends StatelessWidget {
  const SheetField({super.key, required this.controller, required this.label, this.hint, this.onChanged, this.onSubmitted, this.number = false, this.icon});
  final TextEditingController controller;
  final String label;
  final String? hint;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;
  final bool number;
  final IconData? icon;

  @override
  Widget build(BuildContext context) => TextField(
    controller: controller,
    onChanged: onChanged,
    onSubmitted: onSubmitted,
    keyboardType: number ? const TextInputType.numberWithOptions(signed: true) : TextInputType.text,
    textInputAction: onSubmitted == null ? TextInputAction.done : TextInputAction.search,
    style: const TextStyle(color: Palette.ink, fontSize: 15),
    decoration: InputDecoration(
      labelText: label,
      hintText: hint,
      hintStyle: const TextStyle(color: Palette.muted),
      labelStyle: const TextStyle(color: Palette.muted),
      prefixIcon: icon == null ? null : Icon(icon, color: Palette.muted, size: 20),
      filled: true,
      fillColor: Palette.well,
      isDense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
      border: OutlineInputBorder(borderRadius: BorderRadius.circular(16), borderSide: BorderSide.none),
    ),
  );
}
