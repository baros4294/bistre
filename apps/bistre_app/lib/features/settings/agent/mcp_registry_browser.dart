import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/motion/folio_loading_shimmer.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/primitives/tap_target_expander.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/settings_ledger_widgets.dart' show SettingsRubricRow;
import '../shared/settings_rows.dart' show SettingsInputActionBar;

/// Search of the public MCP Registry inside the MCP servers card. Core leaves out servers
/// Bistre cannot run as listed; a server added here starts turned off.
class McpRegistryBrowser extends StatefulWidget {
  const McpRegistryBrowser({super.key, required this.controller});

  final FolioController controller;

  @override
  State<McpRegistryBrowser> createState() => _McpRegistryBrowserState();
}

class _McpRegistryBrowserState extends State<McpRegistryBrowser> {
  final TextEditingController _query = TextEditingController();
  final FocusNode _queryFocus = FocusNode();
  final List<EngineMcpRegistryEntry> _entries = [];
  String? _cursor;
  bool _loading = false, _failed = false;

  /// Bumped by each new search, so a slower earlier answer is dropped.
  int _search = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_load(more: false));
  }

  @override
  void dispose() {
    _query.dispose();
    _queryFocus.dispose();
    super.dispose();
  }

  Future<void> _load({required bool more}) async {
    final search = more ? _search : ++_search;
    setState(() {
      _loading = true;
      _failed = false;
    });
    final page = await widget.controller.mcpController.searchMcpRegistry(
      _query.text,
      cursor: more ? _cursor : null,
    );
    if (!mounted || search != _search) return;
    setState(() {
      _loading = false;
      _failed = page == null;
      if (!more) _entries.clear();
      if (page != null) {
        _entries.addAll(page.entries);
        _cursor = page.nextCursor;
      }
    });
  }

  bool _isAdded(EngineMcpServerConfig s) => widget.controller.mcpServers.any(
    (m) => s.transport == 'http'
        ? m.url == s.url
        : m.command == s.command && m.args.join(' ') == s.args.join(' '),
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final searchLabel = l10n.t(L10nKey.settingsAgentMcpRegistrySearch);
    return bistreColumn([
      SettingsInputActionBar(
        controller: _query,
        focusNode: _queryFocus,
        placeholder: searchLabel,
        semanticsLabel: searchLabel,
        actionLabel: l10n.t(L10nKey.settingsAgentMcpRegistryFind),
        compact: true,
        submitOnEnter: true,
        actionEnabled: !_loading,
        onSubmit: () => unawaited(_load(more: false)),
      ),
      const SizedBox(height: BistreSpacing.s4),
      InkText.caption(l10n.t(L10nKey.settingsAgentMcpRegistryHint)),
      const SizedBox(height: BistreSpacing.s8),
      if (_loading && _entries.isEmpty) ...[
        FolioLoadingShimmer(
          key: const Key('mcp_registry_loading_shimmer'),
          variant: FolioSkeletonVariant.listRows,
          reduceMotionOverride: widget.controller.reduceMotionOverride,
        ),
        const SizedBox(height: BistreSpacing.s8),
      ],
      if (_entries.isNotEmpty)
        ListenableBuilder(
          listenable: widget.controller.prefs,
          builder: (_, _) => bistreColumn([
            const FolioDivider(),
            for (var i = 0; i < _entries.length; i++) ...[
              if (i > 0) const FolioDivider(),
              _McpRegistryRow(
                entry: _entries[i],
                added: _isAdded(_entries[i].server),
                onAdd: () => unawaited(
                  widget.controller.addMcpServer(_entries[i].server),
                ),
              ),
            ],
            const FolioDivider(),
            const SizedBox(height: BistreSpacing.s8),
          ]),
        ),
      BistreLiveStatus.text(
        _failed
            ? l10n.t(L10nKey.settingsAgentMcpRegistryFailed)
            : !_loading && _entries.isEmpty
            ? l10n.t(L10nKey.settingsAgentMcpRegistryEmpty)
            : '',
        color: _failed ? theme.statusErr : theme.inkSecondary,
        debounce: _failed ? Duration.zero : BistreLiveStatus.defaultDebounce,
      ),
      if (_failed) ...[
        const SizedBox(height: BistreSpacing.s8),
        AdaptiveTapTarget(
          compact: true,
          child: EngravedButton(
            key: const Key('mcp_registry_retry_btn'),
            label: l10n.t(L10nKey.commonRetry),
            compact: true,
            onPressed: _loading
                ? null
                : () => unawaited(_load(more: _entries.isNotEmpty)),
          ),
        ).align(AlignmentDirectional.centerStart),
      ],
      if (_cursor != null && !_failed && _entries.isNotEmpty)
        AdaptiveTapTarget(
          compact: true,
          child: EngravedButton(
            label: l10n.t(L10nKey.settingsAgentMcpRegistryMore),
            compact: true,
            borderless: true,
            quiet: true,
            onPressed: _loading ? null : () => unawaited(_load(more: true)),
          ),
        ).align(AlignmentDirectional.centerStart),
    ]);
  }
}

class _McpRegistryRow extends StatelessWidget {
  const _McpRegistryRow({
    required this.entry,
    required this.added,
    required this.onAdd,
  });

  final EngineMcpRegistryEntry entry;
  final bool added;
  final VoidCallback onAdd;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final s = entry.server;
    // What will run or be reached, shown before it is added.
    final target = s.transport == 'http'
        ? s.url
        : <String>[s.command, ...s.args].join(' ');
    final railColor = added
        ? (theme.reducedEffects ? theme.borderControl : theme.statusOk)
        : theme.accentBrass.withValues(alpha: 0);
    return SettingsRubricRow(
      rubricColor: railColor,
      rubricInset: 6,
      padding: BistreSpacing.steb(
        12,
        BistreSpacing.s12,
        BistreSpacing.s4,
        BistreSpacing.s12,
      ),
      child: bistreRow(
        [
          bistreColumn(
            [
              InkText.label(s.name),
              if (entry.description.isNotEmpty)
                InkText.caption(
                  entry.description,
                  color: theme.inkSecondary,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              Directionality(
                textDirection: TextDirection.ltr,
                child: InkText(
                  target,
                  role: InkTextRole.codeBlock,
                  color: theme.inkMuted,
                  singleLine: true,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
            spacing: 2,
            start: true,
          ).exp,
          AdaptiveTapTarget(
            compact: true,
            child: EngravedButton(
              label: l10n.t(
                added
                    ? L10nKey.settingsAgentMcpRegistryAdded
                    : L10nKey.settingsAgentMcpRegistryAdd,
              ),
              compact: true,
              borderless: added,
              quiet: added,
              onPressed: added ? null : onAdd,
            ),
          ),
        ],
        spacing: BistreSpacing.s8,
        max: true,
      ),
    );
  }
}
