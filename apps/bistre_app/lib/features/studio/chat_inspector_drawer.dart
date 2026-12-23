import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/layout/formatters.dart';
import '../../design/motion/bistre_motion_widgets.dart';
import '../../design/motion/scroll_edge_fade.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../shell/controller/folio_controller.dart';
import 'chat_inspector_parts.dart';

/// Collapsible right-side `312px` Chat Parameters & Spend Limit Inspector.
/// Scoped strictly to the active conversation (zero global settings mutations).
class ChatInspectorDrawer extends StatefulWidget {
  const ChatInspectorDrawer({super.key, required this.controller});

  final FolioController controller;

  @override
  State<ChatInspectorDrawer> createState() => _ChatInspectorDrawerState();
}

class _ChatInspectorDrawerState extends State<ChatInspectorDrawer> {
  final TextEditingController _promptCtrl = TextEditingController();
  final TextEditingController _chatLimitCtrl = TextEditingController();
  final FocusNode _promptFocus = FocusNode(), _chatLimitFocus = FocusNode();
  String? _syncedThreadId;
  int? _syncedChatCap;

  bool _chatLimitInvalid = false, _generationOpen = false, _actionsOpen = false;

  /// Edits typed per chat whose save is not confirmed yet. Switching chats never
  /// replaces them with an older stored value; an entry goes once the chat stores it.
  final Map<String, String> _unsavedPrompt = <String, String>{};
  static const Duration _kPromptSaveDebounce = Duration(milliseconds: 300);
  Timer? _promptDebounce;
  String? _pendingPromptTid, _pendingPromptText;
  final List<int?> _preview = <int?>[null, null, null];

  @override
  void initState() {
    super.initState();
    _syncFromThread();
    widget.controller.addListener(_syncFromThread);
  }

  void _commitPreview(
    Future<void> op,
    bool Function() matches,
    VoidCallback clear,
  ) => unawaited(
    op.whenComplete(() {
      if (mounted && matches()) setState(clear);
    }),
  );

  @override
  void dispose() {
    _flushPendingPrompt();
    widget.controller.removeListener(_syncFromThread);
    _promptCtrl.dispose();
    _promptFocus.dispose();
    _chatLimitCtrl.dispose();
    _chatLimitFocus.dispose();
    super.dispose();
  }

  static int _numericOverrideCount(EngineThread? t) => t == null
      ? 0
      : (t.temperatureMilli != null ? 1 : 0) +
            (t.maxOutputTokens != null ? 1 : 0) +
            (t.topPMilli != null ? 1 : 0);

  void _flushPendingPrompt() {
    _promptDebounce?.cancel();
    _promptDebounce = null;
    final tid = _pendingPromptTid;
    final raw = _pendingPromptText;
    _pendingPromptTid = _pendingPromptText = null;
    if (tid == null || raw == null) return;
    final trimmed = raw.trim();
    unawaited(
      widget.controller.updateActiveThreadOverrides(
        threadId: tid,
        systemPromptOverride: trimmed.isEmpty ? null : trimmed,
        clearSystemPromptOverride: trimmed.isEmpty,
      ),
    );
  }

  void _syncSpendLimitInput({required bool threadChanged}) {
    final cap = widget.controller.activeChatSpendLimitMicros;
    final capChanged = cap != _syncedChatCap;
    if (threadChanged || capChanged) {
      _syncedChatCap = cap;
      _chatLimitInvalid = false;
    }
    if (threadChanged ||
        capChanged ||
        (!_chatLimitFocus.hasFocus && !_chatLimitInvalid)) {
      final formatted = cap != null
          ? formatMicrosUsd(cap, includeSymbol: false)
          : '';
      if (_chatLimitCtrl.text != formatted &&
          !isImeComposing(_chatLimitCtrl.value)) {
        _chatLimitCtrl.text = formatted;
      }
    }
  }

  void _syncFromThread() {
    final t = widget.controller.activeThread;
    if (t == null) return;
    final storedPrompt = t.systemPromptOverride ?? '';
    if (_unsavedPrompt[t.id]?.trim() == storedPrompt) {
      _unsavedPrompt.remove(t.id);
    }
    final threadChanged = t.id != _syncedThreadId;
    _syncSpendLimitInput(threadChanged: threadChanged);
    if (!threadChanged) return;
    _flushPendingPrompt();
    _syncedThreadId = t.id;
    _actionsOpen = false;
    _generationOpen = _numericOverrideCount(t) > 0;
    _preview.fillRange(0, 3, null);
    _promptCtrl.text = _unsavedPrompt[t.id] ?? storedPrompt;
  }

  void _applyChatLimit() {
    final text = _chatLimitCtrl.text.trim();
    if (text.isEmpty) {
      if (_chatLimitInvalid) setState(() => _chatLimitInvalid = false);
      unawaited(widget.controller.setActiveChatSpendLimitMicros(null));
      return;
    }
    final parsed = FolioController.parseUsdToMicros(text);
    if (parsed == null || parsed <= 0) {
      setState(() => _chatLimitInvalid = true);
      return;
    }
    setState(() => _chatLimitInvalid = false);
    _chatLimitCtrl.text = formatMicrosUsd(parsed, includeSymbol: false);
    unawaited(widget.controller.setActiveChatSpendLimitMicros(parsed));
  }

  void _removeChatLimit() {
    setState(() => _chatLimitInvalid = false);
    _chatLimitCtrl.clear();
    unawaited(widget.controller.setActiveChatSpendLimitMicros(null));
  }

  (int, int, int, int) _usageAndPinned(
    FolioController ctrl,
    EngineThread? thread,
  ) {
    final summary = ctrl.activeThreadSummary;
    final match = summary != null && summary.threadId == thread?.id;
    var totalIn = match ? summary.totalInputTokens : 0;
    var totalOut = match ? summary.totalOutputTokens : 0;
    var totalMicros = match ? summary.settledCostMicros : 0;
    if (totalIn == 0 && totalOut == 0 && totalMicros == 0) {
      for (final n in ctrl.visibleBranchNodes) {
        final meta = n.usageMeta;
        if (meta != null) {
          totalIn += meta.inputTokens;
          totalOut += meta.outputTokens;
          totalMicros += meta.costMicros;
        }
      }
    }
    final pinnedCount = ctrl.pinnedNodes.isNotEmpty
        ? ctrl.pinnedNodes.length
        : (match ? summary.pinnedCount : 0);
    return (totalIn, totalOut, totalMicros, pinnedCount);
  }

  Widget _buildGenerationSliders(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
    EngineThread? thread,
  ) {
    final def = l10n.t(L10nKey.settingsAssistantsParamsDefault);
    final specs = [
      (
        L10nKey.settingsAssistantsTemperature,
        _preview[0] ?? thread?.temperatureMilli,
        700,
        1000.0,
        0.0,
        2.0,
        0.05,
        (int n) => ctrl.updateActiveThreadOverrides(temperatureMilli: n),
      ),
      (
        L10nKey.settingsAssistantsMaxTokens,
        _preview[1] ?? thread?.maxOutputTokens,
        4096,
        1.0,
        256.0,
        32768.0,
        256.0,
        (int n) => ctrl.updateActiveThreadOverrides(maxOutputTokens: n),
      ),
      (
        L10nKey.settingsAssistantsTopP,
        _preview[2] ?? thread?.topPMilli,
        1000,
        1000.0,
        0.1,
        1.0,
        0.05,
        (int n) => ctrl.updateActiveThreadOverrides(topPMilli: n),
      ),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 10,
      children: [
        for (var i = 0; i < specs.length; i++)
          buildInspectorSliderRow(
            theme,
            label: l10n.t(specs[i].$1),
            displayValue: specs[i].$2 == null
                ? def
                : specs[i].$4 == 1.0
                ? '${specs[i].$2}'
                : (specs[i].$2! / specs[i].$4).toStringAsFixed(2),
            value: ((specs[i].$2 ?? specs[i].$3) / specs[i].$4).clamp(
              specs[i].$5,
              specs[i].$6,
            ),
            min: specs[i].$5,
            max: specs[i].$6,
            step: specs[i].$7,
            unset: specs[i].$2 == null,
            unsetLabel: def,
            onChanged: (v) =>
                setState(() => _preview[i] = (v * specs[i].$4).round()),
            onChangeEnd: (v) {
              final next = (v * specs[i].$4).round();
              setState(() => _preview[i] = next);
              _commitPreview(
                specs[i].$8(next),
                () => _preview[i] == next,
                () => _preview[i] = null,
              );
            },
          ),
        if (thread?.hasAnyOverride == true)
          EngravedButton(
            label: l10n.t(L10nKey.chatInspectorResetParams),
            compact: true,
            onPressed: () {
              _promptDebounce?.cancel();
              _pendingPromptTid = _pendingPromptText = null;
              _preview.fillRange(0, 3, null);
              _promptCtrl.clear();
              if (_syncedThreadId case final id?) _unsavedPrompt[id] = '';
              unawaited(ctrl.resetActiveThreadOverrides());
            },
          ),
      ],
    );
  }

  Widget _buildHeader(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) => BistreSpacing.steb(16, 10, 10, 10).pad(
    Row(
      children: [
        BistreUiIcon.sliders.glyph(15, theme.accentBrass),
        const SizedBox(width: 8),
        InkText.label(
          l10n.t(L10nKey.chatInspectorTitle),
          color: theme.inkPrimary,
          isHeader: true,
        ).exp,
        bistreCloseButton(
          l10n.t(L10nKey.settingsClose),
          ctrl.toggleInspector,
          size: 14,
        ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final thread = ctrl.activeThread;
    final (totalIn, totalOut, totalMicros, pinnedCount) = _usageAndPinned(
      ctrl,
      thread,
    );
    final numericOverrides = _numericOverrideCount(thread);

    Widget disc(
      L10nKey lbl,
      bool open,
      VoidCallback onToggle,
      Widget child, [
      String? badge,
    ]) => buildInspectorDisclosure(
      theme,
      label: l10n.t(lbl),
      badge: badge,
      open: open,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      onToggle: onToggle,
      child: child,
    );
    return FolioFadeSlide(
      beginOffset: const Offset(0.04, 0),
      reduceMotionOverride: ctrl.reduceMotionOverride,
      child: SizedBox(
        width: (MediaQuery.sizeOf(context).width - 32.0).clamp(
          240.0,
          BistreSpacing.inspectorWidth,
        ),
        child: ColoredBox(
          color: theme.bgSurface,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _buildHeader(theme, l10n, ctrl),
              const FolioDivider(),
              ScrollEdgeFade.singleChild(
                fadeColor: theme.bgSurface,
                padding: const EdgeInsetsDirectional.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (pinnedCount > 0) ...[
                      Wrap(
                        spacing: BistreSpacing.s8,
                        runSpacing: BistreSpacing.s8,
                        children: [
                          EngravedButton(
                            label: l10n.t(L10nKey.chatPinnedTitle, {
                              'count': pinnedCount,
                            }),
                            compact: true,
                            leading: BistreUiIcon.pin.glyph(
                              12,
                              theme.accentBrass,
                            ),
                            onPressed: ctrl.togglePinnedPanel,
                          ),
                        ],
                      ),
                      BistreSpacing.symV(14).pad(const FolioDivider()),
                    ],
                    if (thread != null && ctrl.projects.isNotEmpty)
                      BistreSpacing.only(b: 16).pad(
                        buildInspectorProjectDropdown(
                          theme,
                          l10n,
                          ctrl,
                          thread,
                        ),
                      ),
                    InkText.caption(
                      l10n.t(L10nKey.chatInspectorOverridePrompt),
                      isHeader: true,
                    ),
                    const SizedBox(height: 6),
                    QuillInput(
                      controller: _promptCtrl,
                      focusNode: _promptFocus,
                      placeholder: l10n.t(
                        L10nKey.chatInspectorOverridePromptHint,
                      ),
                      semanticsLabel: l10n.t(
                        L10nKey.chatInspectorOverridePrompt,
                      ),
                      minLines: 3,
                      submitOnEnter: false,
                      onSubmitted: () {},
                      onChanged: (v) {
                        final id = _syncedThreadId;
                        if (id != null) _unsavedPrompt[id] = v;
                        _pendingPromptTid = id;
                        _pendingPromptText = v;
                        _promptDebounce?.cancel();
                        _promptDebounce = Timer(
                          _kPromptSaveDebounce,
                          _flushPendingPrompt,
                        );
                      },
                    ),
                    if (thread != null) ...[
                      BistreSpacing.symV(16).pad(const FolioDivider()),
                      buildInspectorUsageSpend(
                        theme,
                        l10n,
                        totalInputTokens: totalIn,
                        totalOutputTokens: totalOut,
                        totalCostMicros: totalMicros,
                        limitController: _chatLimitCtrl,
                        limitFocusNode: _chatLimitFocus,
                        hasActiveLimit: ctrl.activeChatSpendLimitMicros != null,
                        limitInvalid: _chatLimitInvalid,
                        onLimitChanged: () => _chatLimitInvalid
                            ? setState(() => _chatLimitInvalid = false)
                            : null,
                        onApplyLimit: _applyChatLimit,
                        onRemoveLimit: _removeChatLimit,
                      ),
                    ],
                    BistreSpacing.steb(0, 16, 0, 8).pad(const FolioDivider()),
                    disc(
                      L10nKey.chatInspectorGenerationParams,
                      _generationOpen,
                      () => setState(() => _generationOpen = !_generationOpen),
                      _buildGenerationSliders(theme, l10n, ctrl, thread),
                      numericOverrides > 0
                          ? l10n.t(L10nKey.chatInspectorGenerationCustomCount, {
                              'count': numericOverrides,
                            })
                          : null,
                    ),
                    const SizedBox(height: 4),
                    disc(
                      L10nKey.chatInspectorConversationActions,
                      _actionsOpen,
                      () => setState(() => _actionsOpen = !_actionsOpen),
                      buildInspectorActions(theme, l10n, ctrl),
                    ),
                  ],
                ),
              ).exp,
            ],
          ),
        ),
      ),
    );
  }
}
