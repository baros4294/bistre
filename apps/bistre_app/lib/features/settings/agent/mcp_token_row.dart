import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/primitives/tap_target_expander.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/settings_layout_surface.dart'
    show SettingsStatusIndicator, SettingsStatusTone;
import '../shared/settings_rows.dart'
    show kSettingsTrailingDropdownWidth, settingsClampedTrailingWidth;

/// An HTTP MCP server's token: whether one is saved, and a field to add, change, or remove
/// it. The token goes to the vault and is never shown again.
class McpTokenRow extends StatefulWidget {
  const McpTokenRow({
    super.key,
    required this.controller,
    required this.serverId,
    this.authMode = 'bearer',
    this.onAuthModeChanged,
  });

  final FolioController controller;
  final String serverId, authMode;
  final ValueChanged<String>? onAuthModeChanged;

  @override
  State<McpTokenRow> createState() => _McpTokenRowState();
}

class _McpTokenRowState extends State<McpTokenRow> {
  final TextEditingController _field = TextEditingController();
  final FocusNode _focus = FocusNode();
  bool _saved = false, _editing = false;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void didUpdateWidget(covariant McpTokenRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.serverId != widget.serverId) {
      _field.clear();
      _editing = false;
      _saved = false;
      unawaited(_load());
    }
  }

  @override
  void dispose() {
    _field.dispose();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final serverId = widget.serverId;
    final saved = await widget.controller.mcpController.hasMcpToken(serverId);
    if (mounted && widget.serverId == serverId) {
      setState(() => _saved = saved);
    }
  }

  Future<void> _save(String token) async {
    final serverId = widget.serverId;
    final ok = await widget.controller.setMcpToken(serverId, token);
    if (!mounted || !ok || widget.serverId != serverId) return;
    _field.clear();
    setState(() {
      _saved = token.trim().isNotEmpty;
      _editing = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    final isOauth = widget.authMode == 'oauth';
    final onModeChanged = widget.onAuthModeChanged;
    final reduceMotion = widget.controller.reduceMotionOverride;

    return bistreColumn([
      LabelControlLayout(
        gap: 8,
        stackGap: 6,
        label: bistreWrap(
          [
            InkText.label(l10n.t(L10nKey.settingsAgentMcpToken)),
            if (_saved)
              SettingsStatusIndicator(
                label: l10n.t(L10nKey.settingsAgentMcpTokenSaved),
              )
            else if (isOauth)
              SettingsStatusIndicator(
                label: l10n.t(L10nKey.settingsAgentMcpOauthUnset),
                tone: SettingsStatusTone.warn,
              ),
          ],
          spacing: 8,
          runSpacing: 4,
          center: true,
        ),
        control: bistreWrap(
          [
            if (!_editing)
              AdaptiveTapTarget(
                compact: true,
                child: EngravedButton(
                  label: l10n.t(
                    _saved
                        ? L10nKey.settingsAgentMcpTokenChange
                        : L10nKey.settingsAgentMcpTokenAdd,
                  ),
                  compact: true,
                  borderless: true,
                  quiet: true,
                  onPressed: () {
                    setState(() => _editing = true);
                    WidgetsBinding.instance.addPostFrameCallback((_) {
                      if (mounted) _focus.requestFocus();
                    });
                  },
                ),
              ),
            if (onModeChanged != null)
              SizedBox(
                width: settingsClampedTrailingWidth(context),
                child: Semantics(
                  tooltip: l10n.t(
                    isOauth
                        ? L10nKey.settingsAgentMcpAuthOauthHint
                        : L10nKey.settingsAgentMcpAuthBearerHint,
                  ),
                  child: BistreDropdown<String>(
                    key: ValueKey<String>('mcp_auth_mode_${widget.serverId}'),
                    semanticsLabel: l10n.t(L10nKey.settingsAgentMcpToken),
                    minTriggerWidth: kSettingsTrailingDropdownWidth,
                    selected: isOauth ? 'oauth' : 'bearer',
                    expand: true,
                    searchable: true,
                    reduceMotionOverride: reduceMotion,
                    onSelected: (next) {
                      if (next != widget.authMode) onModeChanged(next);
                    },
                    options: [
                      BistreDropdownOption(
                        value: 'bearer',
                        label: l10n.t(L10nKey.settingsAgentMcpAuthBearer),
                      ),
                      BistreDropdownOption(
                        value: 'oauth',
                        label: l10n.t(L10nKey.settingsAgentMcpAuthOauth),
                      ),
                    ],
                  ),
                ),
              ),
          ],
          spacing: 8,
          runSpacing: 6,
          center: true,
        ),
      ),
      DisclosureReveal(
        open: _editing,
        reduceMotionOverride: reduceMotion,
        childBuilder: (_) => BistreSpacing.only(t: 8).pad(
          bistreColumn([
            InkText.caption(l10n.t(L10nKey.settingsAgentMcpTokenHint)),
            const SizedBox(height: 6),
            QuillInput(
              controller: _field,
              focusNode: _focus,
              placeholder: l10n.t(L10nKey.settingsAgentMcpTokenPlaceholder),
              semanticsLabel: l10n.t(L10nKey.settingsAgentMcpToken),
              maxLines: 1,
              obscureText: true,
              inset: true,
              textDirection: TextDirection.ltr,
              onSubmitted: () => unawaited(_save(_field.text)),
            ),
            const SizedBox(height: 8),
            bistreWrap([
              AdaptiveTapTarget(
                compact: true,
                child: EngravedButton(
                  label: l10n.t(L10nKey.threadSave),
                  primary: true,
                  compact: true,
                  onPressed: () => unawaited(_save(_field.text)),
                ),
              ),
              if (_saved)
                AdaptiveTapTarget(
                  compact: true,
                  child: BistreTwoPressConfirmButton.labeled(
                    key: ValueKey<String>(
                      'mcp_token_remove_${widget.serverId}',
                    ),
                    label: l10n.t(L10nKey.shellRemove),
                    confirmLabel: l10n.t(
                      L10nKey.settingsAgentMcpEnvRemoveConfirm,
                    ),
                    onConfirmed: () => unawaited(_save('')),
                  ),
                ),
              AdaptiveTapTarget(
                compact: true,
                child: EngravedButton(
                  label: l10n.t(L10nKey.threadCancel),
                  compact: true,
                  borderless: true,
                  quiet: true,
                  onPressed: () {
                    _field.clear();
                    setState(() => _editing = false);
                  },
                ),
              ),
            ], spacing: 6),
          ], max: true),
        ),
      ),
    ], max: true);
  }
}
