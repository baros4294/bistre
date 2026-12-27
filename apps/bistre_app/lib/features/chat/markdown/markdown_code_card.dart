import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/primitives/bistre_icons.dart';
import '../../../design/theme/bistre_theme.dart';

export 'code_wrap_scope.dart' show kCodeChunkLines;

/// Mixin for stateful widgets that briefly show a copied confirmation after copying.
mixin CopiedFeedbackMixin<T extends StatefulWidget> on State<T> {
  String copiedTag = '';
  Timer? _copiedFeedbackTimer;

  bool get copiedFeedback => copiedTag.isNotEmpty;

  void flashCopied([String tag = '1']) {
    setState(() => copiedTag = tag);
    _copiedFeedbackTimer?.cancel();
    _copiedFeedbackTimer = Timer(BistreMotion.copiedFeedback, () {
      if (mounted) setState(() => copiedTag = '');
    });
  }

  @override
  void dispose() {
    _copiedFeedbackTimer?.cancel();
    super.dispose();
  }
}

/// Unified editorial folio sheet shared by code, table, Mermaid, and Math artifacts.
Widget buildMarkdownCardFrame(
  BistreThemeData theme, {
  required List<Widget> children,
  Color? surfaceColor,
}) {
  final bg = surfaceColor ?? (theme.isDark ? theme.bgCanvas : theme.bgElevated);
  return ClipRRect(
    borderRadius: BistreRadius.surface,
    child: bistrePanel(
      bg,
      radius: BistreRadius.surface,
      border: theme.reducedEffects ? theme.borderControl : theme.borderHairline,
      child: bistreColumn(children, max: true),
    ),
  );
}

/// Calm blended tonal header strip shared across reading-stream artifact folio sheets.
Widget buildArtifactHeaderStrip(
  BistreThemeData theme, {
  required Color sheetSurface,
  required BistreUiIcon icon,
  required Widget label,
  required List<Widget> actions,
  bool fullRadius = false,
}) {
  final headerSurface = theme.reducedEffects
      ? theme.bgSurface
      : theme.recessedSurfaceOn(
          sheetSurface,
          lightDepth: 0.045,
          darkDepth: 0.28,
        );
  return SelectionContainer.disabled(
    child: bistrePanel(
      headerSurface,
      radius: fullRadius
          ? BistreRadius.surface
          : BorderRadius.vertical(top: BistreRadius.surface.topLeft),
      padding: const EdgeInsetsDirectional.fromSTEB(14, 6, 8, 6),
      child: bistreRow([
        BistreIcon.accent(icon, size: 13),
        const SizedBox(width: 7),
        label.exp,
        if (actions.isNotEmpty)
          RepaintBoundary(child: bistreRow(actions, spacing: 2)),
      ], max: true),
    ),
  );
}

BistreUiIcon codeLanguageIcon(String language) =>
    switch (language.trim().toLowerCase()) {
      'sh' ||
      'bash' ||
      'zsh' ||
      'shell' ||
      'fish' ||
      'console' ||
      'terminal' ||
      'powershell' ||
      'ps1' ||
      'pwsh' ||
      'cmd' ||
      'bat' => BistreUiIcon.terminal,
      'diff' || 'patch' => BistreUiIcon.edit,
      'sql' || 'csv' || 'tsv' => BistreUiIcon.tableGrid,
      'md' ||
      'markdown' ||
      'txt' ||
      'text' ||
      'plain' ||
      'yaml' ||
      'yml' ||
      'toml' ||
      'json' ||
      'xml' => BistreUiIcon.document,
      _ => BistreUiIcon.code,
    };
