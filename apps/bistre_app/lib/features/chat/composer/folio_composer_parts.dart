import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_status_mark.dart'
    show buildBannerIconBadge;
import '../../../design/layout/label_control_layout.dart';
import '../../../design/motion/bistre_motion_widgets.dart'
    show FolioProgressBar;
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../../shell/controller/mcp_permission_helpers.dart'
    show setMcpToolEnabledFromContext;
import 'composer_slash_commands.dart';
import 'composer_toolbar_layout.dart';
import 'context_gauge_ring.dart';
import 'media_options_control.dart';

export 'composer_slash_commands.dart'
    show flushImeComposition, runComposerArgumentCommand;
export 'composer_trigger_catalog.dart'
    show buildComposerTriggerItems, buildComposerTriggerResult;

/// Bottom composer controls, measured rather than guessed (any locale, any text size). The
/// first form that fits in one row wins:
/// 0. full labels and context ring numbers;
/// 1. full labels and the context ring without its numbers (they stay in its hover card);
/// 2. compact icon-only chips and the label-less ring, then two rows (or two rows on
///    phones while a reply streams: Stop / Queue / Steer).
class ComposerToolbar extends StatefulWidget {
  const ComposerToolbar({
    super.key,
    required this.measureKey,
    required this.leading,
    required this.trailing,
    required this.gauge,
    this.minHeight = 36,
  });

  final Object measureKey;
  final List<Widget> Function(bool compact) leading;
  final List<Widget> Function(bool compact) trailing;
  final Widget Function(bool compact) gauge;
  final double minHeight;

  @override
  State<ComposerToolbar> createState() => _ComposerToolbarState();
}

class _ComposerToolbarState extends State<ComposerToolbar> {
  static const int _measuredForms = 2;
  static const int _maxKeys = 8;

  final Map<Object, List<double?>> _needs = <Object, List<double?>>{};
  double _width = double.infinity;
  bool? _cachedCompact;
  Widget? _cachedLeading;
  Widget? _cachedTrailing;

  @override
  void didUpdateWidget(covariant ComposerToolbar oldWidget) {
    super.didUpdateWidget(oldWidget);
    _cachedCompact = null;
    _cachedLeading = null;
    _cachedTrailing = null;
  }

  List<double?> get _need {
    if (_needs.length >= _maxKeys && !_needs.containsKey(widget.measureKey)) {
      _needs.clear();
    }
    return _needs.putIfAbsent(
      widget.measureKey,
      () => List<double?>.filled(_measuredForms, null),
    );
  }

  int get _form {
    final i = _need.indexWhere((w) => w == null || _width >= w);
    return i < 0 ? _measuredForms : i;
  }

  void _onMeasured(double need, double width) {
    final form = _form;
    _width = width;
    if (form < _measuredForms) _need[form] = need;
    if (_form == form) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) setState(() {});
    });
  }

  @override
  Widget build(BuildContext context) {
    final form = _form, compact = form >= 2;
    if (_cachedCompact != compact ||
        _cachedLeading == null ||
        _cachedTrailing == null) {
      Widget wrap(List<Widget> c, [WrapAlignment a = WrapAlignment.start]) =>
          bistreWrap(
            c,
            runSpacing: BistreSpacing.s4,
            alignment: a,
            center: true,
          );
      _cachedCompact = compact;
      _cachedLeading = wrap(widget.leading(compact));
      _cachedTrailing = wrap(widget.trailing(compact), WrapAlignment.end);
    }
    return FocusTraversalGroup(
      child: ComposerToolbarLayout(
        minHeight: widget.minHeight,
        onMeasured: _onMeasured,
        leading: _cachedLeading!,
        gauge: widget.gauge(form >= 1),
        trailing: _cachedTrailing!,
      ),
    );
  }
}

/// Backoff notice with countdown, plain reason, and an inline trailing `Retry now`.
/// The 1 s ticker updates a narrow [ValueNotifier] so icon and button widgets never rebuild.
class ComposerBackoffNotice extends StatefulWidget {
  const ComposerBackoffNotice({
    super.key,
    required this.retryAt,
    required this.onRetryNow,
    this.attempt,
    this.reasonDetail,
    this.reduceMotionOverride = false,
  });

  final DateTime retryAt;
  final int? attempt;
  final VoidCallback onRetryNow;
  final String? reasonDetail;
  final bool reduceMotionOverride;

  @override
  State<ComposerBackoffNotice> createState() => _ComposerBackoffNoticeState();
}

class _ComposerBackoffNoticeState extends State<ComposerBackoffNotice> {
  final ValueNotifier<int> _seconds = ValueNotifier<int>(0);
  Timer? _ticker;
  int _totalSeconds = 1;

  @override
  void initState() {
    super.initState();
    _startTicker();
  }

  @override
  void didUpdateWidget(ComposerBackoffNotice oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.retryAt != widget.retryAt) _startTicker();
  }

  void _startTicker() {
    _ticker?.cancel();
    final ms = widget.retryAt.difference(DateTime.now()).inMilliseconds;
    final secs = ms <= 0 ? 0 : (ms + 999) ~/ 1000;
    _totalSeconds = math.max(1, secs);
    _seconds.value = secs;
    if (secs <= 0) return;
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      final next = _seconds.value > 0 ? _seconds.value - 1 : 0;
      _seconds.value = next;
      if (next == 0) _ticker?.cancel();
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    _seconds.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final isRtl = Directionality.of(context) == TextDirection.rtl;
    final detail = widget.reasonDetail?.trim() ?? '';
    final bg = theme.bgElevated;
    final accent = BistreAccentOption.readableInk(
      theme.statusWarn,
      <Color>[bg, theme.bgCanvas],
      theme.inkPrimary,
      minRatio: theme.reducedEffects ? 7.0 : 4.5,
    );
    final hairline = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    return DecoratedBox(
      key: const Key('backoff_notice_surface'),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BistreRadius.card,
        border: Border.all(color: hairline),
      ),
      child: ClipRRect(
        borderRadius: BistreRadius.card,
        child: bistreColumn([
          BistreSpacing.steb(12, 8, 10, 8).pad(
            bistreRow(
              [
                buildBannerIconBadge(
                  theme,
                  icon: BistreUiIcon.refresh,
                  color: accent,
                ),
                LabelControlLayout(
                  gap: BistreSpacing.s8,
                  label: Semantics(
                    liveRegion: true,
                    child: bistreColumn([
                      ValueListenableBuilder<int>(
                        valueListenable: _seconds,
                        builder: (_, secs, _) {
                          final raw = l10n.formatDuration(secs * 1000);
                          return InkText.caption(
                            l10n.t(
                              widget.attempt == null
                                  ? L10nKey.chatBackoffNotice
                                  : L10nKey.chatBackoffNoticeAttempt,
                              {
                                'duration': isRtl ? l10n.isolateLtr(raw) : raw,
                                'attempt': ?widget.attempt,
                              },
                            ),
                            color: theme.inkPrimary,
                            fontWeight: FontWeight.w500,
                            tabularFigures: true,
                          );
                        },
                      ),
                      if (detail.isNotEmpty)
                        InkText.caption(
                          l10n.tRawKey(detail),
                          color: theme.inkSecondary,
                          singleLine: true,
                        ),
                    ], start: true),
                  ),
                  control: EngravedButton(
                    label: l10n.t(L10nKey.chatActionRetryNow),
                    primary: true,
                    compact: true,
                    onPressed: widget.onRetryNow,
                  ),
                ).exp,
              ],
              spacing: 10,
              max: true,
            ),
          ),
          RepaintBoundary(
            child: ValueListenableBuilder<int>(
              valueListenable: _seconds,
              builder: (_, secs, _) => FolioProgressBar(
                progress: (secs / _totalSeconds).clamp(0.0, 1.0),
                color: accent,
                height: 2,
                borderless: true,
                reduceMotionOverride: widget.reduceMotionOverride,
              ),
            ),
          ),
        ]),
      ),
    );
  }
}

/// Runs the slash command [token] (or inserts the skill it names).
void runComposerSlashCommand({
  required String token,
  required FolioController ctrl,
  required TextEditingController textController,
  required FocusNode focusNode,
  required BistreLocalizationController l10n,
  required bool Function() isMounted,
}) {
  if (const {'/btw', '/guide', '/draft'}.contains(token) ||
      isSlashSettingVerb(ctrl, token)) {
    textController.setTextCollapsed('$token ');
  } else {
    unawaited(
      runComposerArgumentCommand(
        text: token,
        ctrl: ctrl,
        textController: textController,
        l10n: l10n,
        clearSentText: (_) => textController.clear(),
        isMounted: isMounted,
      ),
    );
  }
  focusNode.requestFocus();
}

/// Types the clipboard's text at the cursor, unless it became attachments.
Future<void> pasteIntoComposer(
  FolioController ctrl,
  BistreLocalizationController l10n,
  TextEditingController textController,
  bool Function() isMounted,
  ValueChanged<String> onTextChanged,
) async {
  final targetThreadId = ctrl.activeThread?.id, targetEpoch = ctrl.draftEpoch;
  final text = await ctrl.attachmentController.takeComposerPaste(
    textFileName: l10n.t(L10nKey.composerPastedTextName),
    imageFileName: l10n.t(L10nKey.composerPastedImageName),
  );
  if (text == null ||
      text.isEmpty ||
      !canApplyAsyncComposerInsert(
        ctrl,
        textController,
        isMounted,
        targetThreadId,
        targetEpoch,
        requireEmpty: false,
      )) {
    return;
  }
  textController.setTextCollapsed(text, atCursor: true);
  onTextChanged(textController.text);
}

/// Builds the Media format control when the active model exposes media options.
Widget? buildComposerMediaControl(
  FolioController ctrl,
  EngineModelCatalogInfo? info, {
  required bool compact,
}) => info != null && info.hasMediaChoices
    ? MediaOptionsControl(
        compact: compact,
        info: info,
        value: ctrl.mediaOptions,
        reduceMotionOverride: ctrl.reduceMotionOverride,
        onChanged: (v) => unawaited(ctrl.setMediaOptions(v)),
      )
    : null;

/// Optional composer controls driven by the active model's catalog entry.
List<Widget> buildComposerModelControls(
  FolioController ctrl,
  EngineModelCatalogInfo? info, {
  required bool compact,
}) => <Widget>[?buildComposerMediaControl(ctrl, info, compact: compact)];

const int _kDefaultKeepRecentTurns = 4;

/// Builds the composer's [ContextGaugeRing] wired to live breakdown updates and MCP toggles.
Widget buildComposerContextGauge(
  FolioController ctrl, {
  required bool compact,
  required bool overLimit,
  required String Function() draftText,
}) {
  final canShorten =
      ctrl.visibleBranchNodes.where((n) => n.role == 'user').length >
      _kDefaultKeepRecentTurns;
  final activeThreadId = ctrl.activeThread?.id;
  return ValueListenableBuilder<EngineContextBreakdown>(
    valueListenable: ctrl.contextBreakdown,
    builder: (context, usage, _) => ContextGaugeRing(
      usage: usage,
      limitTokens: ctrl.activeContextLimitOrFetch,
      size: compact ? 16 : 18,
      sessionSpendMicros: ctrl.activeThreadSpendMicros,
      uploadedFilesCount: ctrl.attachments.length,
      showLabel: !compact,
      overLimit: overLimit,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      loadWithDraft: () =>
          ctrl.threadBranchController.contextBreakdownWithDraft(draftText()),
      onShorten: canShorten
          ? () async {
              await ctrl.threadBranchController.compactActiveThread();
            }
          : null,
      onOpenPrices: () => ctrl.openSettings(SettingsTab.trust),
      skillsState: ctrl.memoryCronController.skillsState,
      onToggleMcpTool: (s, t, e) => setMcpToolEnabledFromContext(ctrl, s, t, e),
      onToggleSkill: activeThreadId == null
          ? null
          : (slug, enabled) => ctrl.memoryCronController.setSkillEnabled(
              slug: slug,
              enabled: enabled,
              threadId: activeThreadId,
            ),
    ),
  );
}
