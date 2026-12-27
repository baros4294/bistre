import 'package:flutter/widgets.dart';

import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../controls/bistre_status_mark.dart';
import '../motion/bistre_motion_widgets.dart';
import '../theme/bistre_theme.dart';
import 'async_panel_state.dart';
import 'bistre_live_status.dart';
import 'ink_primitives.dart';

export 'async_panel_state.dart';

/// Shared async panel renderer for [AsyncPanelState].
///
/// Renders an indeterminate [FolioProgressBar] on initial load or refresh,
/// [emptyBuilder] when settled empty, and an inline error card with a localized `Retry` button.
class FolioAsyncPanel<T> extends StatelessWidget {
  static const double _kProgressSlotHeight = 2.5;
  const FolioAsyncPanel({
    super.key,
    required this.state,
    required this.builder,
    required this.emptyBuilder,
    this.loadingBuilder,
    this.onRetry,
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
    final body = bistreRow([
      BistreStatusMark(
        shape: BistreStatusShape.triangle,
        color: theme.statusErr,
        size: 12,
        semanticsLabel: l10n.t(L10nKey.asyncPanelErrorLabel),
      ),
      const SizedBox(width: BistreSpacing.s8),
      InkText.compact(message, color: theme.inkPrimary).exp,
      if (onRetry case final retry?) ...[
        const SizedBox(width: BistreSpacing.s12),
        EngravedButton(
          key: const ValueKey<String>('async_panel_retry_button'),
          label: l10n.t(L10nKey.commonRetry),
          compact: true,
          onPressed: retry,
        ),
      ],
    ], max: true);
    return wrapErrorInSurface
        ? bistrePanel(
            theme.bgElevated,
            radius: BistreRadius.surface,
            border: theme.reducedEffects
                ? theme.borderControl
                : theme.borderHairline,
            padding: BistreSpacing.xy(BistreSpacing.s16, 14),
            child: body,
          )
        : BistreSpacing.xy(BistreSpacing.s16, 14).pad(body);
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
