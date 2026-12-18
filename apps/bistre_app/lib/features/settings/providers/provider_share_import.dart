import 'dart:async';

import 'package:flutter/services.dart';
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

import 'provider_presets.dart';
import 'providers_settings_rows.dart';

/// Sidebar list of providers with search and "+ Add provider" / "Import" actions.
Widget buildProviderSidebarList({
  required BistreThemeData theme,
  required BistreLocalizationController l10n,
  required FolioController ctrl,
  required TextEditingController searchCtrl,
  required FocusNode searchFocus,
  required bool creating,
  required String subpage,
  required String? selectedId,
  required bool phone,
  required VoidCallback onSearchChanged,
  required void Function(ProviderPreset tpl) onOpenCreate,
  required VoidCallback onOpenImport,
  required ValueChanged<EngineProvider> onSelectProvider,
}) {
  final activeId = ctrl.activeProvider?.id;
  final showSearch = !phone || ctrl.providers.length > 3;
  final addBtn = EngravedButton(
    label: l10n.t(L10nKey.providerAddButton),
    primary: !creating && ctrl.providers.isEmpty,
    compact: phone,
    leading: BistreIcon(
      BistreUiIcon.plus,
      size: 14,
      color: (!creating && ctrl.providers.isEmpty)
          ? theme.onAccentWax
          : theme.accentBrass,
    ),
    onPressed: () => onOpenCreate(kProviderPresets.first),
  );
  final importBtn = EngravedButton(
    label: l10n.t(L10nKey.providerImportShareCode),
    compact: true,
    leading: BistreIcon(
      BistreUiIcon.download,
      size: 13,
      color: theme.inkSecondary,
    ),
    onPressed: onOpenImport,
  );
  final shown = fuzzyFilter<EngineProvider>(
    ctrl.providers,
    showSearch ? searchCtrl.text : '',
    (p) => <String>[p.name, p.defaultModel, p.dialect, p.baseUrl],
  );
  return Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      if (phone)
        BistreActionBar(secondary: [addBtn, importBtn])
      else ...[
        addBtn,
        const SizedBox(height: BistreSpacing.s8),
        importBtn,
      ],
      if (showSearch) ...[
        const SizedBox(height: BistreSpacing.s8),
        Row(
          children: [
            Expanded(
              child: QuillInput(
                key: const ValueKey<String>('providers_sidebar_search'),
                controller: searchCtrl,
                focusNode: searchFocus,
                placeholder: l10n.t(L10nKey.settingsProvidersSearchProviders),
                maxLines: 1,
                compact: true,
                submitOnEnter: false,
                onChanged: (_) => onSearchChanged(),
                onSubmitted: () {},
              ),
            ),
            if (searchCtrl.text.isNotEmpty) ...[
              const SizedBox(width: 4),
              BistreIconButton(
                icon: BistreUiIcon.close,
                size: 12,
                dimension: 28,
                semanticsLabel: l10n.t(L10nKey.settingsClearSearch),
                onPressed: () {
                  searchCtrl.clear();
                  onSearchChanged();
                },
              ),
            ],
          ],
        ),
      ],
      const SizedBox(height: BistreSpacing.s12),
      if (shown.isEmpty && ctrl.providers.isNotEmpty)
        Padding(
          padding: const EdgeInsetsDirectional.symmetric(
            horizontal: 8,
            vertical: 10,
          ),
          child: InkText(
            l10n.t(L10nKey.commonNoMatches),
            role: InkTextRole.captionMeta,
            color: theme.inkMuted,
          ),
        )
      else if (phone && shown.isNotEmpty)
        BistreSettingsSection(
          children: [
            for (final p in shown)
              ProviderListRow(
                provider: p,
                selected: false,
                isActiveGlobal: activeId == p.id && p.isReady,
                cardRow: true,
                onTap: () => onSelectProvider(p),
              ),
          ],
        )
      else
        for (final p in shown) ...[
          ProviderListRow(
            provider: p,
            selected: !creating && subpage != 'import' && selectedId == p.id,
            isActiveGlobal: activeId == p.id && p.isReady,
            onTap: () => onSelectProvider(p),
          ),
          const SizedBox(height: 4),
        ],
    ],
  );
}

/// Renders the filterable loaded-models section inside provider detail settings.
class ProviderModelsList extends StatelessWidget {
  const ProviderModelsList({
    super.key,
    required this.providerId,
    required this.selectedModelId,
    required this.models,
    required this.filterCtrl,
    required this.filterFocus,
    required this.onFilterChanged,
    required this.onSelectModel,
    required this.onConfigureModel,
    required this.onHideModel,
  });

  final String providerId, selectedModelId;
  final List<EngineProviderModel> models;
  final TextEditingController filterCtrl;
  final FocusNode filterFocus;
  final ValueChanged<String> onFilterChanged;
  final ValueChanged<String> onSelectModel;
  final ValueChanged<String> onConfigureModel;
  final ValueChanged<String> onHideModel;

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 10),
        QuillInput(
          controller: filterCtrl,
          focusNode: filterFocus,
          placeholder: l10n.t(L10nKey.settingsProviderFilterModels),
          maxLines: 1,
          submitOnEnter: false,
          onSubmitted: () {},
          onChanged: onFilterChanged,
        ),
        const SizedBox(height: 8),
        ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 168),
          child: ListView.builder(
            shrinkWrap: true,
            itemCount: models.length,
            itemBuilder: (_, index) {
              final m = models[index];
              return SelectableModelRow(
                model: m,
                selected: selectedModelId == m.id,
                onTap: () => onSelectModel(m.id),
                onConfigure: () => onConfigureModel(m.id),
                onHide: () => onHideModel(m.id),
              );
            },
          ),
        ),
      ],
    );
  }
}

class ProviderFieldRow extends StatelessWidget {
  const ProviderFieldRow({
    super.key,
    required this.label,
    required this.ctrl,
    required this.focus,
    required this.placeholder,
  });

  final String label;
  final TextEditingController ctrl;
  final FocusNode focus;
  final String placeholder;

  @override
  Widget build(BuildContext context) => BistreSettingRow(
    label: label,
    trailing: SizedBox(
      width: 140,
      child: QuillInput(
        controller: ctrl,
        focusNode: focus,
        placeholder: placeholder,
        maxLines: 1,
        compact: true,
        submitOnEnter: false,
        onSubmitted: () {},
      ),
    ),
  );
}

/// "Add from a share code" in Add provider: paste a code copied on another device; core reads
/// it and adds a new provider. A code core rejects says so under the field.
class ProviderShareImportCard extends StatefulWidget {
  const ProviderShareImportCard({
    super.key,
    required this.controller,
    required this.onImported,
    this.autofocus = false,
  });

  final FolioController controller;
  final ValueChanged<EngineProvider> onImported;
  final bool autofocus;

  @override
  State<ProviderShareImportCard> createState() =>
      _ProviderShareImportCardState();
}

class _ProviderShareImportCardState extends State<ProviderShareImportCard> {
  final TextEditingController _code = TextEditingController();
  final FocusNode _focus = FocusNode();
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    if (widget.autofocus) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _focus.requestFocus();
      });
    }
  }

  @override
  void dispose() {
    _code.dispose();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _pasteFromClipboard() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final pasted = data?.text?.trim() ?? '';
    if (!mounted || pasted.isEmpty) return;
    _code.value = TextEditingValue(
      text: pasted,
      selection: TextSelection.collapsed(offset: pasted.length),
    );
    if (_failed) setState(() => _failed = false);
  }

  Future<void> _import() async {
    if (_code.text.trim().isEmpty) return;
    final created = await widget.controller.importProviderShareCode(_code.text);
    if (!mounted) return;
    if (created == null) {
      setState(() => _failed = true);
      return;
    }
    _code.clear();
    setState(() => _failed = false);
    widget.onImported(created);
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return BistreSettingsSection(
      title: l10n.t(L10nKey.providerImportTitle),
      children: [
        Padding(
          padding: const EdgeInsetsDirectional.all(BistreSpacing.s16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              LayoutBuilder(
                builder: (context, constraints) {
                  final input = QuillInput(
                    controller: _code,
                    focusNode: _focus,
                    placeholder: l10n.t(L10nKey.providerImportPlaceholder),
                    semanticsLabel: l10n.t(L10nKey.providerImportTitle),
                    maxLines: 1,
                    onChanged: (_) {
                      if (_failed) setState(() => _failed = false);
                    },
                    onSubmitted: () => unawaited(_import()),
                  );
                  final pasteBtn = EngravedButton(
                    label: l10n.t(L10nKey.shellSelectionPaste),
                    compact: true,
                    onPressed: () => unawaited(_pasteFromClipboard()),
                  );
                  final importBtn = EngravedButton(
                    label: l10n.t(L10nKey.providerImportAction),
                    primary: true,
                    compact: true,
                    onPressed: () => unawaited(_import()),
                  );
                  if (constraints.maxWidth < BistreBreakpoints.compactPane) {
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        input,
                        const SizedBox(height: BistreSpacing.s8),
                        BistreActionBar(
                          primary: importBtn,
                          secondary: [pasteBtn],
                        ),
                      ],
                    );
                  }
                  return Row(
                    children: [
                      Expanded(child: input),
                      const SizedBox(width: 8),
                      pasteBtn,
                      const SizedBox(width: 8),
                      importBtn,
                    ],
                  );
                },
              ),
              if (_failed) ...[
                const SizedBox(height: 6),
                InkText(
                  l10n.t(L10nKey.providerImportInvalid),
                  role: InkTextRole.captionMeta,
                  color: theme.statusErr,
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}
