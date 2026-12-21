import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../shell/settings_helpers.dart';
import '../shell/settings_rows.dart';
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
  required void Function(EngineProviderPreset? tpl) onOpenCreate,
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
    onPressed: () => onOpenCreate(ctrl.gateway.providerPresets().firstOrNull),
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
        SettingsSearchField(
          fieldKey: const ValueKey<String>('providers_sidebar_search'),
          controller: searchCtrl,
          focusNode: searchFocus,
          placeholder: l10n.t(L10nKey.settingsProvidersSearchProviders),
          onChanged: onSearchChanged,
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
          ),
        )
      else if (shown.isNotEmpty)
        ...buildSettingsEntityList<EngineProvider>(
          shown,
          phone: phone,
          itemBuilder: (p, cardRow) => ProviderListRow(
            provider: p,
            selected:
                !cardRow &&
                !creating &&
                subpage != 'import' &&
                selectedId == p.id,
            isActiveGlobal: activeId == p.id && p.isReady,
            cardRow: cardRow,
            onTap: () => onSelectProvider(p),
          ),
        ),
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
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final rowH = 40.0 * textScaleOf(context);
    final listH = math.min(168.0, math.max(rowH, models.length * rowH));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 10),
        QuillInput(
          controller: filterCtrl,
          focusNode: filterFocus,
          placeholder: l10n.t(L10nKey.settingsProviderFilterModels),
          semanticsLabel: l10n.t(L10nKey.settingsProviderFilterModels),
          maxLines: 1,
          submitOnEnter: false,
          onSubmitted: () {},
          onChanged: onFilterChanged,
        ),
        const SizedBox(height: 8),
        SizedBox(
          height: listH,
          child: ScrollEdgeFade(
            fadeColor: theme.bgElevated,
            child: ListView.builder(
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
    this.errorText,
    this.hasError = false,
    this.onChanged,
  });

  final String label;
  final TextEditingController ctrl;
  final FocusNode focus;
  final String placeholder;
  final String? errorText;
  final bool hasError;
  final ValueChanged<String>? onChanged;

  @override
  Widget build(BuildContext context) {
    final err = errorText;
    final invalid = hasError || (err != null && err.isNotEmpty);
    return BistreSettingRow(
      label: label,
      trailing: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: textScaledWidth(context, 148)),
        child: QuillInput(
          controller: ctrl,
          focusNode: focus,
          placeholder: placeholder,
          semanticsLabel: label,
          maxLines: 1,
          compact: true,
          submitOnEnter: false,
          hasError: invalid,
          onChanged: onChanged,
          onSubmitted: () {},
        ),
      ),
      bottomSpacing: 0,
      bottom: err != null && err.isNotEmpty
          ? SettingsInlineError(message: err)
          : null,
    );
  }
}

/// "Add from a share code" in Add provider: paste a code copied on another device; core reads
/// it and adds a new provider. Codes carrying an API key show an explicit warning and require
/// confirmation before importing (`2F D4-06`).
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
  bool _confirmKeyImport = false;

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
    setState(() {
      _failed = false;
      _confirmKeyImport = false;
    });
  }

  Future<void> _import() async {
    if (_code.text.trim().isEmpty) return;
    if (shareCodeIncludesApiKey(_code.text) && !_confirmKeyImport) {
      setState(() {
        _failed = false;
        _confirmKeyImport = true;
      });
      return;
    }
    final created = await widget.controller.importProviderShareCode(_code.text);
    if (!mounted) return;
    if (created == null) {
      setState(() {
        _failed = true;
        _confirmKeyImport = false;
      });
      return;
    }
    _code.clear();
    setState(() {
      _failed = false;
      _confirmKeyImport = false;
    });
    widget.onImported(created);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    final hasKey = shareCodeIncludesApiKey(_code.text);
    return BistreSettingsSection(
      title: l10n.t(L10nKey.providerImportTitle),
      children: [
        Padding(
          padding: const EdgeInsetsDirectional.all(BistreSpacing.s16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SettingsInputActionBar(
                controller: _code,
                focusNode: _focus,
                placeholder: l10n.t(L10nKey.providerImportPlaceholder),
                semanticsLabel: l10n.t(L10nKey.providerImportTitle),
                actionLabel: l10n.t(
                  _confirmKeyImport
                      ? L10nKey.providerImportConfirmKey
                      : L10nKey.providerImportAction,
                ),
                primaryAction: true,
                submitOnEnter: true,
                responsive: true,
                onChanged: (_) => setState(() {
                  _failed = false;
                  _confirmKeyImport = false;
                }),
                onSubmit: () => unawaited(_import()),
                extraActions: [
                  EngravedButton(
                    label: l10n.t(L10nKey.shellSelectionPaste),
                    compact: true,
                    onPressed: () => unawaited(_pasteFromClipboard()),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              if (hasKey)
                SettingsNoticeBox(
                  message: l10n.t(L10nKey.providerImportKeyWarning),
                )
              else
                InkText(
                  l10n.t(L10nKey.providerImportSecurityNote),
                  role: InkTextRole.captionMeta,
                ),
              if (_failed)
                SettingsInlineError(
                  message: l10n.t(L10nKey.providerImportInvalid),
                ),
            ],
          ),
        ),
      ],
    );
  }
}
