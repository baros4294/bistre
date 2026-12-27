import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../../platform/crash_recorder.dart';
import '../controls/bistre_action_row.dart';
import '../layout/label_control_layout.dart';
import '../theme/bistre_theme.dart';
import 'bistre_icons.dart';
import 'engraved_button.dart';
import 'ink_text.dart';

/// Formats [at] as a concise system-aware timestamp (`HH:mm` in 24-hour mode,
/// or `YYYY-MM-DD HH:mm` when on a different calendar day from [now]).
/// Defaults to 24-hour format when no [MediaQuery] is present.
String formatFolioTimestamp(
  BuildContext context,
  DateTime at, {
  DateTime? now,
}) {
  final use24Hour = MediaQuery.maybeAlwaysUse24HourFormatOf(context) ?? true;
  final ref = (now ?? DateTime.now()).toLocal();
  final local = at.toLocal();
  String two(int n) => n < 10 ? '0$n' : '$n';
  final mm = two(local.minute);
  final time = use24Hour
      ? '${two(local.hour)}:$mm'
      : '${local.hour % 12 == 0 ? 12 : local.hour % 12}:$mm ${local.hour < 12 ? 'AM' : 'PM'}';
  final sameDay =
      local.year == ref.year &&
      local.month == ref.month &&
      local.day == ref.day;
  if (sameDay) return time;
  return '${local.year}-${two(local.month)}-${two(local.day)} $time';
}

/// Architectural editorial error fallback surface for unrecoverable widget build errors
/// (`ErrorWidget.builder`) and inline recovery boundaries.
///
/// Safe to mount even when [BistreTheme] or [BistreLocalizations] is absent above it.
class FolioErrorFallback extends StatelessWidget {
  const FolioErrorFallback({
    super.key,
    required this.title,
    this.detail,
    this.diagnosticText,
    this.occurredAt,
    this.onRetry,
    this.retryLabel,
  });

  /// Builds a secret-redacted fallback surface directly from a [FlutterErrorDetails] failure.
  factory FolioErrorFallback.fromFlutterError(
    FlutterErrorDetails details, {
    Key? key,
    VoidCallback? onRetry,
  }) {
    final summary = details.exceptionAsString().trim();
    final redactedSummary = CrashRecorder.redactSecrets(
      summary.isEmpty ? 'Unexpected rendering error' : summary,
    );
    final stack = details.stack?.toString() ?? '';
    final report = CrashRecorder.redactSecrets(
      <String>[
        'Bistre view error diagnostics',
        'exception=$redactedSummary',
        if (details.context != null) 'context=${details.context}',
        if (stack.isNotEmpty) stack,
      ].join('\n'),
    );
    return FolioErrorFallback(
      key: key,
      title: 'View could not be rendered',
      detail: redactedSummary,
      diagnosticText: report,
      occurredAt: DateTime.now(),
      onRetry: onRetry,
    );
  }

  final String title;
  final String? detail;
  final String? diagnosticText;
  final DateTime? occurredAt;
  final VoidCallback? onRetry;
  final String? retryLabel;

  Future<void> _copyDiagnostics() async {
    final raw =
        diagnosticText ??
        <String>[
          title,
          if (detail != null && detail!.trim().isNotEmpty) detail!.trim(),
        ].join('\n');
    await Clipboard.setData(
      ClipboardData(text: CrashRecorder.redactSecrets(raw)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.maybeOf(context) ?? BistreThemeData.warmSepia;
    final l10n = BistreLocalizations.maybeOf(context);
    final hairline = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    final accent = theme.statusErr;
    final stamp = formatFolioTimestamp(context, occurredAt ?? DateTime.now());
    final copyLabel = l10n?.t(L10nKey.chatFixCopyDetails) ?? 'Copy details';
    final copiedLabel = l10n?.t(L10nKey.bootCopied) ?? 'Copied';
    final effectiveRetry =
        retryLabel ?? l10n?.t(L10nKey.commonRetry) ?? 'Retry';
    final cleanDetail = detail?.trim();

    final body = DecoratedBox(
      decoration: BoxDecoration(
        color: theme.bgElevated,
        border: Border.all(color: hairline),
      ),
      child: Stack(
        children: [
          PositionedDirectional(
            start: 0,
            top: 0,
            bottom: 0,
            width: 2.5,
            child: ColoredBox(
              key: const Key('folio_error_fallback_rail'),
              color: accent,
            ),
          ),
          BistreSpacing.steb(16, 12, 12, 12).pad(
            Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: BistreSpacing.s8,
              children: [
                bistreRow(
                  [
                    BistreUiIcon.shield.glyph(14, accent),
                    Semantics(
                      liveRegion: true,
                      child: InkText.label(title, color: theme.inkPrimary),
                    ).exp,
                    InkText.caption(
                      stamp,
                      color: theme.inkMuted,
                      tabularFigures: true,
                      singleLine: true,
                    ),
                    BistreCopyIconButton(
                      key: const Key('folio_error_fallback_copy'),
                      semanticsLabel: copyLabel,
                      copiedSemanticsLabel: copiedLabel,
                      color: theme.inkSecondary,
                      onCopy: () => unawaited(_copyDiagnostics()),
                    ),
                  ],
                  spacing: BistreSpacing.s8,
                  max: true,
                ),
                if (cleanDetail != null && cleanDetail.isNotEmpty)
                  LabelControlLayout(
                    gap: BistreSpacing.s12,
                    label: InkText.caption(
                      cleanDetail,
                      color: theme.inkSecondary,
                      maxLines: 4,
                      overflow: TextOverflow.ellipsis,
                    ),
                    control: onRetry != null
                        ? EngravedButton(
                            key: const Key('folio_error_fallback_retry'),
                            label: effectiveRetry,
                            primary: true,
                            compact: true,
                            onPressed: onRetry,
                          )
                        : const SizedBox.shrink(),
                  )
                else if (onRetry != null)
                  Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: EngravedButton(
                      key: const Key('folio_error_fallback_retry'),
                      label: effectiveRetry,
                      primary: true,
                      compact: true,
                      onPressed: onRetry,
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );

    final withTheme = BistreTheme.maybeOf(context) != null
        ? body
        : BistreTheme(data: theme, child: body);
    return Directionality.maybeOf(context) != null
        ? withTheme
        : Directionality(textDirection: TextDirection.ltr, child: withTheme);
  }
}
