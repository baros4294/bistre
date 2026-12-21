import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

export 'settings_master_detail.dart'
    show SettingsOptionTile, buildSettingsEntityList;

/// Back button + title header shared by Settings sub-pages.
class SettingsSubpageHeader extends StatelessWidget {
  const SettingsSubpageHeader({
    super.key,
    required this.onBack,
    this.title,
    this.trailing,
    this.headingFocusNode,
  });

  final VoidCallback onBack;
  final String? title;
  final Widget? trailing;
  final FocusNode? headingFocusNode;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return Row(
      children: [
        EngravedButton(
          label: l10n.t(L10nKey.settingsBack),
          compact: true,
          leading: BistreIcon(
            BistreUiIcon.arrowBack,
            size: 13,
            color: theme.inkPrimary,
          ),
          onPressed: onBack,
        ),
        if (title case final heading?) ...[
          const SizedBox(width: 12),
          Expanded(
            child: SettingsPageHeader(
              title: heading,
              role: InkTextRole.titleMedium,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              focusNode: headingFocusNode,
            ),
          ),
        ],
        if (trailing case final extra?) extra,
      ],
    );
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
class SettingsToggleRow extends StatelessWidget {
  const SettingsToggleRow({
    super.key,
    required this.label,
    required this.value,
    required this.reduceMotionOverride,
    required this.onChanged,
    this.description,
    this.enabled = true,
    this.bottom,
    this.anchorKey,
  });

  final String label;
  final String? description;
  final bool value;
  final bool enabled;
  final bool reduceMotionOverride;
  final ValueChanged<bool> onChanged;
  final Widget? bottom;
  final String? anchorKey;

  @override
  Widget build(BuildContext context) => BistreSettingRow(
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
}

/// Standard Settings row pairing a label/description with a [BistreDropdown].
class SettingsDropdownRow<T> extends StatelessWidget {
  const SettingsDropdownRow({
    super.key,
    required this.label,
    required this.selected,
    required this.options,
    required this.onSelected,
    this.dropdownKey,
    this.description,
    this.bottom,
    this.anchorKey,
  });

  final String label;
  final String? description;
  final Key? dropdownKey;
  final T selected;
  final List<BistreDropdownOption<T>> options;
  final ValueChanged<T> onSelected;
  final Widget? bottom;
  final String? anchorKey;

  @override
  Widget build(BuildContext context) => BistreSettingRow(
    label: label,
    description: description,
    bottom: bottom,
    anchorKey: anchorKey,
    trailing: BistreDropdown<T>(
      key: dropdownKey,
      semanticsLabel: label,
      selected: selected,
      onSelected: onSelected,
      options: options,
    ),
  );
}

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
  });

  final String label;
  final TextEditingController controller;
  final FocusNode focusNode;
  final String placeholder;
  final Key? inputKey;
  final int maxLines;
  final bool obscureText;
  final ValueChanged<String>? onChanged;
  final VoidCallback onSubmitted;
  final String? errorText;
  final bool hasError;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkText(label, role: InkTextRole.captionMeta, color: theme.inkMuted),
        const SizedBox(height: 4),
        QuillInput(
          key: inputKey,
          controller: controller,
          focusNode: focusNode,
          placeholder: placeholder,
          semanticsLabel: label,
          maxLines: maxLines,
          obscureText: obscureText,
          errorText: errorText,
          hasError: hasError || (errorText != null && errorText!.isNotEmpty),
          onChanged: onChanged,
          onSubmitted: onSubmitted,
        ),
      ],
    );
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
    this.extraActions = const <Widget>[],
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final String placeholder;
  final String actionLabel;
  final VoidCallback onSubmit;
  final VoidCallback? onAction;
  final ValueChanged<String>? onChanged;
  final String? semanticsLabel;
  final String? errorText;
  final Widget? actionLeading;
  final bool primaryAction;
  final bool actionEnabled;
  final bool compact;
  final bool submitOnEnter;
  final bool responsive;
  final int narrowMaxLines;
  final List<Widget> extraActions;

  Widget _buildInput(int maxLines) => QuillInput(
    controller: controller,
    focusNode: focusNode,
    placeholder: placeholder,
    semanticsLabel: semanticsLabel ?? placeholder,
    errorText: errorText,
    maxLines: maxLines,
    compact: compact,
    submitOnEnter: submitOnEnter,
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
        : Row(
            crossAxisAlignment: hasError
                ? CrossAxisAlignment.start
                : CrossAxisAlignment.center,
            children: [
              Expanded(child: field),
              const SizedBox(width: BistreSpacing.s8),
              btn,
            ],
          );
    if (!narrow && extraActions.isEmpty) return top;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        top,
        SizedBox(height: narrow ? 10 : BistreSpacing.s8),
        if (narrow)
          extraActions.isEmpty
              ? Align(alignment: AlignmentDirectional.centerStart, child: btn)
              : BistreActionBar(primary: btn, secondary: extraActions)
        else
          Wrap(
            spacing: BistreSpacing.s8,
            runSpacing: BistreSpacing.s8,
            children: extraActions,
          ),
      ],
    );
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

/// Accessible live-region inline validation error for Settings inputs.
typedef SettingsInlineError = QuillInlineError;

/// Highlighted warning or error callout box shared by Settings views.
class SettingsNoticeBox extends StatelessWidget {
  const SettingsNoticeBox({
    super.key,
    this.message,
    this.child,
    this.isError = false,
  }) : assert(message != null || child != null);

  final String? message;
  final Widget? child;
  final bool isError;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final accent = isError ? theme.statusErr : theme.statusWarn;
    return Semantics(
      liveRegion: true,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: theme.bgSurface,
          borderRadius: BistreRadius.card,
          border: Border.all(
            color: accent.withValues(alpha: isError ? 0.45 : 0.55),
          ),
        ),
        child: Padding(
          padding: EdgeInsetsDirectional.all(isError ? 12 : 10),
          child:
              child ??
              InkText(message!, role: InkTextRole.captionMeta, color: accent),
        ),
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
    this.errorText,
    this.bottomExtra,
    this.onChanged,
    this.onSubmitted,
    this.anchorKey,
  });

  final String label;
  final String? description;
  final Widget? trailing;
  final TextEditingController controller;
  final FocusNode focusNode;
  final String placeholder;
  final int maxLines;
  final int minLines;
  final bool obscureText;
  final String? errorText;
  final Widget? bottomExtra;
  final ValueChanged<String>? onChanged;
  final VoidCallback? onSubmitted;
  final String? anchorKey;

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
      submitOnEnter: false,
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
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                input,
                const SizedBox(height: BistreSpacing.s8),
                bottomExtra!,
              ],
            ),
    );
  }
}

/// Compact single-line search [QuillInput] with an inline clear button when non-empty.
class SettingsSearchField extends StatelessWidget {
  const SettingsSearchField({
    super.key,
    this.fieldKey,
    required this.controller,
    required this.focusNode,
    required this.placeholder,
    required this.onChanged,
    this.onSubmitted,
  });

  final Key? fieldKey;
  final TextEditingController controller;
  final FocusNode focusNode;
  final String placeholder;
  final VoidCallback onChanged;
  final VoidCallback? onSubmitted;

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    return QuillInput(
      key: fieldKey,
      controller: controller,
      focusNode: focusNode,
      placeholder: placeholder,
      semanticsLabel: placeholder,
      maxLines: 1,
      compact: true,
      submitOnEnter: false,
      onChanged: (_) => onChanged(),
      onSubmitted: onSubmitted ?? () {},
      trailing: controller.text.isEmpty
          ? null
          : BistreIconButton(
              icon: BistreUiIcon.close,
              size: 12,
              dimension: 28,
              semanticsLabel: l10n.t(L10nKey.settingsClearSearch),
              onPressed: () {
                controller.clear();
                onChanged();
              },
            ),
    );
  }
}
