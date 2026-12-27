import 'package:flutter/widgets.dart';

import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../controls/bistre_action_row.dart';
import '../controls/bistre_status_mark.dart';
import '../layout/label_control_layout.dart';
import '../motion/bistre_motion_widgets.dart';
import '../theme/bistre_theme.dart';
import 'async_panel_state.dart';
import 'bistre_live_status.dart';
import 'ink_primitives.dart';

export 'async_panel_state.dart';

/// Shared async panel renderer for [AsyncPanelState].
///
/// Renders an indeterminate [FolioProgressBar] on initial load or refresh,
/// [emptyBuilder] when settled empty, and an architectural folio error surface
/// with a directional `2.5 px` start-edge rubric rail and localized `Retry` action.
class FolioAsyncPanel<T> extends StatelessWidget {
  static const double _kProgressSlotHeight = 2.5;
  const FolioAsyncPanel({
    super.key,
    required this.state,
    required this.builder,
    required this.emptyBuilder,
    this.loadingBuilder,
    this.onRetry,
    this.onCopyDetails,
    this.errorOccurredAt,
    this.errorMessage,
    this.loadingAnnouncement,
    this.emptyAnnouncement,
    this.errorAnnouncement,
    this.reduceMotionOverride = false,
    this.wrapErrorInSurface = false,
    this.skeletonVariant = FolioSkeletonVariant.editorial,
    this.skeletonLines = 3,
  });

  final AsyncPanelState<T> state;
  final Widget Function(BuildContext context, T data) builder;
  final WidgetBuilder emptyBuilder;
  final WidgetBuilder? loadingBuilder;
  final VoidCallback? onRetry;
  final VoidCallback? onCopyDetails;
  final DateTime? errorOccurredAt;
  final String? errorMessage, loadingAnnouncement;
  final String? emptyAnnouncement, errorAnnouncement;
  final bool reduceMotionOverride, wrapErrorInSurface;
  final FolioSkeletonVariant skeletonVariant;
  final int skeletonLines;

  Widget _buildError(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    String message,
  ) {
    final hairline = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    final bg = wrapErrorInSurface
        ? theme.bgElevated
        : (theme.reducedEffects
              ? theme.bgElevated
              : BistreHsv.blendOver(
                  theme.statusErr.withValues(alpha: theme.isDark ? 0.07 : 0.04),
                  theme.bgCanvas,
                ));
    final actions = <Widget>[
      if (onCopyDetails case final copy?)
        BistreCopyIconButton(
          key: const ValueKey<String>('async_panel_copy_button'),
          semanticsLabel: l10n.t(L10nKey.chatFixCopyDetailsA11y),
          copiedSemanticsLabel: l10n.t(L10nKey.bootCopied),
          color: theme.inkSecondary,
          onCopy: copy,
        ),
      if (onRetry case final retry?)
        EngravedButton(
          key: const ValueKey<String>('async_panel_retry_button'),
          label: l10n.t(L10nKey.commonRetry),
          compact: true,
          onPressed: retry,
        ),
    ];
    final body = LabelControlLayout(
      gap: BistreSpacing.s12,
      label: bistreRow(
        [
          BistreStatusMark(
            shape: BistreStatusShape.triangle,
            color: theme.statusErr,
            size: 12,
            semanticsLabel: l10n.t(L10nKey.asyncPanelErrorLabel),
          ),
          Semantics(
            liveRegion: true,
            child: bistreColumn([
              InkText.compact(
                message,
                color: theme.inkPrimary,
                fontWeight: FontWeight.w500,
              ),
              if (errorOccurredAt case final at?)
                InkText.caption(
                  formatFolioTimestamp(context, at),
                  color: theme.inkMuted,
                  tabularFigures: true,
                  singleLine: true,
                ),
            ], start: true),
          ).exp,
        ],
        spacing: BistreSpacing.s8,
        max: true,
      ),
      control: actions.isEmpty
          ? const SizedBox.shrink()
          : bistreWrap(actions, spacing: 6, runSpacing: 4, center: true),
    );
    return DecoratedBox(
      decoration: BoxDecoration(
        color: bg,
        border: wrapErrorInSurface
            ? Border.all(color: hairline)
            : Border(
                top: BorderSide(color: hairline),
                bottom: BorderSide(color: hairline),
              ),
      ),
      child: Stack(
        children: [
          PositionedDirectional(
            start: 0,
            top: 0,
            bottom: 0,
            width: 2.5,
            child: ColoredBox(
              key: const ValueKey<String>('async_panel_error_rail'),
              color: theme.statusErr,
            ),
          ),
          BistreSpacing.steb(16, 12, 14, 12).pad(body),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    final loadingText =
        loadingAnnouncement ?? l10n.t(L10nKey.asyncPanelLoading);
    final defaultErrorText =
        errorMessage ?? l10n.t(L10nKey.asyncPanelLoadFailed);

    Widget withTopSlot(Widget slot, T data) => LayoutBuilder(
      builder: (context, constraints) {
        final body = builder(context, data);
        return bistreColumn([
          slot,
          constraints.hasBoundedHeight && body is! Flexible
              ? body.flexible
              : body,
        ]);
      },
    );

    final (announcement, content) = switch (state) {
      AsyncPanelLoading<T>() => (
        loadingText,
        loadingBuilder?.call(context) ??
            BistreSpacing.xy(BistreSpacing.s16, BistreSpacing.s16).pad(
              bistreColumn([
                FolioProgressBar(
                  progress: null,
                  reduceMotionOverride: reduceMotionOverride,
                  semanticsLabel: loadingText,
                ),
                FolioLoadingShimmer(
                  lines: skeletonLines,
                  variant: skeletonVariant,
                  reduceMotionOverride: reduceMotionOverride,
                ),
              ], spacing: BistreSpacing.s12),
            ),
      ),
      AsyncPanelRefreshing<T>(:final data) => (
        loadingText,
        withTopSlot(
          FolioProgressBar(
            progress: null,
            reduceMotionOverride: reduceMotionOverride,
            semanticsLabel: loadingText,
          ),
          data,
        ),
      ),
      AsyncPanelReady<T>(:final data) => (
        '',
        withTopSlot(const SizedBox(height: _kProgressSlotHeight), data),
      ),
      AsyncPanelEmpty<T>() => (emptyAnnouncement ?? '', emptyBuilder(context)),
      AsyncPanelError<T>(:final message) => (
        errorAnnouncement ?? message ?? defaultErrorText,
        _buildError(context, theme, l10n, message ?? defaultErrorText),
      ),
    };

    return Stack(
      fit: StackFit.passthrough,
      children: [
        content,
        PositionedDirectional(
          top: 0,
          start: 0,
          child: BistreLiveStatus.announcer(announcement: announcement),
        ),
      ],
    );
  }
}
