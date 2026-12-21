import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/controls/bistre_settings_section.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../shell/settings_helpers.dart';
import '../shell/settings_rows.dart'
    show SettingsInlineError, SettingsInputActionBar, settingsDropdownOptions;

/// Keyless web search configuration card (`Off | Free | SearXNG | Custom`).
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
  bool _urlInvalid = false;

  @override
  void initState() {
    super.initState();
    _syncFromController(widget.controller.webSearchEndpoint);
  }

  @override
  void didUpdateWidget(covariant WebSearchSettingsCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_urlFocus.hasFocus && !isImeComposing(_urlCtrl.value)) {
      _syncFromController(widget.controller.webSearchEndpoint);
    }
  }

  @override
  void dispose() {
    _urlCtrl.dispose();
    _urlFocus.dispose();
    super.dispose();
  }

  static String _modeOf(String raw) {
    final ep = raw.trim();
    if (ep.isEmpty) return 'off';
    if (ep == 'auto' || ep == 'duckduckgo') return 'auto';
    if (ep.toLowerCase().startsWith('searxng:')) return 'searxng';
    return 'custom';
  }

  static String _urlOf(String raw) {
    final ep = raw.trim();
    if (ep.isEmpty || ep == 'auto' || ep == 'duckduckgo') return '';
    if (ep.toLowerCase().startsWith('searxng:')) {
      return ep.substring('searxng:'.length).trim();
    }
    return ep;
  }

  void _syncFromController(String raw) {
    _selectedMode = _modeOf(raw);
    final nextUrl = _urlOf(raw);
    if (_urlCtrl.text != nextUrl) {
      _urlCtrl.text = nextUrl;
    }
  }

  Future<void> _saveCurrentUrl() async {
    final clean = _urlCtrl.text.trim();
    if (clean.isNotEmpty && !isValidSettingsHttpUrl(clean)) {
      setState(() => _urlInvalid = true);
      return;
    }
    if (_urlInvalid) setState(() => _urlInvalid = false);
    if (_selectedMode == 'searxng') {
      await widget.controller.setWebSearchEndpoint(
        clean.isEmpty ? '' : 'searxng:$clean',
      );
    } else if (_selectedMode == 'custom') {
      await widget.controller.setWebSearchEndpoint(clean);
    }
  }

  void _onModeSelected(String next) {
    setState(() {
      _selectedMode = next;
      _urlInvalid = false;
    });
    if (next == 'off') {
      if (!isImeComposing(_urlCtrl.value)) _urlCtrl.clear();
      unawaited(widget.controller.setWebSearchEndpoint(''));
    } else if (next == 'auto') {
      if (!isImeComposing(_urlCtrl.value)) _urlCtrl.clear();
      unawaited(widget.controller.setWebSearchEndpoint('auto'));
    } else {
      final clean = _urlCtrl.text.trim();
      if (clean.isNotEmpty && isValidSettingsHttpUrl(clean)) {
        final target = next == 'searxng' ? 'searxng:$clean' : clean;
        unawaited(widget.controller.setWebSearchEndpoint(target));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final showUrlInput =
        _selectedMode == 'searxng' || _selectedMode == 'custom';

    return BistreSettingAnchor(
      anchorKey: 'agent.web_search',
      borderRadius: BistreRadius.surface,
      child: FolioSurface(
        tone: FolioTone.elevated,
        padding: const EdgeInsetsDirectional.all(18),
        boxShadow: theme.cardShadow,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            LabelControlLayout(
              label: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  BistreIcon(
                    BistreUiIcon.globe,
                    size: 16,
                    color: theme.accentBrass,
                  ),
                  const SizedBox(width: 8),
                  Flexible(
                    child: SettingsPageHeader(
                      title: l10n.t(L10nKey.settingsAgentWebSearch),
                      role: InkTextRole.titleMedium,
                    ),
                  ),
                ],
              ),
              control: BistreDropdown<String>(
                key: const ValueKey<String>('web_search_provider_dropdown'),
                semanticsLabel: l10n.t(L10nKey.settingsAgentWebSearch),
                selected: _selectedMode,
                onSelected: _onModeSelected,
                options: settingsDropdownOptions<String>(
                  l10n,
                  const <(String, L10nKey)>[
                    ('off', L10nKey.settingsAppearanceOff),
                    ('auto', L10nKey.settingsAgentWebFree),
                    ('searxng', L10nKey.settingsAgentWebSearxng),
                    ('custom', L10nKey.settingsAgentWebCustom),
                  ],
                ),
              ),
            ),
            if (showUrlInput) ...[
              const SizedBox(height: 10),
              SettingsInputActionBar(
                controller: _urlCtrl,
                focusNode: _urlFocus,
                placeholder: _selectedMode == 'searxng'
                    ? l10n.t(L10nKey.settingsAgentWebSearxngPlaceholder)
                    : l10n.t(L10nKey.providerFieldBaseUrl),
                actionLabel: l10n.t(L10nKey.threadSave),
                submitOnEnter: true,
                onChanged: (_) {
                  if (_urlInvalid) setState(() => _urlInvalid = false);
                },
                onSubmit: () => unawaited(_saveCurrentUrl()),
              ),
              if (_urlInvalid)
                SettingsInlineError(
                  message: l10n.t(L10nKey.settingsAgentInvalidUrl),
                ),
            ],
          ],
        ),
      ),
    );
  }
}
