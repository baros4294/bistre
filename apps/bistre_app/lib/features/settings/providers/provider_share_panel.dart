import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/settings_helpers.dart';
import '../shared/settings_rows.dart';

/// Drill-down subpage for importing a provider from an `ai-provider:v1:` share code.
class ProviderShareImportSubpage extends StatefulWidget {
  const ProviderShareImportSubpage({
    super.key,
    required this.controller,
    required this.onBack,
    required this.onImported,
  });

  final FolioController controller;
  final VoidCallback onBack;
  final ValueChanged<EngineProvider> onImported;

  @override
  State<ProviderShareImportSubpage> createState() =>
      _ProviderShareImportSubpageState();
}

class _ProviderShareImportSubpageState
    extends State<ProviderShareImportSubpage> {
  final TextEditingController _code = TextEditingController();
  final FocusNode _focus = FocusNode();
  bool _failed = false, _confirmKeyImport = false, _importing = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focus.requestFocus();
    });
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
    _code.setTextCollapsed(pasted);
    setState(() {
      _failed = false;
      _confirmKeyImport = false;
    });
  }

  Future<void> _import() async {
    if (_importing || _code.text.trim().isEmpty) return;
    if (shareCodeIncludesApiKey(_code.text) && !_confirmKeyImport) {
      setState(() {
        _failed = false;
        _confirmKeyImport = true;
      });
      return;
    }
    setState(() {
      _importing = true;
      _failed = false;
    });
    final created = await widget.controller.providerCatalogController
        .importProviderShareCode(_code.text);
    if (!mounted) return;
    if (created == null) {
      setState(() {
        _importing = false;
        _failed = true;
        _confirmKeyImport = false;
      });
      return;
    }
    _code.clear();
    setState(() {
      _importing = false;
      _failed = false;
      _confirmKeyImport = false;
    });
    widget.onImported(created);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    final hasKey = shareCodeIncludesApiKey(_code.text);
    return bistreColumn([
      SettingsSubpageHeader(
        onBack: widget.onBack,
        backLabel: l10n.t(L10nKey.settingsTabProviders),
        title: l10n.t(L10nKey.providerImportTitle),
      ),
      BistreSettingsSection(
        title: l10n.t(L10nKey.providerImportTitle),
        children: [
          const EdgeInsetsDirectional.all(BistreSpacing.s16).pad(
            bistreColumn([
              SettingsInputActionBar(
                controller: _code,
                focusNode: _focus,
                placeholder: l10n.t(L10nKey.providerImportPlaceholder),
                semanticsLabel: l10n.t(L10nKey.providerImportTitle),
                errorText: _failed
                    ? l10n.t(L10nKey.providerImportInvalid)
                    : null,
                actionLabel: l10n.t(
                  _confirmKeyImport
                      ? L10nKey.providerImportConfirmKey
                      : L10nKey.providerImportAction,
                ),
                primaryAction: true,
                submitOnEnter: true,
                actionEnabled: !_importing,
                responsive: true,
                technical: true,
                onChanged: (_) => setState(() {
                  _failed = false;
                  _confirmKeyImport = false;
                }),
                onSubmit: () => unawaited(_import()),
                extraActions: [
                  EngravedButton(
                    key: const ValueKey('provider_import_paste'),
                    label: l10n.t(L10nKey.shellSelectionPaste),
                    compact: true,
                    onPressed: _importing
                        ? null
                        : () => unawaited(_pasteFromClipboard()),
                  ),
                ],
              ),
              const SizedBox(height: BistreSpacing.s8),
              if (hasKey)
                SettingsNoticeBox(
                  key: const ValueKey('provider_import_key_warning'),
                  message: l10n.t(L10nKey.providerImportKeyWarning),
                )
              else
                InkText.caption(l10n.t(L10nKey.providerImportSecurityNote)),
            ]),
          ),
        ],
      ),
    ], spacing: BistreSpacing.s16);
  }
}

/// Share-code export section inside [ProviderDetailPanel] with explicit API-key opt-in.
class ProviderShareExportSection extends StatefulWidget {
  const ProviderShareExportSection({
    super.key,
    required this.controller,
    required this.provider,
  });

  final FolioController controller;
  final EngineProvider provider;

  @override
  State<ProviderShareExportSection> createState() =>
      _ProviderShareExportSectionState();
}

class _ProviderShareExportSectionState
    extends State<ProviderShareExportSection> {
  bool _includeApiKey = false, _exporting = false;

  @override
  void didUpdateWidget(covariant ProviderShareExportSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.provider.id != widget.provider.id) {
      _includeApiKey = false;
      _exporting = false;
    }
  }

  Future<void> _copyShareCode() async {
    if (_exporting) return;
    setState(() => _exporting = true);
    try {
      final code = await widget.controller.gateway.exportProviderShareCode(
        providerId: widget.provider.id,
        includeApiKey: _includeApiKey,
      );
      if (!mounted) return;
      await Clipboard.setData(ClipboardData(text: code));
      if (!mounted) return;
      widget.controller.showToast(L10nKey.toastCopied);
    } catch (e) {
      widget.controller.fail(e);
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    final hasKey = widget.provider.hasApiKey;
    return BistreSettingsSection(
      title: l10n.t(L10nKey.providerShareConfig),
      children: [
        if (hasKey)
          settingsToggleRow(
            anchorKey: 'providers.share_include_key',
            label: l10n.t(L10nKey.providerShareWithKey),
            value: _includeApiKey,
            reduceMotionOverride: widget.controller.reduceMotionOverride,
            onChanged: (v) => setState(() => _includeApiKey = v),
          ),
        const EdgeInsetsDirectional.all(BistreSpacing.s16).pad(
          bistreColumn([
            if (_includeApiKey && hasKey)
              SettingsNoticeBox(
                key: const ValueKey('provider_export_key_warning'),
                message: l10n.t(L10nKey.providerShareKeyWarning),
              )
            else
              InkText.caption(l10n.t(L10nKey.providerShareStripNote)),
            const SizedBox(height: BistreSpacing.s12),
            EngravedButton(
              key: const ValueKey('provider_export_share_button'),
              label: l10n.t(L10nKey.providerShareConfig),
              icon: BistreUiIcon.copy,
              iconSize: 13,
              compact: true,
              onPressed: _exporting ? null : () => unawaited(_copyShareCode()),
            ).align(AlignmentDirectional.centerStart),
          ]),
        ),
      ],
    );
  }
}
