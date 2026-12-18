import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import 'provider_presets.dart';
import 'provider_share_import.dart';

class ProviderListRow extends StatefulWidget {
  const ProviderListRow({
    super.key,
    required this.provider,
    required this.selected,
    required this.isActiveGlobal,
    required this.onTap,
    this.cardRow = false,
  });

  final EngineProvider provider;
  final bool selected;
  final bool isActiveGlobal;
  final VoidCallback onTap;
  final bool cardRow;

  @override
  State<ProviderListRow> createState() => _ProviderListRowState();
}

class _ProviderListRowState extends State<ProviderListRow> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final p = widget.provider;

    return RepaintBoundary(
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: PressFeedback(
          pressScale: kRowPressScale,
          hoverScale: 1,
          child: PressableArea(
            label: p.name,
            borderRadius: BistreRadius.card,
            onPressed: widget.onTap,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: widget.cardRow
                    ? (_hovered ? theme.hoverTint : null)
                    : widget.selected
                    ? theme.bgElevated
                    : (_hovered ? theme.hoverTint : null),
                borderRadius: widget.cardRow
                    ? BorderRadius.zero
                    : BistreRadius.card,
                border: !widget.cardRow && widget.selected
                    ? Border.all(color: theme.borderHairline)
                    : null,
                boxShadow: !widget.cardRow && widget.selected
                    ? theme.cardShadow
                    : null,
              ),
              child: Padding(
                padding: EdgeInsetsDirectional.symmetric(
                  horizontal: widget.cardRow ? BistreSpacing.s16 : 10,
                  vertical: widget.cardRow ? 12 : 9,
                ),
                child: Row(
                  children: [
                    LabIcon(
                      iconSlug: p.iconSlug,
                      customIconPath: p.customIconPath,
                      dialect: p.dialect,
                      providerName: p.name,
                      size: 18,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          InkText(
                            p.name,
                            role: widget.selected || widget.cardRow
                                ? InkTextRole.labelStrong
                                : InkTextRole.bodyCompact,
                            color: p.isEnabled
                                ? theme.inkPrimary
                                : theme.inkMuted,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          if (p.defaultModel.isNotEmpty)
                            InkText(
                              p.defaultModel,
                              role: InkTextRole.captionMeta,
                              color: theme.inkMuted,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    SizedBox.square(
                      dimension: 7,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: widget.isActiveGlobal
                              ? theme.accentWax
                              : (p.isReady
                                    ? theme.statusOk
                                    : theme.borderHairline),
                          shape: BoxShape.circle,
                        ),
                      ),
                    ),
                    if (widget.cardRow) ...[
                      const SizedBox(width: 8),
                      BistreIcon(
                        BistreUiIcon.chevronEnd,
                        size: 13,
                        color: theme.inkMuted,
                      ),
                    ],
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

class SelectableModelRow extends StatefulWidget {
  const SelectableModelRow({
    super.key,
    required this.model,
    required this.selected,
    required this.onTap,
    required this.onConfigure,
    required this.onHide,
  });

  final EngineProviderModel model;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback onConfigure;
  final VoidCallback onHide;

  @override
  State<SelectableModelRow> createState() => _SelectableModelRowState();
}

class _SelectableModelRowState extends State<SelectableModelRow> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return RepaintBoundary(
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: PressFeedback(
          pressScale: kRowPressScale,
          hoverScale: 1,
          child: PressableArea(
            label: widget.model.id,
            onPressed: widget.onTap,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: widget.selected || _hovered ? theme.hoverTint : null,
                borderRadius: BistreRadius.control,
              ),
              child: Padding(
                padding: const EdgeInsetsDirectional.symmetric(
                  horizontal: 10,
                  vertical: 6,
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: InkText(
                        widget.model.id,
                        role: InkTextRole.captionMeta,
                        color: widget.selected
                            ? theme.inkPrimary
                            : theme.inkSecondary,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (widget.selected) ...[
                      BistreIcon(
                        BistreUiIcon.check,
                        size: 13,
                        color: theme.accentBrass,
                      ),
                      const SizedBox(width: 4),
                    ],
                    BistreIconButton(
                      icon: BistreUiIcon.settings,
                      size: 12,
                      dimension: 24,
                      semanticsLabel: l10n.t(L10nKey.providerModelSettings),
                      onPressed: widget.onConfigure,
                    ),
                    BistreIconButton(
                      icon: BistreUiIcon.trash,
                      size: 12,
                      dimension: 24,
                      semanticsLabel: l10n.t(L10nKey.threadDelete),
                      onPressed: widget.onHide,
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

/// The empty state of the Providers page.
Widget buildProviderEmptyState(
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  required void Function(ProviderPreset tpl) onOpenCreate,
  required VoidCallback onOpenImport,
}) {
  return FolioSurface(
    tone: FolioTone.elevated,
    padding: const EdgeInsetsDirectional.all(BistreSpacing.s24),
    borderRadius: 14,
    boxShadow: theme.cardShadow,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        InkText(
          l10n.t(L10nKey.providerEmptyTitle),
          role: InkTextRole.titleMedium,
        ),
        const SizedBox(height: 6),
        InkText(
          l10n.t(L10nKey.providerEmptyBody),
          role: InkTextRole.bodyCompact,
          color: theme.inkSecondary,
        ),
        const SizedBox(height: BistreSpacing.s16),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            EngravedButton(
              label: l10n.t(L10nKey.providerAddButton),
              primary: true,
              leading: BistreIcon(
                BistreUiIcon.plus,
                size: 14,
                color: theme.onAccentWax,
              ),
              onPressed: () => onOpenCreate(kProviderPresets.first),
            ),
            EngravedButton(
              label: l10n.t(L10nKey.providerImportShareCode),
              leading: BistreIcon(
                BistreUiIcon.download,
                size: 13,
                color: theme.inkSecondary,
              ),
              onPressed: onOpenImport,
            ),
          ],
        ),
      ],
    ),
  );
}

/// The add-a-provider panel of the Providers page.
class ProviderCreatePanel extends StatefulWidget {
  const ProviderCreatePanel({
    super.key,
    required this.controller,
    required this.initialPreset,
    required this.onCreated,
    required this.onCancel,
  });

  final FolioController controller;
  final ProviderPreset? initialPreset;
  final ValueChanged<EngineProvider> onCreated;
  final VoidCallback onCancel;

  @override
  State<ProviderCreatePanel> createState() => _ProviderCreatePanelState();
}

class _ProviderCreatePanelState extends State<ProviderCreatePanel> {
  final TextEditingController _nameCtrl = TextEditingController();
  final TextEditingController _urlCtrl = TextEditingController();
  final TextEditingController _modelCtrl = TextEditingController();
  final TextEditingController _keyCtrl = TextEditingController();
  final FocusNode _nameFocus = FocusNode();
  final FocusNode _urlFocus = FocusNode();
  final FocusNode _modelFocus = FocusNode();
  final FocusNode _keyFocus = FocusNode();
  String _dialect = 'custom_openai';
  String _iconSlug = 'openai';
  bool _iconPickerOpen = false;

  @override
  void initState() {
    super.initState();
    _applyPreset(widget.initialPreset);
  }

  @override
  void didUpdateWidget(covariant ProviderCreatePanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialPreset != widget.initialPreset &&
        widget.initialPreset != null) {
      _applyPreset(widget.initialPreset);
    }
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _urlCtrl.dispose();
    _modelCtrl.dispose();
    _keyCtrl.dispose();
    _nameFocus.dispose();
    _urlFocus.dispose();
    _modelFocus.dispose();
    _keyFocus.dispose();
    super.dispose();
  }

  void _applyPreset(ProviderPreset? tpl) {
    _nameCtrl.text = tpl?.name ?? '';
    _dialect = tpl?.dialect ?? 'custom_openai';
    _urlCtrl.text =
        widget.controller.dialectDescriptor(_dialect)?.defaultBaseUrl ?? '';
    _modelCtrl.clear();
    _iconSlug = tpl?.iconSlug ?? 'server';
    _keyCtrl.clear();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkText(l10n.t(L10nKey.providerAddTitle), role: InkTextRole.titleLarge),
        const SizedBox(height: 4),
        InkText(
          l10n.t(L10nKey.providerAddSubtitle),
          role: InkTextRole.bodyCompact,
          color: theme.inkSecondary,
        ),
        const SizedBox(height: BistreSpacing.s16),
        VerticalFuzzyPicker<ProviderPreset>(
          items: kProviderPresets,
          maxHeight: 180,
          showSearch: false,
          labelOf: (tpl) => tpl.name,
          searchFieldsOf: (tpl) => <String>[
            tpl.name,
            tpl.dialect,
            tpl.iconSlug,
          ],
          leadingOf: (tpl, _) => LabIcon(iconSlug: tpl.iconSlug, size: 18),
          isSelected: (tpl) =>
              _iconSlug == tpl.iconSlug && _dialect == tpl.dialect,
          onSelected: (tpl) => setState(() => _applyPreset(tpl)),
        ),
        const SizedBox(height: BistreSpacing.s16),
        BistreSettingsSection(
          children: [
            BistreSettingRow(
              label: l10n.t(L10nKey.providerIconLabel),
              trailing: EngravedButton(
                label: l10n.t(L10nKey.providerIconChange),
                compact: true,
                leading: LabIcon(iconSlug: _iconSlug, size: 15),
                trailing: BistreIcon(
                  _iconPickerOpen
                      ? BistreUiIcon.chevronUp
                      : BistreUiIcon.chevronDown,
                  size: 12,
                  color: theme.inkMuted,
                ),
                onPressed: () =>
                    setState(() => _iconPickerOpen = !_iconPickerOpen),
              ),
              bottom: _iconPickerOpen
                  ? VerticalFuzzyPicker<LabIconEntry>(
                      searchFieldKey: const ValueKey<String>(
                        'provider_create_icon_search',
                      ),
                      items: LabIconCatalog.all,
                      maxHeight: 220,
                      searchPlaceholder: l10n.t(
                        L10nKey.settingsProvidersSearchIcons,
                      ),
                      labelOf: (e) => e.displayName,
                      searchFieldsOf: (e) => <String>[e.displayName, e.slug],
                      leadingOf: (e, _) => LabIcon(iconSlug: e.slug, size: 18),
                      isSelected: (e) => _iconSlug == e.slug,
                      onSelected: (e) => setState(() {
                        _iconSlug = e.slug;
                        _iconPickerOpen = false;
                      }),
                    )
                  : null,
            ),
            BistreSettingRow(
              label: l10n.t(L10nKey.providerFieldName),
              bottom: QuillInput(
                controller: _nameCtrl,
                focusNode: _nameFocus,
                placeholder: l10n.t(L10nKey.providerFieldNamePlaceholder),
                maxLines: 1,
                submitOnEnter: false,
                onSubmitted: () {},
              ),
            ),
            BistreSettingRow(
              label: l10n.t(L10nKey.settingsProviderApiFormat),
              trailing: BistreDropdown<String>(
                key: const ValueKey<String>('provider_add_format_dropdown'),
                semanticsLabel: l10n.t(L10nKey.settingsProviderApiFormat),
                selected: _dialect,
                onSelected: (v) => setState(() => _dialect = v),
                options: <BistreDropdownOption<String>>[
                  BistreDropdownOption<String>(
                    value: 'openai',
                    label: l10n.t(L10nKey.providerDialectOpenai),
                  ),
                  BistreDropdownOption<String>(
                    value: 'google_gemini',
                    label: l10n.t(L10nKey.providerDialectGemini),
                  ),
                  BistreDropdownOption<String>(
                    value: 'anthropic',
                    label: l10n.t(L10nKey.providerDialectAnthropic),
                  ),
                  BistreDropdownOption<String>(
                    value: 'custom_openai',
                    label: l10n.t(L10nKey.providerDialectCustom),
                  ),
                ],
              ),
            ),
            BistreSettingRow(
              label: l10n.t(L10nKey.providerFieldBaseUrl),
              bottom: QuillInput(
                controller: _urlCtrl,
                focusNode: _urlFocus,
                placeholder: l10n.t(L10nKey.placeholderServerUrl),
                maxLines: 1,
                submitOnEnter: false,
                onSubmitted: () {},
              ),
            ),
            BistreSettingRow(
              label: l10n.t(L10nKey.providerFieldModel),
              bottom: QuillInput(
                controller: _modelCtrl,
                focusNode: _modelFocus,
                placeholder: l10n.t(L10nKey.providerFieldModelPlaceholder),
                maxLines: 1,
                submitOnEnter: false,
                onSubmitted: () {},
              ),
            ),
            BistreSettingRow(
              label: l10n.t(L10nKey.providerFieldApiKey),
              description: l10n.t(L10nKey.providerVaultNote),
              bottom: QuillInput(
                controller: _keyCtrl,
                focusNode: _keyFocus,
                placeholder: l10n.t(L10nKey.providerFieldApiKeyPlaceholder),
                maxLines: 1,
                obscureText: true,
                submitOnEnter: false,
                onSubmitted: () {},
              ),
            ),
            Padding(
              padding: const EdgeInsetsDirectional.all(BistreSpacing.s16),
              child: Row(
                children: [
                  EngravedButton(
                    label: l10n.t(L10nKey.providerAddButton),
                    primary: true,
                    onPressed: () async {
                      final created = await ctrl.createProvider(
                        name: _nameCtrl.text,
                        dialect: _dialect,
                        baseUrl: _urlCtrl.text,
                        defaultModel: _modelCtrl.text,
                        iconSlug: _iconSlug,
                        apiKey: _keyCtrl.text,
                      );
                      if (created != null && mounted) {
                        widget.onCreated(created);
                      }
                    },
                  ),
                  const SizedBox(width: 10),
                  if (ctrl.providers.isNotEmpty)
                    EngravedButton(
                      label: l10n.t(L10nKey.threadCancel),
                      onPressed: widget.onCancel,
                    ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: BistreSpacing.s16),
        ProviderShareImportCard(controller: ctrl, onImported: widget.onCreated),
      ],
    );
  }
}

List<Widget> buildProviderFooterActions({
  required BistreThemeData theme,
  required BistreLocalizationController l10n,
  required FolioController ctrl,
  required EngineProvider provider,
  required bool shareWithKey,
  required ValueChanged<bool> onShareWithKeyChanged,
  required bool confirmDelete,
  required VoidCallback onSave,
  required VoidCallback onDeletePressed,
}) {
  return <Widget>[
    if (provider.hasApiKey)
      BistreSettingRow(
        label: l10n.t(L10nKey.providerShareWithKey),
        description: l10n.t(L10nKey.providerShareWithKeyHint),
        trailing: BistreSwitch(
          value: shareWithKey,
          semanticsLabel: l10n.t(L10nKey.providerShareWithKey),
          reduceMotionOverride: ctrl.reduceMotionOverride,
          onChanged: onShareWithKeyChanged,
        ),
      ),
    Padding(
      padding: const EdgeInsetsDirectional.all(BistreSpacing.s16),
      child: BistreActionBar(
        primary: EngravedButton(
          label: l10n.t(L10nKey.providerActionSaveConfig),
          primary: true,
          onPressed: onSave,
        ),
        secondary: [
          EngravedButton(
            label: l10n.t(L10nKey.providerShareConfig),
            leading: BistreIcon(
              BistreUiIcon.copy,
              size: 13,
              color: theme.inkSecondary,
            ),
            onPressed: () => unawaited(
              ctrl.copyProviderShareCode(
                provider,
                includeApiKey: shareWithKey && provider.hasApiKey,
              ),
            ),
          ),
          EngravedButton(
            label: confirmDelete
                ? l10n.t(L10nKey.providerDeleteConfirm)
                : l10n.t(L10nKey.providerDeleteButton),
            leading: BistreIcon(
              BistreUiIcon.trash,
              size: 13,
              color: theme.statusErr,
            ),
            onPressed: onDeletePressed,
          ),
        ],
      ),
    ),
  ];
}
