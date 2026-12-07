import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../design/bistre_controls.dart';
import '../../design/bistre_icons.dart';
import '../../design/bistre_theme.dart';
import '../../design/ink_primitives.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../shell/folio_controller.dart';

/// Keyless web search configuration card (`Off | Free (OSS) | SearXNG | Custom`).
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

  @override
  void initState() {
    super.initState();
    _syncFromController(widget.controller.webSearchEndpoint);
  }

  @override
  void didUpdateWidget(covariant WebSearchSettingsCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_urlFocus.hasFocus && !_urlCtrl.value.composing.isValid) {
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
    if (_selectedMode == 'searxng') {
      await widget.controller.setWebSearchEndpoint(
        clean.isEmpty ? '' : 'searxng:$clean',
      );
    } else if (_selectedMode == 'custom') {
      await widget.controller.setWebSearchEndpoint(clean);
    }
  }

  void _onModeSelected(String next) {
    setState(() => _selectedMode = next);
    if (next == 'off') {
      if (!_urlCtrl.value.composing.isValid) _urlCtrl.clear();
      unawaited(widget.controller.setWebSearchEndpoint(''));
    } else if (next == 'auto') {
      if (!_urlCtrl.value.composing.isValid) _urlCtrl.clear();
      unawaited(widget.controller.setWebSearchEndpoint('auto'));
    } else if (next == 'searxng') {
      final clean = _urlCtrl.text.trim();
      if (clean.isNotEmpty) {
        unawaited(widget.controller.setWebSearchEndpoint('searxng:$clean'));
      }
    } else {
      final clean = _urlCtrl.text.trim();
      if (clean.isNotEmpty) {
        unawaited(widget.controller.setWebSearchEndpoint(clean));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final showUrlInput =
        _selectedMode == 'searxng' || _selectedMode == 'custom';

    return FolioSurface(
      tone: FolioTone.elevated,
      padding: const EdgeInsetsDirectional.all(18),
      boxShadow: theme.cardShadow,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            runSpacing: 8,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  BistreIcon(
                    BistreUiIcon.globe,
                    size: 16,
                    color: theme.accentBrass,
                  ),
                  const SizedBox(width: 8),
                  Flexible(
                    child: InkText(
                      l10n.t(L10nKey.settingsAgentWebSearch),
                      role: InkTextRole.titleMedium,
                    ),
                  ),
                ],
              ),
              BistreSegmentedControl<String>(
                selected: _selectedMode,
                onSelected: _onModeSelected,
                options: <BistreSegmentedOption<String>>[
                  BistreSegmentedOption<String>(
                    value: 'off',
                    label: l10n.t(L10nKey.settingsAppearanceOff),
                  ),
                  BistreSegmentedOption<String>(
                    value: 'auto',
                    label: l10n.t(L10nKey.settingsAgentWebFreeOss),
                  ),
                  BistreSegmentedOption<String>(
                    value: 'searxng',
                    label: l10n.t(L10nKey.settingsAgentWebSearxng),
                  ),
                  BistreSegmentedOption<String>(
                    value: 'custom',
                    label: l10n.t(L10nKey.settingsAgentWebCustom),
                  ),
                ],
              ),
            ],
          ),
          if (showUrlInput) ...[
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: QuillInput(
                    controller: _urlCtrl,
                    focusNode: _urlFocus,
                    placeholder: _selectedMode == 'searxng'
                        ? l10n.t(L10nKey.settingsAgentWebSearxngPlaceholder)
                        : l10n.t(L10nKey.providerFieldBaseUrl),
                    maxLines: 1,
                    onSubmitted: () => unawaited(_saveCurrentUrl()),
                  ),
                ),
                const SizedBox(width: 10),
                EngravedButton(
                  label: l10n.t(L10nKey.threadSave),
                  compact: true,
                  onPressed: () => unawaited(_saveCurrentUrl()),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
