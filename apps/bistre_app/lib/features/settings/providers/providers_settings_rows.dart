import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../shell/settings_helpers.dart';
import '../shell/settings_rows.dart';
import 'provider_presets.dart';
import 'provider_share_import.dart';

class ProviderListRow extends StatelessWidget {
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
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final p = provider;
    return SettingsEntityTile(
      label: p.name,
      subtitle: p.defaultModel,
      muted: !p.isEnabled,
      selected: selected,
      cardRow: cardRow,
      onTap: onTap,
      leading: LabIcon(
        iconSlug: p.iconSlug,
        customIconPath: p.customIconPath,
        dialect: p.dialect,
        providerName: p.name,
        size: 18,
      ),
      trailing: SizedBox.square(
        dimension: 7,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: isActiveGlobal
                ? theme.accentWax
                : (p.isReady ? theme.statusOk : theme.borderHairline),
            shape: BoxShape.circle,
          ),
        ),
      ),
    );
  }
}

class SelectableModelRow extends StatelessWidget {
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
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return BistreActionRow(
      selected: selected,
      repaintBoundary: true,
      builder: (_, hovered, hasFocusWithin) => DecoratedBox(
        decoration: BoxDecoration(
          color: selected || hovered ? theme.hoverTint : null,
          borderRadius: BistreRadius.control,
          border: hasFocusWithin
              ? Border.all(color: theme.accentBrass, width: 1.5)
              : null,
        ),
        child: Padding(
          padding: const EdgeInsetsDirectional.symmetric(
            horizontal: 10,
            vertical: 6,
          ),
          child: Row(
            children: [
              Expanded(
                child: BistreInteractive(
                  semanticsLabel: model.id,
                  selected: selected,
                  onTap: onTap,
                  builder: (_, _, _) => Row(
                    children: [
                      Expanded(
                        child: InkText(
                          model.id,
                          role: InkTextRole.captionMeta,
                          color: selected
                              ? theme.inkPrimary
                              : theme.inkSecondary,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      if (selected) ...[
                        BistreIcon(
                          BistreUiIcon.check,
                          size: 13,
                          color: theme.accentBrass,
                        ),
                        const SizedBox(width: 4),
                      ],
                    ],
                  ),
                ),
              ),
              BistreIconButton(
                icon: BistreUiIcon.settings,
                size: 12,
                dimension: 28,
                semanticsLabel: l10n.t(L10nKey.providerModelSettings),
                onPressed: onConfigure,
              ),
              const SizedBox(width: 4),
              BistreIconButton(
                icon: BistreUiIcon.trash,
                size: 12,
                dimension: 28,
                semanticsLabel: l10n.t(L10nKey.settingsProviderRemoveModel),
                onPressed: onHide,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Shared icon selector row for both creating and editing providers.
class ProviderIconRow extends StatelessWidget {
  const ProviderIconRow({
    super.key,
    required this.searchFieldKey,
    required this.iconSlug,
    required this.open,
    required this.onToggle,
    required this.onSelected,
    this.customIconPath = '',
    this.dialect = '',
    this.providerName = '',
    this.maxHeight = 220,
    this.onUploadCustom,
    this.onClearCustom,
  });

  final Key searchFieldKey;
  final String iconSlug;
  final String customIconPath;
  final String dialect;
  final String providerName;
  final bool open;
  final double maxHeight;
  final VoidCallback onToggle;
  final ValueChanged<LabIconEntry> onSelected;
  final VoidCallback? onUploadCustom;
  final VoidCallback? onClearCustom;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final picker = VerticalFuzzyPicker<LabIconEntry>(
      searchFieldKey: searchFieldKey,
      items: LabIconCatalog.all,
      maxHeight: maxHeight,
      searchPlaceholder: l10n.t(L10nKey.settingsProvidersSearchIcons),
      labelOf: (e) => e.displayName,
      searchFieldsOf: (e) => <String>[e.displayName, e.slug],
      leadingOf: (e, _) => LabIcon(iconSlug: e.slug, size: 18),
      isSelected: (e) => customIconPath.isEmpty && iconSlug == e.slug,
      onSelected: onSelected,
    );
    return BistreSettingRow(
      label: l10n.t(L10nKey.providerIconLabel),
      trailing: EngravedButton(
        label: l10n.t(L10nKey.providerIconChange),
        compact: true,
        leading: LabIcon(
          iconSlug: iconSlug,
          customIconPath: customIconPath,
          dialect: dialect,
          providerName: providerName,
          size: 15,
        ),
        trailing: BistreIcon(
          open ? BistreUiIcon.chevronUp : BistreUiIcon.chevronDown,
          size: 12,
          color: theme.inkMuted,
        ),
        onPressed: onToggle,
      ),
      bottom: !open
          ? null
          : onUploadCustom == null
          ? picker
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    EngravedButton(
                      label: l10n.t(L10nKey.providerIconCustomUpload),
                      compact: true,
                      onPressed: onUploadCustom,
                    ),
                    if (customIconPath.isNotEmpty && onClearCustom != null)
                      EngravedButton(
                        label: l10n.t(L10nKey.providerIconClearCustom),
                        compact: true,
                        onPressed: onClearCustom,
                      ),
                  ],
                ),
                const SizedBox(height: BistreSpacing.s8),
                picker,
              ],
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
    disposeNotifiers(<ChangeNotifier>[
      _nameCtrl,
      _urlCtrl,
      _modelCtrl,
      _keyCtrl,
      _nameFocus,
      _urlFocus,
      _modelFocus,
      _keyFocus,
    ]);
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
            ProviderIconRow(
              searchFieldKey: const ValueKey<String>(
                'provider_create_icon_search',
              ),
              iconSlug: _iconSlug,
              open: _iconPickerOpen,
              onToggle: () =>
                  setState(() => _iconPickerOpen = !_iconPickerOpen),
              onSelected: (e) => setState(() {
                _iconSlug = e.slug;
                _iconPickerOpen = false;
              }),
            ),
            SettingsInputRow(
              label: l10n.t(L10nKey.providerFieldName),
              controller: _nameCtrl,
              focusNode: _nameFocus,
              placeholder: l10n.t(L10nKey.providerFieldNamePlaceholder),
            ),
            SettingsDropdownRow<String>(
              dropdownKey: const ValueKey<String>(
                'provider_add_format_dropdown',
              ),
              label: l10n.t(L10nKey.settingsProviderApiFormat),
              selected: _dialect,
              onSelected: (v) => setState(() => _dialect = v),
              options: settingsDropdownOptions<String>(
                l10n,
                const <(String, L10nKey)>[
                  ('openai', L10nKey.providerDialectOpenai),
                  ('google_gemini', L10nKey.providerDialectGemini),
                  ('anthropic', L10nKey.providerDialectAnthropic),
                  ('custom_openai', L10nKey.providerDialectCustom),
                ],
              ),
            ),
            SettingsInputRow(
              label: l10n.t(L10nKey.providerFieldBaseUrl),
              controller: _urlCtrl,
              focusNode: _urlFocus,
              placeholder: l10n.t(L10nKey.placeholderServerUrl),
            ),
            SettingsInputRow(
              label: l10n.t(L10nKey.providerFieldModel),
              controller: _modelCtrl,
              focusNode: _modelFocus,
              placeholder: l10n.t(L10nKey.providerFieldModelPlaceholder),
            ),
            SettingsInputRow(
              label: l10n.t(L10nKey.providerFieldApiKey),
              description: l10n.t(L10nKey.providerVaultNote),
              controller: _keyCtrl,
              focusNode: _keyFocus,
              placeholder: l10n.t(L10nKey.providerFieldApiKeyPlaceholder),
              obscureText: true,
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
      SettingsToggleRow(
        label: l10n.t(L10nKey.providerShareWithKey),
        description: l10n.t(L10nKey.providerShareWithKeyHint),
        value: shareWithKey,
        reduceMotionOverride: ctrl.reduceMotionOverride,
        onChanged: onShareWithKeyChanged,
        bottom: shareWithKey
            ? SettingsNoticeBox(
                message: l10n.t(L10nKey.providerShareKeyWarning),
              )
            : InkText(
                l10n.t(L10nKey.providerShareStripNote),
                role: InkTextRole.captionMeta,
                color: theme.inkMuted,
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
