import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'settings_helpers.dart' show SettingsDraftLifecycleMixin;

export 'settings_layout_surface.dart' show SettingsNoticeBox;
export 'settings_master_detail.dart' show buildSettingsOptionTile;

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
      ?trailing,
    ], max: true);
  }
}

/// Builds localized [BistreDropdownOption] items from `(value, labelKey)` pairs.
List<BistreDropdownOption<T>> settingsDropdownOptions<T>(
  BistreLocalizationController l10n,
  List<(T, L10nKey)> pairs,
) => [
  for (final (value, key) in pairs)
    BistreDropdownOption<T>(value: value, label: l10n.t(key)),
];

/// Builds localized [BistreSegmentedOption] items from `(value, labelKey)` pairs.
List<BistreSegmentedOption<T>> settingsSegmentedOptions<T>(
  BistreLocalizationController l10n,
  List<(T, L10nKey)> pairs,
) => [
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
double settingsClampedTrailingWidth(BuildContext context, {double? target}) {
  final maxW = target ?? settingsTrailingDropdownWidth(context);
  final minW = math.min(140.0, maxW);
  return (MediaQuery.sizeOf(context).width - 48.0).clamp(minW, maxW);
}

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
  return fullWidth
      ? dropdown
      : Builder(
          builder: (context) => SizedBox(
            width: settingsClampedTrailingWidth(context),
            child: dropdown,
          ),
        );
}

/// Standard Settings row pairing a label/description with a [BistreDropdown].
/// Clamps inline width via [BistreSettingRow.clampedTrailing] on desktop while
/// expanding to full width when stacked on mobile or large text scales.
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
  bool formField = false,
  String? searchPlaceholder,
  Key? searchFieldKey,
  bool reduceMotionOverride = false,
  double? controlWidth,
  double? minMenuWidth,
}) => Builder(
  builder: (context) {
    final targetW = controlWidth ?? settingsTrailingDropdownWidth(context);
    return BistreSettingRow(
      key: key,
      label: label,
      description: description,
      bottom: bottom,
      anchorKey: anchorKey,
      clampedTrailing: true,
      maxTrailingWidth: targetW,
      trailing: BistreDropdown<T>(
        key: dropdownKey,
        semanticsLabel: label,
        minTriggerWidth: math.min(targetW, kSettingsTrailingDropdownWidth),
        minMenuWidth: minMenuWidth ?? 136,
        selected: selected,
        onSelected: onSelected,
        options: options,
        expand: true,
        formField: formField,
        searchable: searchable,
        searchPlaceholder: searchPlaceholder,
        searchFieldKey: searchFieldKey,
        reduceMotionOverride: reduceMotionOverride,
      ),
    );
  },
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
    required this.technical,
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
  Widget build(BuildContext context) => bistreColumn([
    InkText.caption(label, color: BistreTheme.of(context).inkMuted),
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
      hasError: hasError || (errorText?.isNotEmpty ?? false),
      textDirection: textDirection,
      technical: technical,
      onChanged: onChanged,
      onSubmitted: onSubmitted,
    ),
  ], spacing: 4);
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
    this.primaryAction = false,
    this.actionEnabled = true,
    this.compact = false,
    this.submitOnEnter = false,
    this.responsive = false,
    this.narrowMaxLines = 1,
    this.extraActions = const [],
    this.textDirection,
    required this.technical,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final String placeholder, actionLabel;
  final VoidCallback onSubmit;
  final VoidCallback? onAction;
  final ValueChanged<String>? onChanged;
  final String? semanticsLabel, errorText;
  final bool primaryAction, actionEnabled, compact, submitOnEnter, responsive;
  final bool technical;
  final int narrowMaxLines;
  final List<Widget> extraActions;
  final TextDirection? textDirection;

  Widget _buildRow(bool narrow) {
    final field = QuillInput(
      controller: controller,
      focusNode: focusNode,
      placeholder: placeholder,
      semanticsLabel: semanticsLabel ?? placeholder,
      errorText: errorText,
      maxLines: narrow ? narrowMaxLines : 1,
      compact: compact,
      inset: true,
      submitOnEnter: submitOnEnter,
      textDirection: textDirection,
      technical: technical,
      onChanged: onChanged,
      onSubmitted: onSubmit,
    );
    final btn = EngravedButton(
      label: actionLabel,
      primary: primaryAction,
      compact: true,
      onPressed: actionEnabled ? (onAction ?? onSubmit) : null,
    );
    final hasError = errorText?.isNotEmpty ?? false;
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
        bistreWrap(extraActions, spacing: BistreSpacing.s8, center: true),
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
    required this.technical,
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

/// Binds blur commits, `deactivate()` flushes, IME composition guards, and
/// external value sync for a single-field Settings input.
class AutoCommitSettingsField extends StatefulWidget {
  const AutoCommitSettingsField({
    super.key,
    required this.controller,
    required this.focusNode,
    required this.syncedValue,
    required this.onCommit,
    required this.builder,
    this.autoSync = true,
    this.commitEnabled = true,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final String syncedValue;

  /// Returns true when the draft is valid and committed (clearing dirty state).
  /// Must skip `setState` when [fromDeactivate] is true.
  final bool Function({required bool fromDeactivate}) onCommit;
  final Widget Function(BuildContext context, VoidCallback markDirty) builder;
  final bool autoSync;
  final bool commitEnabled;

  @override
  State<AutoCommitSettingsField> createState() =>
      _AutoCommitSettingsFieldState();
}

class _AutoCommitSettingsFieldState extends State<AutoCommitSettingsField>
    with SettingsDraftLifecycleMixin<AutoCommitSettingsField> {
  late String _lastSyncedValue = widget.syncedValue;

  @override
  Iterable<TextEditingController> get draftControllers => [widget.controller];

  @override
  Iterable<FocusNode> get draftFocusNodes => [widget.focusNode];

  @override
  void didUpdateWidget(covariant AutoCommitSettingsField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.syncedValue == _lastSyncedValue) return;
    if (widget.autoSync && canSyncDraftFromExternal) {
      _lastSyncedValue = widget.syncedValue;
      if (widget.controller.text != widget.syncedValue) {
        widget.controller.text = widget.syncedValue;
      }
    } else if (widget.controller.text == widget.syncedValue) {
      _lastSyncedValue = widget.syncedValue;
      clearDraftDirty();
    }
  }

  @override
  void onCommitDraft({required bool fromDeactivate}) {
    if (!widget.commitEnabled || !isDraftDirty) return;
    if (widget.onCommit(fromDeactivate: fromDeactivate)) {
      clearDraftDirty();
    }
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, markDraftDirty);
}
