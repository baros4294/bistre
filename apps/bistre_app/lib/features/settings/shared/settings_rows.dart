import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

export 'settings_master_detail.dart'
    show SettingsDrilldownRow, buildSettingsEntityList, buildSettingsOptionTile;

/// Back button + title header shared by Settings sub-pages.
class SettingsSubpageHeader extends StatelessWidget {
  const SettingsSubpageHeader({
    super.key,
    required this.onBack,
    this.backLabel,
    this.title,
    this.trailing,
    this.headingFocusNode,
  });

  final VoidCallback onBack;
  final String? backLabel;
  final String? title;
  final Widget? trailing;
  final FocusNode? headingFocusNode;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return bistreRow([
      EngravedButton(
        label: backLabel ?? l10n.t(L10nKey.settingsBack),
        quiet: true,
        borderless: true,
        compact: true,
        icon: BistreUiIcon.arrowBack,
        iconColor: theme.inkSecondary,
        onPressed: onBack,
      ),
      if (title case final heading?) ...[
        const SizedBox(width: 12),
        SettingsPageHeader(
          title: heading,
          role: InkTextRole.titleMedium,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          focusNode: headingFocusNode,
        ).exp,
      ],
      if (trailing case final extra?) extra,
    ], max: true);
  }
}

/// Builds localized [BistreDropdownOption] items from `(value, labelKey)` pairs.
List<BistreDropdownOption<T>> settingsDropdownOptions<T>(
  BistreLocalizationController l10n,
  List<(T, L10nKey)> pairs,
) => <BistreDropdownOption<T>>[
  for (final (value, key) in pairs)
    BistreDropdownOption<T>(value: value, label: l10n.t(key)),
];

/// Builds localized [BistreSegmentedOption] items from `(value, labelKey)` pairs.
List<BistreSegmentedOption<T>> settingsSegmentedOptions<T>(
  BistreLocalizationController l10n,
  List<(T, L10nKey)> pairs,
) => <BistreSegmentedOption<T>>[
  for (final (value, key) in pairs)
    BistreSegmentedOption<T>(value: value, label: l10n.t(key)),
];

/// Standard Settings row pairing a label/description with a [BistreSwitch].
Widget settingsToggleRow({
  Key? key,
  required String label,
  required bool value,
  required bool reduceMotionOverride,
  required ValueChanged<bool> onChanged,
  String? description,
  bool enabled = true,
  Widget? bottom,
  String? anchorKey,
}) => BistreSettingRow(
  key: key,
  label: label,
  description: description,
  bottom: bottom,
  anchorKey: anchorKey,
  trailing: BistreSwitch(
    value: value,
    enabled: enabled,
    semanticsLabel: label,
    reduceMotionOverride: reduceMotionOverride,
    onChanged: onChanged,
  ),
);

/// Uniform base width for trailing [BistreDropdown] controls down vertical Settings columns.
const double kSettingsTrailingDropdownWidth = 176.0;

/// Text-scaled uniform width for trailing [BistreDropdown] controls down Settings columns.
double settingsTrailingDropdownWidth(BuildContext context) =>
    (kSettingsTrailingDropdownWidth * textScaleOf(context)).clamp(
      kSettingsTrailingDropdownWidth,
      260.0,
    );

/// Viewport-clamped uniform column width for trailing Settings dropdowns, ledger filters,
/// and stacked trailing action buttons.
double settingsClampedTrailingWidth(BuildContext context, {double? target}) =>
    (MediaQuery.sizeOf(context).width - 48.0).clamp(
      140.0,
      target ?? settingsTrailingDropdownWidth(context),
    );

/// Uniform trailing column width for stacked Settings action buttons.
double settingsTrailingActionWidth(BuildContext context) =>
    settingsClampedTrailingWidth(context);

/// Shared bordered, searchable [BistreDropdown] filter trigger for Settings ledgers
/// (Shortcuts, Memory, Schedules) at one uniform text-scaled width.
Widget buildSettingsLedgerFilter<T>({
  Key? key,
  required T selected,
  required List<BistreDropdownOption<T>> options,
  required ValueChanged<T> onSelected,
  required String semanticsLabel,
  String? searchPlaceholder,
  Key? searchFieldKey,
  bool active = false,
  bool reduceMotionOverride = false,
  double minMenuWidth = 196,
  bool fullWidth = false,
}) {
  final dropdown = BistreDropdown<T>(
    key: key,
    selected: selected,
    options: options,
    onSelected: onSelected,
    semanticsLabel: semanticsLabel,
    searchPlaceholder: searchPlaceholder,
    searchFieldKey: searchFieldKey,
    searchable: true,
    expand: true,
    active: active,
    minMenuWidth: minMenuWidth,
    reduceMotionOverride: reduceMotionOverride,
  );
  if (fullWidth) return dropdown;
  return Builder(
    builder: (context) =>
        SizedBox(width: settingsClampedTrailingWidth(context), child: dropdown),
  );
}

/// Standard Settings row pairing a label/description with a [BistreDropdown].
Widget settingsDropdownRow<T>({
  Key? key,
  required String label,
  required T selected,
  required List<BistreDropdownOption<T>> options,
  required ValueChanged<T> onSelected,
  Key? dropdownKey,
  String? description,
  Widget? bottom,
  String? anchorKey,
  bool searchable = false,
  String? searchPlaceholder,
  Key? searchFieldKey,
  bool reduceMotionOverride = false,
  double? controlWidth,
}) => BistreSettingRow(
  key: key,
  label: label,
  description: description,
  bottom: bottom,
  anchorKey: anchorKey,
  trailing: Builder(
    builder: (context) => SizedBox(
      width: settingsClampedTrailingWidth(context, target: controlWidth),
      child: BistreDropdown<T>(
        key: dropdownKey,
        semanticsLabel: label,
        minTriggerWidth: kSettingsTrailingDropdownWidth,
        selected: selected,
        onSelected: onSelected,
        options: options,
        expand: true,
        searchable: searchable,
        searchPlaceholder: searchPlaceholder,
        searchFieldKey: searchFieldKey,
        reduceMotionOverride: reduceMotionOverride,
      ),
    ),
  ),
);

/// Caption-labeled [QuillInput] column shared by multi-field Settings forms.
class SettingsLabeledInput extends StatelessWidget {
  const SettingsLabeledInput({
    super.key,
    required this.label,
    required this.controller,
    required this.focusNode,
    required this.placeholder,
    required this.onSubmitted,
    this.inputKey,
    this.maxLines = 1,
    this.obscureText = false,
    this.onChanged,
    this.errorText,
    this.hasError = false,
    this.textDirection,
    this.technical = false,
  });

  final String label, placeholder;
  final TextEditingController controller;
  final FocusNode focusNode;
  final Key? inputKey;
  final int maxLines;
  final ValueChanged<String>? onChanged;
  final VoidCallback onSubmitted;
  final String? errorText;
  final bool obscureText, hasError, technical;
  final TextDirection? textDirection;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return bistreColumn([
      InkText.caption(label, color: theme.inkMuted),
      QuillInput(
        key: inputKey,
        controller: controller,
        focusNode: focusNode,
        placeholder: placeholder,
        semanticsLabel: label,
        maxLines: maxLines,
        obscureText: obscureText,
        inset: true,
        errorText: errorText,
        hasError: hasError || (errorText != null && errorText!.isNotEmpty),
        textDirection: textDirection,
        technical: technical,
        onChanged: onChanged,
        onSubmitted: onSubmitted,
      ),
    ], spacing: 4);
  }
}

/// Single-line [QuillInput] paired with a trailing action button, optionally stacking when narrow.
class SettingsInputActionBar extends StatelessWidget {
  const SettingsInputActionBar({
    super.key,
    required this.controller,
    required this.focusNode,
    required this.placeholder,
    required this.actionLabel,
    required this.onSubmit,
    this.onAction,
    this.onChanged,
    this.semanticsLabel,
    this.errorText,
    this.actionLeading,
    this.primaryAction = false,
    this.actionEnabled = true,
    this.compact = false,
    this.submitOnEnter = false,
    this.responsive = false,
    this.narrowMaxLines = 1,
    this.extraActions = const [],
    this.textDirection,
    this.technical = false,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final String placeholder, actionLabel;
  final VoidCallback onSubmit;
  final VoidCallback? onAction;
  final ValueChanged<String>? onChanged;
  final String? semanticsLabel, errorText;
  final Widget? actionLeading;
  final bool primaryAction, actionEnabled, compact, submitOnEnter, responsive;
  final bool technical;
  final int narrowMaxLines;
  final List<Widget> extraActions;
  final TextDirection? textDirection;

  Widget _buildInput(int maxLines) => QuillInput(
    controller: controller,
    focusNode: focusNode,
    placeholder: placeholder,
    semanticsLabel: semanticsLabel ?? placeholder,
    errorText: errorText,
    maxLines: maxLines,
    compact: compact,
    inset: true,
    submitOnEnter: submitOnEnter,
    textDirection: textDirection,
    technical: technical,
    onChanged: onChanged,
    onSubmitted: onSubmit,
  );

  Widget _buildRow(bool narrow) {
    final field = _buildInput(narrow ? narrowMaxLines : 1);
    final btn = EngravedButton(
      label: actionLabel,
      primary: primaryAction,
      compact: true,
      leading: actionLeading,
      onPressed: actionEnabled ? (onAction ?? onSubmit) : null,
    );
    final hasError = errorText != null && errorText!.isNotEmpty;
    final top = narrow
        ? field
        : bistreRow(
            [field.exp, btn],
            spacing: BistreSpacing.s8,
            max: true,
            crossAxisAlignment: hasError
                ? CrossAxisAlignment.start
                : CrossAxisAlignment.center,
          );
    if (!narrow && extraActions.isEmpty) return top;
    return bistreColumn([
      top,
      SizedBox(height: narrow ? 10 : BistreSpacing.s8),
      if (narrow)
        extraActions.isEmpty
            ? btn.align(AlignmentDirectional.centerStart)
            : BistreActionBar(primary: btn, secondary: extraActions)
      else
        bistreWrap(extraActions, spacing: BistreSpacing.s8),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    if (!responsive) return _buildRow(false);
    return LayoutBuilder(
      builder: (_, box) =>
          _buildRow(box.maxWidth < BistreBreakpoints.compactPane),
    );
  }
}

/// Highlighted warning or error callout box shared by Settings views.
class SettingsNoticeBox extends StatelessWidget {
  const SettingsNoticeBox({
    super.key,
    this.message,
    this.child,
    this.isError = false,
    this.flat = false,
  }) : assert(message != null || child != null);

  final String? message;
  final Widget? child;
  final bool isError, flat;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final accent = isError ? theme.statusErr : theme.statusWarn;
    final body = child ?? InkText.caption(message!, color: accent);
    return Semantics(
      liveRegion: true,
      child: flat
          ? ColoredBox(
              color: theme.reducedEffects
                  ? theme.bgSurface
                  : Color.alphaBlend(
                      accent.withValues(alpha: theme.isDark ? 0.14 : 0.08),
                      theme.bgElevated,
                    ),
              child: BistreSpacing.xy(
                BistreSpacing.s16,
                BistreSpacing.s12,
              ).pad(body),
            )
          : bistrePanel(
              theme.bgSurface,
              radius: BistreRadius.card,
              border: accent.withValues(alpha: isError ? 0.45 : 0.55),
              padding: EdgeInsetsDirectional.all(isError ? 12 : 10),
              child: body,
            ),
    );
  }
}

/// Standard Settings row whose `bottom` hosts a [QuillInput] plus optional error/extra widgets.
class SettingsInputRow extends StatelessWidget {
  const SettingsInputRow({
    super.key,
    required this.label,
    required this.controller,
    required this.focusNode,
    required this.placeholder,
    this.description,
    this.trailing,
    this.maxLines = 1,
    this.minLines = 1,
    this.obscureText = false,
    this.submitOnEnter = false,
    this.errorText,
    this.bottomExtra,
    this.onChanged,
    this.onSubmitted,
    this.anchorKey,
    this.textDirection,
    this.technical = false,
  });

  final String label, placeholder;
  final String? description, errorText, anchorKey;
  final Widget? trailing, bottomExtra;
  final TextEditingController controller;
  final FocusNode focusNode;
  final int maxLines, minLines;
  final bool obscureText, submitOnEnter, technical;
  final ValueChanged<String>? onChanged;
  final VoidCallback? onSubmitted;
  final TextDirection? textDirection;

  @override
  Widget build(BuildContext context) {
    final input = QuillInput(
      controller: controller,
      focusNode: focusNode,
      placeholder: placeholder,
      semanticsLabel: label,
      errorText: errorText,
      maxLines: maxLines,
      minLines: minLines,
      obscureText: obscureText,
      inset: true,
      submitOnEnter: submitOnEnter,
      textDirection: textDirection,
      technical: technical,
      onChanged: onChanged,
      onSubmitted: onSubmitted ?? () {},
    );
    return BistreSettingRow(
      label: label,
      description: description,
      trailing: trailing,
      anchorKey: anchorKey,
      bottom: bottomExtra == null
          ? input
          : bistreColumn([input, bottomExtra!], spacing: BistreSpacing.s8),
    );
  }
}

/// Compact single-line search [QuillInput] with an inline clear button when non-empty.
Widget buildSettingsSearchField(
  BistreLocalizationController l10n, {
  Key? fieldKey,
  required TextEditingController controller,
  required FocusNode focusNode,
  required String placeholder,
  required VoidCallback onChanged,
  VoidCallback? onSubmitted,
}) => QuillInput(
  key: fieldKey,
  controller: controller,
  focusNode: focusNode,
  placeholder: placeholder,
  semanticsLabel: placeholder,
  maxLines: 1,
  compact: true,
  tonal: true,
  inset: true,
  submitOnEnter: false,
  onChanged: (_) => onChanged(),
  onSubmitted: onSubmitted ?? () {},
  leading: Builder(
    builder: (ctx) => BistreUiIcon.search.glyph(
      13,
      focusNode.hasFocus
          ? BistreTheme.of(ctx).accentBrass
          : BistreTheme.of(ctx).inkMuted,
    ),
  ),
  trailing: controller.text.isEmpty
      ? null
      : bistreCloseButton(l10n.t(L10nKey.settingsClearSearch), () {
          controller.clear();
          onChanged();
        }, size: 12),
);
