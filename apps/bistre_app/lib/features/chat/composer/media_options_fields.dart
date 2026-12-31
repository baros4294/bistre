import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/controls/bistre_segmented_control.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

const kDefaultImageRatios = [
  '1:1',
  '16:9',
  '9:16',
  '4:3',
  '3:4',
  '3:2',
  '2:3',
  '21:9',
];
const kDefaultImageSizes = [
  '1K',
  '2K',
  '4K',
  '1024x1024',
  '1536x1024',
  '1024x1536',
];
const kDefaultVideoRatios = ['16:9', '9:16', '1:1', '4:3', '3:4', '21:9'];
const kDefaultVideoSizes = ['480p', '720p', '1080p', '4k'];
const kDefaultVideoDurations = [4, 5, 8, 10, 15];
const kSpeedPresetsMilli = [750, 1000, 1250, 1500, 2000];
const kImageFormats = ['png', 'webp', 'jpeg'];
const kAudioFormats = ['wav', 'mp3', 'flac', 'opus', 'aac'];

/// Pure-core parser returning a positive integer clamped to `1..max`, or null.
int? parsePositiveClamped(String s, int max) => switch (int.tryParse(s)) {
  final p? when p >= 1 => p.clamp(1, max),
  _ => null,
};

/// Returns null when [s] is empty, otherwise [s].
String? nonEmptyOrNull(String s) => s.isEmpty ? null : s;

/// Returns [values] when non-empty, otherwise [fallback].
List<T> mediaChoicesOrDefault<T>(List<T> values, List<T> fallback) =>
    values.isNotEmpty ? values : fallback;

/// Reusable form-row builder for [MediaOptionsPopoverBody].
final class MediaOptionFormKit<F extends Enum> {
  const MediaOptionFormKit(
    this.l10n,
    this.fields, {
    required this.reduceMotionOverride,
  });

  final BistreLocalizationController l10n;
  final Map<F, (TextEditingController, FocusNode)> fields;
  final bool reduceMotionOverride;

  Widget _section(String label, List<Widget> body) =>
      BistreSpacing.only(b: BistreSpacing.s12).pad(
        bistreColumn([
          InkText.label(label, isHeader: true),
          ...body,
        ], spacing: BistreSpacing.s4),
      );

  Widget dropdown<T>(
    L10nKey title,
    List<T> choices,
    T? chosen,
    ValueChanged<T?> onSelect, {
    String Function(T)? label,
    Widget? Function(T)? leading,
    Widget? customRow,
  }) {
    final optionLabel = l10n.t(title);
    String fmt(T c) => label != null ? label(c) : '$c';
    return _section(optionLabel, [
      BistreDropdown<T?>(
        expand: true,
        alignStart: true,
        formField: true,
        searchable: true,
        reduceMotionOverride: reduceMotionOverride,
        semanticsLabel: optionLabel,
        selected: chosen,
        onSelected: onSelect,
        options: [
          BistreDropdownOption(
            value: null,
            label: l10n.t(L10nKey.chatMediaDefault),
          ),
          if (chosen != null && !choices.contains(chosen))
            BistreDropdownOption(
              value: chosen,
              label: fmt(chosen),
              leading: leading?.call(chosen),
            ),
          for (final c in choices)
            BistreDropdownOption(
              value: c,
              label: fmt(c),
              leading: leading?.call(c),
            ),
        ],
      ),
      if (customRow != null)
        BistreSpacing.only(t: BistreSpacing.s4).pad(customRow),
    ]);
  }

  Widget triBool(L10nKey title, bool? chosen, ValueChanged<bool?> onSelect) {
    final optionLabel = l10n.t(title);
    return _section(optionLabel, [
      BistreSegmentedControl<bool?>(
        expand: true,
        reduceMotionOverride: reduceMotionOverride,
        semanticsLabel: optionLabel,
        selected: chosen,
        onSelected: onSelect,
        options: [
          BistreSegmentedOption(
            value: null,
            label: l10n.t(L10nKey.chatMediaDefault),
          ),
          BistreSegmentedOption(
            value: true,
            label: l10n.t(L10nKey.chatMediaOptionOn),
          ),
          BistreSegmentedOption(
            value: false,
            label: l10n.t(L10nKey.chatMediaOptionOff),
          ),
        ],
      ),
    ]);
  }

  Widget applyRow(
    F field,
    L10nKey placeholderKey,
    ValueChanged<String> onApply, {
    int maxLines = 1,
    bool technical = false,
  }) {
    final (ctrl, focus) = fields[field]!;
    final hint = l10n.t(placeholderKey);
    void submit() => onApply(ctrl.text.trim());
    return bistreRow(
      [
        QuillInput(
          controller: ctrl,
          focusNode: focus,
          placeholder: hint,
          semanticsLabel: hint,
          maxLines: maxLines,
          compact: true,
          technical: technical,
          submitOnEnter: maxLines == 1,
          onSubmitted: submit,
        ).exp,
        EngravedButton(
          label: l10n.t(L10nKey.chatThinkingCustomApply),
          compact: true,
          onPressed: submit,
        ),
      ],
      spacing: BistreSpacing.s8,
      max: true,
    );
  }

  Widget labeledField(
    L10nKey title,
    F field,
    L10nKey placeholderKey,
    ValueChanged<String> onApply, {
    int maxLines = 1,
  }) => _section(l10n.t(title), [
    applyRow(field, placeholderKey, onApply, maxLines: maxLines),
  ]);

  Widget clampedIntGroup(
    L10nKey title,
    List<int> choices,
    int? chosen,
    F field,
    int max,
    ValueChanged<int?> onSelect, {
    String Function(int)? label,
    L10nKey? placeholder,
  }) => dropdown<int>(
    title,
    choices,
    chosen,
    onSelect,
    label: label,
    customRow: applyRow(
      field,
      placeholder ?? title,
      (s) => onSelect(parsePositiveClamped(s, max)),
      technical: true,
    ),
  );
}
