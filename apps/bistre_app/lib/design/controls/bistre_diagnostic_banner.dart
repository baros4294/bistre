import 'package:flutter/widgets.dart';

import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../layout/label_control_layout.dart';
import '../motion/bistre_motion_widgets.dart';
import '../primitives/bistre_icons.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_decorations.dart';
import '../theme/bistre_theme.dart';
import 'bistre_action_row.dart';

typedef _BannerConfig = ({
  BistreThemeData theme,
  BistreLocalizationController l10n,
  Color dotColor,
  String message,
  VoidCallback? onDismiss,
  bool reduceMotionOverride,
  String? reason,
  String? diagnosticCode,
  DateTime? occurredAt,
  List<Widget> actions,
  VoidCallback? onCopyDetails,
  bool useCopyIconButton,
  Offset beginOffset,
  Key? copyKey,
  Key? dismissKey,
  BistreUiIcon? icon,
  bool stackActions,
  bool animate,
  bool fade,
});

final RegExp _kBannerHttpCodeRe = RegExp(
  r'(?:\bhttp(?:_status)?[_=:\s]?|\b(?:status|reason)[=:\s]+)([45]\d{2})\b',
  caseSensitive: false,
);

/// Extracts a user-safe `HTTP 4xx`/`5xx` status label from diagnostic detail or reason text.
String? extractHttpStatusLabel(String? detail, [String? reason]) {
  for (final candidate in <String?>[detail, reason]) {
    if (candidate == null || candidate.isEmpty) continue;
    final match = _kBannerHttpCodeRe.firstMatch(candidate);
    if (match != null) return 'HTTP ${match.group(1)}';
  }
  return null;
}

String? _sanitizeDiagnosticCode(String? raw) {
  final code = raw?.trim();
  if (code == null || code.isEmpty) return null;
  if (code.toLowerCase().startsWith('diag.')) return null;
  return code;
}

/// Shared calm architectural diagnostic banner frame used by `ComposerNotice` and `SettingsErrorBanner`.
Widget buildDiagnosticBannerSurface(
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  Key? key,
  required Color dotColor,
  required String message,
  VoidCallback? onDismiss,
  required bool reduceMotionOverride,
  String? reason,
  String? diagnosticCode,
  DateTime? occurredAt,
  List<Widget> actions = const <Widget>[],
  VoidCallback? onCopyDetails,
  bool useCopyIconButton = false,
  Offset beginOffset = const Offset(0, 0.12),
  Key? copyKey,
  Key? dismissKey,
  BistreUiIcon? icon,
  bool stackActions = false,
  bool animate = true,
  bool fade = false,
}) => _DiagnosticBannerSurface(
  key: key,
  cfg: (
    theme: theme,
    l10n: l10n,
    dotColor: dotColor,
    message: message,
    onDismiss: onDismiss,
    reduceMotionOverride: reduceMotionOverride,
    reason: reason,
    diagnosticCode: diagnosticCode,
    occurredAt: occurredAt,
    actions: actions,
    onCopyDetails: onCopyDetails,
    useCopyIconButton: useCopyIconButton,
    beginOffset: beginOffset,
    copyKey: copyKey,
    dismissKey: dismissKey,
    icon: icon,
    stackActions: stackActions,
    animate: animate,
    fade: fade,
  ),
);

/// Direct borderless semantic glyph used by architectural recovery notices.
Widget buildBannerIconBadge(
  BistreThemeData theme, {
  required BistreUiIcon icon,
  required Color color,
}) => Builder(
  builder: (context) {
    final dim = (18.0 * iconScaleOf(context)).clamp(18.0, 26.0);
    return SizedBox.square(
      dimension: dim,
      child: icon.glyph(15, color).centered,
    );
  },
);

class _DiagnosticBannerSurface extends StatefulWidget {
  const _DiagnosticBannerSurface({super.key, required this.cfg});

  final _BannerConfig cfg;

  @override
  State<_DiagnosticBannerSurface> createState() =>
      _DiagnosticBannerSurfaceState();
}

class _DiagnosticBannerSurfaceState extends State<_DiagnosticBannerSurface> {
  bool _hovered = false, _focusedWithin = false;
  _BannerConfig get _c => widget.cfg;

  Widget _buildCopyControl(
    BistreThemeData theme,
    bool alwaysShow,
    bool reduced, {
    required bool leadingGap,
  }) {
    final onCopy = _c.onCopyDetails!;
    if (!_c.useCopyIconButton) {
      return EngravedButton(
        key: _c.copyKey,
        label: _c.l10n.t(L10nKey.chatFixCopyDetails),
        semanticsLabel: _c.l10n.t(L10nKey.chatFixCopyDetailsA11y),
        compact: true,
        quiet: true,
        icon: BistreUiIcon.copy,
        onPressed: onCopy,
      );
    }
    final btn = BistreCopyIconButton(
      key: _c.copyKey,
      semanticsLabel: _c.l10n.t(L10nKey.chatFixCopyDetailsA11y),
      copiedSemanticsLabel: _c.l10n.t(L10nKey.bootCopied),
      color: theme.inkSecondary,
      onCopy: onCopy,
    );
    if (alwaysShow) return btn;
    return RestAccessibleActions(
      visible: _hovered || _focusedWithin,
      reduceMotionOverride: reduced,
      onFocusWithinChanged: (v) {
        if (_focusedWithin != v) setState(() => _focusedWithin = v);
      },
      child: leadingGap ? BistreSpacing.only(s: 6).pad(btn) : btn,
    );
  }

  Widget _buildMetaStrip(
    BuildContext context,
    BistreThemeData theme,
    Color readableAccent,
  ) {
    final code = _sanitizeDiagnosticCode(_c.diagnosticCode);
    final reason = _c.reason?.trim();
    return bistreWrap(
      [
        if (code != null && code.isNotEmpty)
          Directionality(
            textDirection: TextDirection.ltr,
            child: InkText(
              code,
              key: const Key('diagnostic_banner_code'),
              role: InkTextRole.sectionEyebrow,
              color: readableAccent,
              tabularFigures: true,
              singleLine: true,
            ),
          ),
        if (reason != null && reason.isNotEmpty)
          InkText.caption(reason, color: theme.inkSecondary),
        if (_c.occurredAt case final at?)
          Directionality(
            textDirection: TextDirection.ltr,
            child: InkText.caption(
              formatFolioTimestamp(context, at),
              key: const Key('diagnostic_banner_timestamp'),
              color: theme.inkMuted,
              tabularFigures: true,
              singleLine: true,
            ),
          ),
      ],
      spacing: BistreSpacing.s8,
      runSpacing: 2,
      center: true,
    );
  }

  Widget _buildActionsCluster(
    BistreThemeData theme, {
    required bool alwaysShowCopy,
    required bool reduced,
  }) {
    final hasCopy = _c.onCopyDetails != null;
    final collapsedCopy = hasCopy && _c.useCopyIconButton && !alwaysShowCopy;
    final wrapItems = <Widget>[
      ..._c.actions,
      if (hasCopy && !collapsedCopy)
        _buildCopyControl(theme, alwaysShowCopy, reduced, leadingGap: false),
    ];
    if (wrapItems.isEmpty && !collapsedCopy) return const SizedBox.shrink();
    final wrapped = wrapItems.isEmpty
        ? null
        : bistreWrap(
            wrapItems,
            spacing: _c.stackActions ? 8 : 6,
            runSpacing: _c.stackActions ? 6 : 4,
            center: true,
          );
    if (!collapsedCopy) return wrapped!;
    final copyControl = _buildCopyControl(
      theme,
      false,
      reduced,
      leadingGap: wrapped != null,
    );
    return wrapped == null
        ? copyControl
        : bistreRow([wrapped.flexible, copyControl]);
  }

  Widget _buildLeading(
    BuildContext context,
    BistreThemeData theme,
    Color readableAccent,
  ) {
    if (_c.icon case final icon?) {
      return buildBannerIconBadge(theme, icon: icon, color: readableAccent);
    }
    final lineH =
        (theme.typography.baseFontSizePx - 1.0).clamp(12.0, 24.0) *
        1.44 *
        textScaleOf(context);
    return BistreSpacing.only(t: (lineH - 6) / 2)
        .pad(bistreDot(readableAccent, 6));
  }

  @override
  Widget build(BuildContext context) {
    final theme = _c.theme;
    final reduced = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: _c.reduceMotionOverride,
    );
    final isCritical = _c.dotColor == theme.statusErr;
    final isWarning = _c.dotColor == theme.statusWarn;
    final bg = theme.reducedEffects
        ? theme.bgElevated
        : isCritical
        ? theme.surfaceWash(
            theme.statusErr,
            darkAlpha: 0.085,
            lightAlpha: 0.045,
            blendOver: theme.bgSurface,
            highContrastSurface: theme.bgElevated,
          )
        : isWarning
        ? theme.surfaceWash(
            theme.statusWarn,
            darkAlpha: 0.065,
            lightAlpha: 0.035,
            blendOver: theme.bgSurface,
            highContrastSurface: theme.bgElevated,
          )
        : theme.bgSurface;
    final borderColor = theme.reducedEffects
        ? (isCritical ? theme.statusErr : theme.borderControl)
        : isCritical
        ? BistreHsv.blendOver(
            theme.statusErr.withValues(alpha: theme.isDark ? 0.42 : 0.32),
            theme.borderHairline,
          )
        : isWarning
        ? BistreHsv.blendOver(
            theme.statusWarn.withValues(alpha: theme.isDark ? 0.38 : 0.28),
            theme.borderHairline,
          )
        : theme.borderHairline;
    final readableAccent = BistreAccentOption.readableInk(
      _c.dotColor,
      <Color>[bg, theme.bgCanvas],
      theme.inkPrimary,
      minRatio: theme.reducedEffects ? 7.0 : 4.5,
    );
    final actionsCluster = _buildActionsCluster(
      theme,
      alwaysShowCopy: isTouchPlatform || isPhoneWidth(context),
      reduced: reduced,
    );
    final hasMeta =
        _sanitizeDiagnosticCode(_c.diagnosticCode) != null ||
        (_c.reason?.trim().isNotEmpty ?? false) ||
        _c.occurredAt != null;
    final messageBlock = Semantics(
      liveRegion: true,
      child: bistreColumn([
        InkText.compact(_c.message, fontWeight: FontWeight.w500),
        if (hasMeta) _buildMetaStrip(context, theme, readableAccent),
      ], start: true),
    );
    final dismissButton = _c.onDismiss == null
        ? null
        : bistreCloseButton(
            _c.l10n.t(L10nKey.shellDismiss),
            _c.onDismiss,
            key: _c.dismissKey,
            dimension: 26,
          );
    final headerRow = bistreRow(
      [
        _buildLeading(context, theme, readableAccent),
        messageBlock.exp,
        if (_c.stackActions && dismissButton != null) dismissButton,
      ],
      spacing: BistreSpacing.s8,
      max: _c.stackActions,
      crossAxisAlignment: _c.icon != null
          ? CrossAxisAlignment.center
          : CrossAxisAlignment.start,
    );
    final hasActions = _c.actions.isNotEmpty || _c.onCopyDetails != null;
    final Widget content = _c.stackActions
        ? bistreColumn([
            headerRow,
            if (hasActions) actionsCluster,
          ], spacing: BistreSpacing.s8)
        : bistreRow(
            [
              LabelControlLayout(
                gap: BistreSpacing.s8,
                stackGap: 6,
                label: headerRow,
                control: actionsCluster,
              ).exp,
              ?dismissButton,
            ],
            spacing: BistreSpacing.s8,
            max: true,
          );
    final panel = MouseRegion(
      onEnter: (_) => _hovered ? null : setState(() => _hovered = true),
      onExit: (_) => !_hovered ? null : setState(() => _hovered = false),
      child: bistrePanel(
        bg,
        key: const Key('diagnostic_banner_surface'),
        radius: BistreRadius.card,
        border: borderColor,
        padding: BistreSpacing.steb(
          12,
          _c.icon != null ? 8 : 7,
          10,
          _c.icon != null ? 8 : 7,
        ),
        child: content,
      ),
    );
    return _c.animate
        ? FolioFadeSlide(
            beginOffset: _c.beginOffset,
            beginScale: 0.985,
            fade: _c.fade,
            reduceMotionOverride: reduced,
            child: panel,
          )
        : panel;
  }
}
