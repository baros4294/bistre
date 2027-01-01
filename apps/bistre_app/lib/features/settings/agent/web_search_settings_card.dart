import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/controls/bistre_settings_section.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/settings_helpers.dart';
import '../shared/settings_rows.dart'
    show
        AutoCommitSettingsField,
        SettingsInputActionBar,
        kSettingsTrailingDropdownWidth,
        settingsDropdownOptions;

/// Keyless web search configuration section (`Off | Free | SearXNG | Custom`).
class WebSearchSettingsCard extends StatefulWidget {
  const WebSearchSettingsCard({super.key, required this.controller});

  final FolioController controller;

  @override
  State<WebSearchSettingsCard> createState() => _WebSearchSettingsCardState();
}

class _WebSearchSettingsCardState extends State<WebSearchSettingsCard> {
  final TextEditingController _urlCtrl = TextEditingController();
  final FocusNode _urlFocus = FocusNode();
  String _selectedMode = 'off';
  String _lastSyncedEndpoint = '';
  bool _urlInvalid = false;

  @override
  void initState() {
    super.initState();
    _syncFromController(widget.controller.webSearchEndpoint);
  }

  @override
  void didUpdateWidget(covariant WebSearchSettingsCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    final endpoint = widget.controller.webSearchEndpoint;
    if (endpoint != _lastSyncedEndpoint &&
        !_urlFocus.hasFocus &&
        !isImeComposing(_urlCtrl.value)) {
      _syncFromController(endpoint);
    }
  }

  @override
  void dispose() {
    disposeNotifiers([_urlCtrl, _urlFocus]);
    super.dispose();
  }

  static (String, String) _parse(String raw) {
    final ep = raw.trim();
    if (ep.isEmpty) return ('off', '');
    if (ep == 'auto' || ep == 'duckduckgo') return ('auto', '');
    if (ep.toLowerCase().startsWith('searxng:')) {
      return ('searxng', ep.substring('searxng:'.length).trim());
    }
    return ('custom', ep);
  }

  void _syncFromController(String raw) {
    _lastSyncedEndpoint = raw;
    final (mode, nextUrl) = _parse(raw);
    _selectedMode = mode;
    if (_urlCtrl.text != nextUrl) _urlCtrl.text = nextUrl;
  }

  Future<void> _persistEndpoint(String nextEndpoint) async {
    await widget.controller.assistantCatalogController.setWebSearchEndpoint(
      nextEndpoint,
    );
    if (mounted) _lastSyncedEndpoint = widget.controller.webSearchEndpoint;
  }

  bool _commitCurrentUrl({required bool fromDeactivate}) {
    if (_selectedMode != 'searxng' && _selectedMode != 'custom') return true;
    final clean = _urlCtrl.text.trim();
    if (clean.isNotEmpty && !isValidSettingsHttpUrl(clean)) {
      if (!fromDeactivate && mounted) setState(() => _urlInvalid = true);
      return false;
    }
    if (!fromDeactivate && _urlInvalid && mounted) {
      setState(() => _urlInvalid = false);
    }
    final nextEndpoint = _selectedMode == 'searxng' && clean.isNotEmpty
        ? 'searxng:$clean'
        : clean;
    if (nextEndpoint != widget.controller.webSearchEndpoint) {
      unawaited(_persistEndpoint(nextEndpoint));
    }
    return true;
  }

  void _onModeSelected(String next) {
    setState(() {
      _selectedMode = next;
      _urlInvalid = false;
    });
    if (next == 'off' || next == 'auto') {
      if (!isImeComposing(_urlCtrl.value)) _urlCtrl.clear();
      unawaited(
        widget.controller.assistantCatalogController.setWebSearchEndpoint(
          next == 'off' ? '' : 'auto',
        ),
      );
    } else {
      final clean = _urlCtrl.text.trim();
      if (clean.isNotEmpty && isValidSettingsHttpUrl(clean)) {
        unawaited(
          widget.controller.assistantCatalogController.setWebSearchEndpoint(
            next == 'searxng' ? 'searxng:$clean' : clean,
          ),
        );
      }
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _urlFocus.requestFocus();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    final showUrlInput =
        _selectedMode == 'searxng' || _selectedMode == 'custom';
    final reduceMotion = widget.controller.reduceMotionOverride;
    final syncedUrl = _parse(widget.controller.webSearchEndpoint).$2;

    return AutoCommitSettingsField(
      controller: _urlCtrl,
      focusNode: _urlFocus,
      syncedValue: syncedUrl,
      autoSync: !_urlInvalid,
      commitEnabled: showUrlInput,
      onCommit: _commitCurrentUrl,
      builder: (context, markDirty) => BistreSettingsSection(
        anchorKey: 'agent.web_search',
        children: [
          BistreSpacing.xy(BistreSpacing.s4, 12).pad(
            LabelControlLayout(
              clampedTrailing: true,
              label: bistreRow([
                const BistreIcon.accent(BistreUiIcon.globe),
                SettingsPageHeader(
                  title: l10n.t(L10nKey.settingsAgentWebSearch),
                  role: InkTextRole.titleMedium,
                ).flexible,
              ], spacing: 8),
              control: BistreDropdown<String>(
                key: const ValueKey('web_search_provider_dropdown'),
                semanticsLabel: l10n.t(L10nKey.settingsAgentWebSearch),
                minTriggerWidth: kSettingsTrailingDropdownWidth,
                expand: true,
                searchable: true,
                reduceMotionOverride: reduceMotion,
                selected: _selectedMode,
                restoreFocusOnlyIfUnclaimed: true,
                onSelected: _onModeSelected,
                options: settingsDropdownOptions(l10n, const [
                  ('off', L10nKey.settingsAppearanceOff),
                  ('auto', L10nKey.settingsAgentWebFree),
                  ('searxng', L10nKey.settingsAgentWebSearxng),
                  ('custom', L10nKey.settingsAgentWebCustom),
                ]),
              ),
            ),
          ),
          DisclosureReveal(
            open: showUrlInput,
            reduceMotionOverride: reduceMotion,
            childBuilder: (_) => BistreSpacing.xy(BistreSpacing.s4, 12).pad(
              SettingsInputActionBar(
                controller: _urlCtrl,
                focusNode: _urlFocus,
                placeholder: _selectedMode == 'searxng'
                    ? l10n.t(L10nKey.settingsAgentWebSearxngPlaceholder)
                    : l10n.t(L10nKey.providerFieldBaseUrl),
                errorText: _urlInvalid
                    ? l10n.t(L10nKey.settingsAgentInvalidUrl)
                    : null,
                actionLabel: l10n.t(L10nKey.threadSave),
                submitOnEnter: true,
                technical: true,
                onChanged: (_) {
                  markDirty();
                  if (_urlInvalid) setState(() => _urlInvalid = false);
                },
                onSubmit: () => _commitCurrentUrl(fromDeactivate: false),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
