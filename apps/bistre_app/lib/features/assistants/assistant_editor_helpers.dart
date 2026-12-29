/// Pure parsing, token-estimation, capability catalog, and shared UI helpers
/// for the Assistant & Persona Editor.
library;

import 'package:flutter/widgets.dart';

import '../../design/controls/bistre_interactive.dart';
import '../../design/controls/bistre_status_mark.dart';
import '../../design/controls/press_feedback.dart';
import '../../design/motion/scroll_edge_fade.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../settings/shared/settings_ledger_widgets.dart'
    show resolveAgentPermissionBaseColor, resolvePermissionPolicyRailColor;
import '../shell/controller/folio_controller.dart';
import '../shell/controller/mcp_permission_helpers.dart';

/// Formats integer milli-units (`700 -> '0.7'`, `1000 -> '1'`, `null -> ''`).
String formatAssistantMilli(int? milli) {
  if (milli == null) return '';
  return (milli / 1000.0)
      .toStringAsFixed(2)
      .replaceFirst(RegExp(r'\.?0+$'), '');
}

/// Parses a bounded decimal input (`0..max`) into milli-units.
(bool valid, int? value) parseAssistantDecimalMilli(String raw, double max) {
  final t = raw.trim();
  if (t.isEmpty) return (true, null);
  final v = double.tryParse(t);
  if (v == null || !v.isFinite || v < 0 || v > max) return (false, null);
  return (true, (v * 1000).round());
}

/// Parses an optional positive integer input (`> 0`).
(bool valid, int? value) parseAssistantPositiveInt(String raw) {
  final t = raw.trim();
  if (t.isEmpty) return (true, null);
  final v = int.tryParse(t);
  return (v == null || v <= 0) ? (false, null) : (true, v);
}

/// Deterministic fast token estimate (`ceil(chars / 4)`) for live colophon UI.
int estimateAssistantPromptTokens(String text) {
  final trimmed = text.trim();
  if (trimmed.isEmpty) return 0;
  return (trimmed.length + 3) ~/ 4;
}

/// Formats an epoch-millisecond timestamp using [BistreLocalizationController].
String formatAssistantCreatedTimestamp(
  int createdAtMs, {
  required BistreLocalizationController l10n,
  bool? use24Hour,
}) => l10n.formatIsoDateTime(
  DateTime.fromMillisecondsSinceEpoch(createdAtMs).toLocal(),
  use24Hour: use24Hour,
);

/// Standard labeled vertical field block for Assistant Editor inputs and pickers.
Widget buildAssistantLabeledField(
  BistreThemeData theme,
  String label,
  Widget field, {
  bool singleLineLabel = false,
}) => bistreColumn([
  InkText.label(label, color: theme.inkSecondary, singleLine: singleLineLabel),
  field,
], spacing: BistreSpacing.s4);

/// Shared quiet inline action button for Reset, Clear, and Revert affordances.
Widget buildAssistantQuietAction(
  BistreThemeData theme, {
  required Key key,
  required String label,
  required VoidCallback onTap,
  BistreUiIcon? icon,
  bool compactTarget = true,
  bool reduceMotionOverride = false,
  EdgeInsetsGeometry? padding,
}) {
  final interactive = BistreInteractive(
    key: compactTarget ? key : null,
    onTap: onTap,
    semanticsLabel: label,
    builder: (_, hovered, focused) {
      final dec = bistreBox(
        color: hovered ? theme.hoverTint : null,
        radius: BistreRadius.chip,
        borderColor: focused
            ? (theme.reducedEffects ? theme.borderControl : theme.accentBrass)
            : (theme.reducedEffects ? theme.borderControl : null),
        borderWidth: focused ? 1.5 : 1,
      );
      final caption = InkText.caption(
        label,
        color: theme.inkSecondary,
        fontWeight: FontWeight.w500,
        singleLine: true,
      );
      final inner = (padding ?? BistreSpacing.xy(6, 3)).pad(
        icon == null
            ? caption
            : bistreRow([
                icon.glyph(11, theme.inkSecondary),
                caption,
              ], spacing: 4),
      );
      return reduceMotionOverride
          ? DecoratedBox(decoration: dec, child: inner)
          : EaseDecoration(decoration: dec, child: inner);
    },
  );
  return AdaptiveTapTarget(
    key: compactTarget ? null : key,
    compact: compactTarget,
    child: interactive,
  );
}

/// Descriptor for one assignable built-in tool, MCP server, or cached MCP tool.
@immutable
class AssistantCapabilityItem {
  const AssistantCapabilityItem({
    required this.key,
    required this.label,
    required this.kindLabel,
    required this.icon,
    required this.searchFields,
  });

  final String key, label, kindLabel;
  final BistreUiIcon icon;
  final List<String> searchFields;
}

const List<(String, L10nKey, BistreUiIcon)> _kBuiltInCapabilities =
    <(String, L10nKey, BistreUiIcon)>[
      ('read_file', L10nKey.settingsAgentToolReadFile, BistreUiIcon.document),
      ('edit_file', L10nKey.settingsAgentToolEditFile, BistreUiIcon.edit),
      ('grep', L10nKey.settingsAgentToolGrep, BistreUiIcon.search),
      ('glob', L10nKey.settingsAgentToolGlob, BistreUiIcon.folder),
      ('shell', L10nKey.settingsAgentToolShell, BistreUiIcon.terminal),
      ('web_fetch', L10nKey.settingsAgentToolWebFetch, BistreUiIcon.globe),
      ('web_search', L10nKey.settingsAgentWebSearch, BistreUiIcon.search),
      ('mcp', L10nKey.settingsAgentToolMcp, BistreUiIcon.mcpPlug),
      (
        'agent_delegate',
        L10nKey.settingsAgentToolAgentDelegate,
        BistreUiIcon.assistant,
      ),
    ];

/// Builds the full searchable capability list (built-in tools, MCP servers, cached MCP tools).
List<AssistantCapabilityItem> buildAssistantCapabilityItems(
  FolioController ctrl,
  BistreLocalizationController l10n,
) {
  final builtInLabel = l10n.t(L10nKey.settingsAssistantsKindBuiltin);
  final serverLabel = l10n.t(L10nKey.settingsAssistantsKindMcpServer);
  final toolLabel = l10n.t(L10nKey.settingsAssistantsKindMcpTool);
  return <AssistantCapabilityItem>[
    for (final (id, key, icon) in _kBuiltInCapabilities)
      AssistantCapabilityItem(
        key: id,
        label: l10n.t(key),
        kindLabel: builtInLabel,
        icon: icon,
        searchFields: <String>[l10n.t(key), id, builtInLabel],
      ),
    for (final server in ctrl.mcpServers) ...[
      AssistantCapabilityItem(
        key: mcpServerPermissionKey(server.id),
        label: server.name,
        kindLabel: serverLabel,
        icon: BistreUiIcon.server,
        searchFields: <String>[
          server.name,
          server.id,
          server.transport,
          serverLabel,
        ],
      ),
      for (final tool in cachedMcpToolsFor(ctrl, server.id))
        AssistantCapabilityItem(
          key: mcpToolPermissionKey(server.id, tool),
          label: tool,
          kindLabel: '$toolLabel · ${server.name}',
          icon: BistreUiIcon.mcpPlug,
          searchFields: <String>[tool, server.name, server.id, toolLabel],
        ),
    ],
  ];
}

/// Resolves localized label, semantic ink, and optional rail accent for a tool permission.
(String label, Color ink, Color? rail) resolveAssistantPermPresentation(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  String? perm,
) {
  final key = switch (perm) {
    'allow' => L10nKey.settingsAgentPermAllow,
    'ask' => L10nKey.settingsAgentPermAsk,
    'off' => L10nKey.settingsAgentPermOff,
    _ => null,
  };
  if (key == null || perm == null) {
    return (
      l10n.t(L10nKey.settingsAssistantsPermDefault),
      theme.inkMuted,
      null,
    );
  }
  return (
    l10n.t(key),
    resolveAgentPermissionBaseColor(theme, perm),
    resolvePermissionPolicyRailColor(theme, perm),
  );
}

/// Trailing created-at timestamp and unsaved indicator for [AssistantEditorDialog].
Widget? buildAssistantEditorHeaderTrailing(
  BuildContext context,
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  required bool isEdit,
  required int createdAtMs,
  required bool hasUnsavedChanges,
}) {
  final showCreated = isEdit && createdAtMs > 0;
  if (!showCreated && !hasUnsavedChanges) return null;
  final createdText = showCreated
      ? l10n.t(L10nKey.settingsAssistantsCreatedAt, {
          'time': formatAssistantCreatedTimestamp(createdAtMs, l10n: l10n),
        })
      : '';
  return bistreRow([
    if (showCreated && !isPhoneWidth(context))
      Directionality(
        textDirection: TextDirection.ltr,
        child: InkText.caption(
          createdText,
          key: const Key('assistant_editor_created_at'),
          color: theme.inkMuted,
          tabularFigures: true,
          singleLine: true,
        ),
      ),
    if (hasUnsavedChanges)
      KeyedSubtree(
        key: const Key('assistant_editor_unsaved_indicator'),
        child: bistreRow([
          DecoratedBox(
            decoration: BoxDecoration(
              color: theme.accentBrass,
              shape: BoxShape.circle,
            ),
            child: const SizedBox(width: 6, height: 6),
          ),
          InkText.caption(
            l10n.t(L10nKey.settingsAssistantsUnsaved),
            color: theme.accentBrass,
            fontWeight: FontWeight.w600,
            singleLine: true,
          ),
        ], spacing: 5),
      ),
  ], spacing: BistreSpacing.s12);
}

/// Footer action bar for [AssistantEditorDialog] (Duplicate/Delete + Cancel/Save).
Widget buildAssistantEditorFooter(
  BistreLocalizationController l10n, {
  required bool isEdit,
  required bool canDelete,
  required bool saving,
  required VoidCallback onDuplicate,
  required VoidCallback onDelete,
  required VoidCallback onCancel,
  required VoidCallback onSave,
}) {
  Widget action(
    String keyName,
    String label,
    VoidCallback onPressed, {
    BistreUiIcon? icon,
    bool primary = false,
    bool destructive = false,
  }) => AdaptiveTapTarget(
    child: EngravedButton(
      key: Key(keyName),
      label: label,
      compact: true,
      primary: primary,
      destructive: destructive,
      icon: icon,
      onPressed: saving ? null : onPressed,
    ),
  );

  final secondary = <Widget>[
    if (isEdit)
      action(
        'assistant_editor_duplicate_btn',
        l10n.t(L10nKey.settingsAssistantsDuplicate),
        onDuplicate,
        icon: BistreUiIcon.copy,
      ),
    if (canDelete)
      action(
        'assistant_editor_delete_btn',
        l10n.t(L10nKey.settingsAssistantsDeleteAction),
        onDelete,
        icon: BistreUiIcon.trash,
        destructive: true,
      ),
  ];
  return bistreWrap(
    [
      if (secondary.isNotEmpty)
        bistreWrap(
          secondary,
          spacing: BistreSpacing.s8,
          runSpacing: BistreSpacing.s8,
        ),
      bistreWrap(
        [
          action(
            'assistant_editor_cancel_btn',
            l10n.t(L10nKey.threadCancel),
            onCancel,
          ),
          action(
            'assistant_editor_save_btn',
            l10n.t(
              isEdit
                  ? L10nKey.settingsAssistantsSaveAction
                  : L10nKey.settingsAssistantsCreateAction,
            ),
            onSave,
            primary: true,
          ),
        ],
        spacing: BistreSpacing.s8,
        runSpacing: BistreSpacing.s8,
        center: true,
      ),
    ],
    spacing: BistreSpacing.s12,
    runSpacing: BistreSpacing.s8,
    alignment: secondary.isEmpty
        ? WrapAlignment.end
        : WrapAlignment.spaceBetween,
    center: true,
  );
}

/// Responsive two-pane or stacked scrollable body for [AssistantEditorDialog].
Widget buildAssistantEditorScrollBody(
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  required bool wideSplit,
  required Widget left,
  required Widget right,
  required bool saveFailed,
  required String? lastDiagnosticKey,
  required bool reduceMotionOverride,
  required VoidCallback onDismissError,
}) => ScrollEdgeFade.singleChild(
  fadeColor: theme.bgElevated,
  child: bistreColumn([
    if (wideSplit)
      Row(
        key: const Key('assistant_editor_two_pane'),
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(flex: 11, child: left),
          const SizedBox(width: 20),
          Expanded(
            flex: 9,
            child: DecoratedBox(
              decoration: BoxDecoration(
                border: BorderDirectional(
                  start: BorderSide(
                    color: theme.reducedEffects
                        ? theme.borderControl
                        : theme.borderHairline,
                  ),
                ),
              ),
              child: BistreSpacing.only(s: 20).pad(right),
            ),
          ),
        ],
      )
    else ...[
      left,
      const FolioDivider(),
      right,
    ],
    if (saveFailed)
      KeyedSubtree(
        key: const Key('assistant_editor_error_banner'),
        child: buildDiagnosticBannerSurface(
          theme,
          l10n,
          dotColor: theme.statusErr,
          message: l10n.t(
            L10nKey.tryFromKey(lastDiagnosticKey) ?? L10nKey.diagInternalError,
          ),
          reduceMotionOverride: reduceMotionOverride,
          onDismiss: onDismissError,
        ),
      ),
  ], spacing: BistreSpacing.s16),
);
