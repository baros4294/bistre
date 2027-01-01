import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_action_row.dart';
import '../../../design/controls/bistre_haptics.dart';
import '../../../design/controls/bistre_search_field.dart';
import '../../../design/controls/bistre_settings_section.dart';
import '../../../design/controls/bistre_two_press_confirm.dart';
import '../../../design/layout/content_direction.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';

/// Shared removable monospace row used by Workspace Folders and Allowed Shell Command Prefixes.
Widget buildAgentRemovableListRow(
  BistreThemeData t,
  BistreUiIcon icon,
  String title, {
  String? subtitle,
  required String removeLabel,
  required VoidCallback onRemove,
  String? copyLabel,
  String? copiedLabel,
  VoidCallback? onCopy,
  bool reduceMotionOverride = false,
  Key? rubricKey,
}) {
  final accentInk = BistreAccentOption.readableInk(
    t.accentBrass,
    <Color>[t.bgCanvas],
    t.inkPrimary,
    minRatio: t.reducedEffects ? 7.0 : 4.5,
  );
  return Padding(
    key: rubricKey,
    padding: BistreSpacing.steb(BistreSpacing.s4, 10, BistreSpacing.s4, 10),
    child: BistreActionRow(
      builder: (ctx, hovered, focused) => bistreRow([
        icon.glyph(13, accentInk),
        const SizedBox(width: 8),
        bistreColumn([
          for (final (s, r, c) in [
            (title, InkTextRole.codeBlock, t.inkPrimary),
            if (subtitle != null)
              (subtitle, InkTextRole.captionMeta, t.inkMuted),
          ])
            OwnDirection(
              text: s,
              child: InkText(s, role: r, color: c, singleLine: true),
            ),
        ], start: true).exp,
        bistreRow([
          if (onCopy != null && copyLabel != null)
            RestAccessibleActions(
              visible: hovered || focused || isTouchViewport(ctx),
              reduceMotionOverride: reduceMotionOverride,
              child: AdaptiveTapTarget(
                compact: true,
                child: BistreCopyIconButton(
                  size: 12,
                  dimension: 28,
                  semanticsLabel: copyLabel,
                  copiedSemanticsLabel: copiedLabel,
                  onCopy: onCopy,
                ),
              ),
            ),
          AdaptiveTapTarget(
            compact: true,
            child: bistreCloseButton(removeLabel, onRemove, size: 12),
          ),
        ], spacing: 4),
      ], max: true),
    ),
  );
}

typedef _AllowlistEntry = ({String workspace, String prefix});

List<_AllowlistEntry> _flattenAllowlist(Map<String, List<String>> raw) => [
  for (final e in raw.entries)
    for (final p in e.value) (workspace: e.key, prefix: p),
];

/// Settings ledger listing locally saved workspace-scoped shell command prefixes.
class ShellPrefixAllowlistCard extends StatefulWidget {
  const ShellPrefixAllowlistCard({super.key, required this.controller});

  final FolioController controller;

  @override
  State<ShellPrefixAllowlistCard> createState() =>
      _ShellPrefixAllowlistCardState();
}

class _ShellPrefixAllowlistCardState extends State<ShellPrefixAllowlistCard> {
  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _searchFocus = FocusNode();
  String _query = '';
  FuzzySearchIndex<_AllowlistEntry>? _index;
  int _indexSig = 0;

  @override
  void dispose() {
    _searchCtrl.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  List<_AllowlistEntry> _filter(List<_AllowlistEntry> entries) {
    if (_query.trim().isEmpty) return entries;
    final sig = Object.hashAll([
      for (final e in entries) Object.hash(e.workspace, e.prefix),
    ]);
    if (_index == null || _indexSig != sig) {
      _indexSig = sig;
      _index = FuzzySearchIndex<_AllowlistEntry>(
        entries,
        fieldsOf: (e) => <String>[e.prefix, e.workspace],
      );
    }
    return _index!.search(_query);
  }

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context),
        l = BistreLocalizations.of(context),
        c = widget.controller;
    final allEntries = _flattenAllowlist(
      c.threadWorkspaceController.shellPrefixAllowlist,
    );
    final filtered = _filter(allEntries);
    return BistreSettingsSection(
      anchorKey: 'agent.shell_allowlist',
      title: l.t(L10nKey.settingsAgentShellAllowlistTitle),
      children: [
        if (allEntries.length > 4)
          BistreSpacing.xy(BistreSpacing.s4, 10).pad(
            BistreSearchField(
              controller: _searchCtrl,
              focusNode: _searchFocus,
              inputKey: const Key('shell_allowlist_search_input'),
              placeholder: l.t(L10nKey.settingsAgentFilterFolders),
              semanticsLabel: l.t(L10nKey.settingsAgentShellAllowlistTitle),
              clearSemanticsLabel: l.t(L10nKey.settingsClearSearch),
              visibleCount: filtered.length,
              totalCount: allEntries.length,
              compact: true,
              counterOutside: true,
              onChanged: (v) => setState(() => _query = v),
              onClear: () {
                _searchCtrl.clear();
                setState(() => _query = '');
              },
            ),
          ),
        ..._buildBody(t, l, allEntries, filtered),
      ],
    );
  }

  List<Widget> _buildBody(
    BistreThemeData t,
    BistreLocalizationController l,
    List<_AllowlistEntry> allEntries,
    List<_AllowlistEntry> filtered,
  ) {
    if (allEntries.isEmpty) {
      return [
        BistreSpacing.xy(BistreSpacing.s4, 10).pad(
          FolioCarvedWell(
            radius: BistreRadius.control,
            fill: t.reducedEffects
                ? t.bgSurface
                : folioRecessedFill(t, host: t.bgElevated),
            borderColor: folioBorderColor(t),
            depth: 1.1,
            child: BistreSpacing.xy(12, 11).pad(
              bistreRow(
                [
                  BistreUiIcon.terminal.glyph(13, t.inkSecondary),
                  InkText.compact(
                    l.t(L10nKey.settingsAgentShellAllowlistEmpty),
                    color: t.inkSecondary,
                  ).exp,
                ],
                spacing: BistreSpacing.s8,
                max: true,
              ),
            ),
          ),
        ),
      ];
    }
    if (filtered.isEmpty) {
      return [
        BistreSpacing.xy(
          BistreSpacing.s4,
          12,
        ).pad(InkText.compact(l.t(L10nKey.commonNoMatches), color: t.inkMuted)),
      ];
    }
    final c = widget.controller;
    return [
      for (final entry in filtered)
        buildAgentRemovableListRow(
          t,
          BistreUiIcon.terminal,
          entry.prefix,
          subtitle: entry.workspace,
          rubricKey: ValueKey<String>(
            'shell_allowlist_rail_${entry.workspace}_${entry.prefix}',
          ),
          copyLabel: l.t(L10nKey.chatActionCopy),
          copiedLabel: l.t(L10nKey.chatActionCopied),
          onCopy: () {
            BistreHaptics.confirm();
            unawaited(Clipboard.setData(ClipboardData(text: entry.prefix)));
          },
          reduceMotionOverride: c.reduceMotionOverride,
          removeLabel: l.t(L10nKey.settingsAgentShellAllowlistRemove, {
            'prefix': entry.prefix,
          }),
          onRemove: () => unawaited(
            c.threadWorkspaceController.removeShellPrefixAllowlistEntry(
              entry.workspace,
              entry.prefix,
            ),
          ),
        ),
      BistreSpacing.xy(BistreSpacing.s4, 10).pad(
        AdaptiveTapTarget(
          compact: true,
          child: BistreTwoPressConfirmButton.labeled(
            key: const Key('shell_allowlist_clear_all'),
            label: l.t(L10nKey.settingsAgentShellAllowlistClear),
            confirmLabel: l.t(L10nKey.settingsAgentShellAllowlistClearConfirm),
            icon: BistreUiIcon.trash,
            onConfirmed: () => unawaited(
              c.threadWorkspaceController.clearShellPrefixAllowlist(),
            ),
          ),
        ).align(AlignmentDirectional.centerStart),
      ),
    ];
  }
}
