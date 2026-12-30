import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_action_row.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/layout/content_direction.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

/// Supplies message grounding sources down to inline citation badges
/// so hover/tap popovers display rich title, domain, and cited excerpt metadata.
class CitationSourcesScope extends InheritedWidget {
  const CitationSourcesScope({
    super.key,
    required this.sources,
    this.onCopyLink,
    this.reduceMotionOverride = false,
    required super.child,
  });

  final List<EngineGroundingSource> sources;
  final ValueChanged<String>? onCopyLink;
  final bool reduceMotionOverride;

  static CitationSourcesScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<CitationSourcesScope>();

  /// Resolves the best matching grounding source for a citation [url] or 1-based [index].
  EngineGroundingSource? resolve({required String url, int? index}) {
    if (sources.isEmpty) return null;
    final trimmed = url.trim();
    if (trimmed.isNotEmpty) {
      for (final s in sources) {
        if (s.url.trim() == trimmed) return s;
      }
    }
    if (index != null && index >= 1 && index <= sources.length) {
      return sources[index - 1];
    }
    return null;
  }

  @override
  bool updateShouldNotify(CitationSourcesScope oldWidget) =>
      oldWidget.sources != sources ||
      oldWidget.onCopyLink != onCopyLink ||
      oldWidget.reduceMotionOverride != reduceMotionOverride;
}

/// Quiet superscript numeral index (`tabularFigures`, LTR) that reveals
/// a calm hairline-framed source preview popover on desktop hover/focus or mobile
/// tap, with VSYNC entrance/exit, Escape dismissal, and >= 48 dp mobile touch target.
class EditorialCitationBadge extends StatefulWidget {
  const EditorialCitationBadge({
    super.key,
    required this.numberLabel,
    required this.url,
    required this.semanticsLabel,
    required this.baseFontSize,
    required this.onOpenLink,
  });

  final String numberLabel, url, semanticsLabel;
  final double baseFontSize;
  final ValueChanged<String> onOpenLink;

  @override
  State<EditorialCitationBadge> createState() => _EditorialCitationBadgeState();
}

class _EditorialCitationBadgeState extends State<EditorialCitationBadge> {
  final FolioOverlayController _overlay = FolioOverlayController();
  final LayerLink _link = LayerLink();
  final GlobalKey _anchorKey = GlobalKey();
  bool _hovered = false, _surfaceHovered = false, _focused = false;
  bool _modalMode = false;
  Timer? _closeTimer;

  @override
  void dispose() {
    _closeTimer?.cancel();
    if (_overlay.isShowing) _overlay.hideNow();
    _overlay.dispose();
    super.dispose();
  }

  void _cancelClose() {
    _closeTimer?.cancel();
    _closeTimer = null;
  }

  void _openPopover({required bool modal}) {
    _cancelClose();
    if (_modalMode != modal) setState(() => _modalMode = modal);
    if (!_overlay.isShowing) _overlay.show();
  }

  void _scheduleHoverClose() {
    _cancelClose();
    if (_modalMode) return;
    _closeTimer = Timer(const Duration(milliseconds: 120), () {
      if (!mounted || _hovered || _surfaceHovered || _focused || _modalMode) {
        return;
      }
      if (_overlay.isShowing) _overlay.hide();
    });
  }

  void _dismissPopover() {
    _cancelClose();
    _modalMode = false;
    if (_overlay.isShowing) _overlay.hide();
  }

  void _handlePress(bool phone) {
    if (phone) {
      if (_overlay.isShowing) {
        _dismissPopover();
      } else {
        _openPopover(modal: true);
      }
      return;
    }
    _dismissPopover();
    widget.onOpenLink(widget.url);
  }

  void _copyUrl(CitationSourcesScope? scope) {
    final onCopy = scope?.onCopyLink;
    if (onCopy != null) {
      onCopy(widget.url);
      return;
    }
    unawaited(Clipboard.setData(ClipboardData(text: widget.url)));
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final scope = CitationSourcesScope.maybeOf(context);
    final phone = isPhoneWidth(context);
    final reduceOverride = scope?.reduceMotionOverride ?? false;
    final idx = int.tryParse(widget.numberLabel);
    final source = scope?.resolve(url: widget.url, index: idx);
    final fontSize = (widget.baseFontSize * 0.72).clamp(10.0, 17.0);

    return anchoredPopoverTrigger(
      targetKey: _anchorKey,
      controller: _overlay,
      link: _link,
      reduceMotionOverride: reduceOverride,
      overlayBuilder: (_) => BistreAnchoredPopover(
        anchorContext: _anchorKey.currentContext ?? context,
        link: _link,
        onDismiss: _dismissPopover,
        preferredWidth: 312,
        minWidth: 220,
        preferredMaxHeight: 240,
        preferAbove: true,
        autofocus: _modalMode,
        reduceMotionOverride: reduceOverride,
        padding: const EdgeInsetsDirectional.fromSTEB(14, 11, 14, 10),
        surfaceKey: const Key('citation_source_popover'),
        onSurfaceHoverChanged: (inside) {
          _surfaceHovered = inside;
          if (inside) {
            _cancelClose();
          } else {
            _scheduleHoverClose();
          }
        },
        child: _CitationSourcePreviewContent(
          numberLabel: widget.numberLabel,
          url: widget.url,
          source: source,
          phone: phone,
          onOpen: () {
            _dismissPopover();
            widget.onOpenLink(widget.url);
          },
          onCopy: () => _copyUrl(scope),
        ),
      ),
      builder: (ctx, isOpen) {
        final active = _hovered || _focused || isOpen;
        final inkColor = theme.reducedEffects
            ? theme.inkPrimary
            : BistreAccentOption.readableInk(
                active ? theme.accentWax : theme.accentBrass,
                [theme.bgCanvas],
                theme.inkPrimary,
              );
        final underlineColor = active
            ? inkColor
            : (theme.reducedEffects
                  ? theme.borderControl
                  : inkColor.withValues(alpha: theme.isDark ? 0.42 : 0.34));
        Widget badge = EaseDecoration(
          decoration: BoxDecoration(
            color: active ? theme.hoverTint : null,
            border: Border(
              bottom: BorderSide(
                color: underlineColor,
                width: active ? 1.25 : 1.0,
              ),
            ),
          ),
          child: Padding(
            padding: const EdgeInsetsDirectional.symmetric(horizontal: 2.5),
            child: Text(
              widget.numberLabel,
              textDirection: TextDirection.ltr,
              style:
                  BistreTypography.bodyCompact(
                    inkColor,
                    config: theme.typography,
                  ).copyWith(
                    fontSize: fontSize,
                    fontWeight: FontWeight.w600,
                    height: 1.12,
                    fontFeatures: const <FontFeature>[
                      FontFeature.tabularFigures(),
                    ],
                  ),
            ),
          ),
        );
        if (phone) {
          badge = TapTargetExpander(minSize: minTapTarget, child: badge);
        }
        return Transform.translate(
          offset: Offset(0, -widget.baseFontSize * 0.24),
          child: Padding(
            padding: const EdgeInsetsDirectional.symmetric(horizontal: 1.5),
            child: MouseRegion(
              onEnter: (_) {
                if (!_hovered) setState(() => _hovered = true);
                if (!phone) _openPopover(modal: false);
              },
              onExit: (_) {
                if (_hovered) setState(() => _hovered = false);
                if (!phone) _scheduleHoverClose();
              },
              child: Focus(
                canRequestFocus: false,
                skipTraversal: true,
                onFocusChange: (value) {
                  if (_focused != value) setState(() => _focused = value);
                  if (value && !phone) {
                    _openPopover(modal: false);
                  } else if (!value && !_modalMode) {
                    _scheduleHoverClose();
                  }
                },
                child: PressableArea(
                  link: true,
                  label: widget.semanticsLabel,
                  excludeSemantics: true,
                  borderRadius: BistreRadius.tiny,
                  onPressed: () => _handlePress(phone),
                  child: badge,
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _CitationSourcePreviewContent extends StatelessWidget {
  const _CitationSourcePreviewContent({
    required this.numberLabel,
    required this.url,
    required this.source,
    required this.phone,
    required this.onOpen,
    required this.onCopy,
  });

  final String numberLabel, url;
  final EngineGroundingSource? source;
  final bool phone;
  final VoidCallback onOpen, onCopy;

  String _resolvedHost() {
    final fromSource = source?.host.trim() ?? '';
    if (fromSource.isNotEmpty) return fromSource;
    final parsed = Uri.tryParse(url);
    if (parsed != null && parsed.host.isNotEmpty) return parsed.host;
    return url;
  }

  String _resolvedTitle(String host) {
    final fromSource = source?.title.trim() ?? '';
    if (fromSource.isNotEmpty) return fromSource;
    final parsed = Uri.tryParse(url);
    if (parsed != null && parsed.pathSegments.isNotEmpty) {
      final seg = parsed.pathSegments.last.replaceAll('-', ' ');
      if (seg.isNotEmpty) return seg;
    }
    return host;
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.maybeOf(context);
    final host = _resolvedHost();
    final title = _resolvedTitle(host);
    final excerpt = source?.citedText?.trim() ?? '';
    final openLabel = l10n?.t(L10nKey.chatSourceOpen) ?? 'Open';
    final copyLabel = l10n?.t(L10nKey.chatSourcesCopyUrl) ?? 'Copy link';
    final copiedLabel = l10n?.t(L10nKey.chatActionCopied) ?? 'Copied';
    final indexInk = BistreAccentOption.readableInk(theme.accentBrass, [
      theme.bgElevated,
    ], theme.inkPrimary);

    return bistreColumn([
      bistreRow(
        [
          InkText.caption(
            '[$numberLabel]',
            color: indexInk,
            fontWeight: FontWeight.w600,
            tabularFigures: true,
            textDirection: TextDirection.ltr,
          ),
          const BistreIcon.accent(BistreUiIcon.globe, size: 12),
          InkText.caption(
            host,
            color: theme.inkMuted,
            singleLine: true,
            textDirection: TextDirection.ltr,
          ).exp,
        ],
        spacing: 6,
        max: true,
      ),
      const SizedBox(height: 5),
      OwnDirection(
        text: title,
        child: InkText.label(
          title,
          color: theme.inkPrimary,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
      ),
      if (excerpt.isNotEmpty) ...[
        const SizedBox(height: 6),
        DecoratedBox(
          decoration: BoxDecoration(
            color: theme.recessedSurfaceOn(theme.bgElevated),
            borderRadius: BistreRadius.chip,
            border: Border.all(
              color: theme.reducedEffects
                  ? theme.borderControl
                  : theme.borderHairline,
            ),
          ),
          child: Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(10, 6, 10, 6),
            child: OwnDirection(
              text: excerpt,
              child: InkText.caption(
                excerpt,
                color: theme.inkSecondary,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ),
        ),
      ],
      const SizedBox(height: 8),
      const FolioDivider(),
      const SizedBox(height: 6),
      bistreRow([
        TapTargetExpander(
          minSize: phone ? minTapTarget : 28,
          child: EngravedButton(
            key: const Key('citation_popover_open'),
            label: openLabel,
            semanticsLabel: openLabel,
            icon: BistreUiIcon.globe,
            iconSize: 12,
            compact: true,
            borderless: true,
            quiet: true,
            onPressed: onOpen,
          ),
        ),
        const Spacer(),
        BistreCopyIconButton(
          key: const Key('citation_popover_copy'),
          dimension: phone ? 32 : 26,
          color: theme.inkSecondary,
          copiedColor: theme.statusOk,
          semanticsLabel: copyLabel,
          copiedSemanticsLabel: copiedLabel,
          onCopy: onCopy,
        ),
      ], max: true),
    ], start: true);
  }
}
