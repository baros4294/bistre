import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_dropdown.dart';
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
  final FocusNode _promptFocus = FocusNode();
  final TextEditingController _chatLimitCtrl = TextEditingController();
  final FocusNode _chatLimitFocus = FocusNode();
  String? _syncedThreadId;
  int? _syncedChatCap;

  bool _chatLimitInvalid = false;
  bool _generationOpen = false;
  bool _actionsOpen = false;

  /// Clear messages was pressed once in this chat; the next press clears.
  bool _confirmClear = false;

  /// Edits typed per chat whose save is not confirmed yet. Switching chats never
  /// replaces them with an older stored value; an entry goes once the chat stores it.
  final Map<String, String> _unsavedPrompt = <String, String>{};
  static const Duration _kPromptSaveDebounce = Duration(milliseconds: 300);
  Timer? _promptDebounce;
  String? _pendingPromptTid, _pendingPromptText;
  int? _previewTempMilli, _previewMaxTok, _previewTopPMilli;

  @override
  void initState() {
    super.initState();
    _syncFromThread();
    widget.controller.addListener(_syncFromThread);
  }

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

  static int _numericOverrideCount(EngineThread? t) {
    if (t == null) return 0;
    var count = 0;
    if (t.temperatureMilli != null) count++;
    if (t.maxOutputTokens != null) count++;
    if (t.topPMilli != null) count++;
    return count;
  }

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
    _confirmClear = false;
    _actionsOpen = false;
    _generationOpen = _numericOverrideCount(t) > 0;
    _previewTempMilli = _previewMaxTok = _previewTopPMilli = null;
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

  Widget _buildProjectDropdown(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
    EngineThread thread,
  ) {
    final selectedId = ctrl.projectOf(thread)?.id ?? '';
    final options = <BistreDropdownOption<String>>[
      BistreDropdownOption<String>(
        value: '',
        label: l10n.t(L10nKey.chatInspectorNoProject),
      ),
      for (final p in ctrl.projects)
        BistreDropdownOption<String>(
          value: p.id,
          label: p.name,
          leading: BistreIcon(
            BistreUiIcon.folder,
            size: 13,
            color: selectedId == p.id ? theme.accentBrass : theme.inkMuted,
          ),
        ),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkText(
          l10n.t(L10nKey.chatInspectorProject),
          role: InkTextRole.captionMeta,
        ),
        const SizedBox(height: 6),
        BistreDropdown<String>(
          options: options,
          selected: selectedId,
          semanticsLabel: l10n.t(L10nKey.chatInspectorProject),
          alignStart: true,
          expand: true,
          minMenuWidth: 240,
          onSelected: (id) => unawaited(
            ctrl.moveThreadToProject(thread.id, id.isEmpty ? null : id),
          ),
        ),
      ],
    );
  }

  Widget _buildGenerationSliders(
    BistreLocalizationController l10n,
    FolioController ctrl,
    EngineThread? thread,
  ) {
    final tempMilli = _previewTempMilli ?? thread?.temperatureMilli;
    final maxTok = _previewMaxTok ?? thread?.maxOutputTokens;
    final topPMilli = _previewTopPMilli ?? thread?.topPMilli;
    final defaultLabel = l10n.t(L10nKey.settingsAssistantsParamsDefault);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InspectorSliderRow(
          label: l10n.t(L10nKey.settingsAssistantsTemperature),
          displayValue: tempMilli != null
              ? (tempMilli / 1000.0).toStringAsFixed(2)
              : defaultLabel,
          value: (tempMilli ?? 700) / 1000.0,
          min: 0.0,
          max: 2.0,
          step: 0.05,
          unset: tempMilli == null,
          unsetLabel: defaultLabel,
          onChanged: (v) =>
              setState(() => _previewTempMilli = (v * 1000).round()),
          onChangeEnd: (v) {
            _previewTempMilli = null;
            unawaited(
              ctrl.updateActiveThreadOverrides(
                temperatureMilli: (v * 1000).round(),
              ),
            );
          },
        ),
        const SizedBox(height: 10),
        InspectorSliderRow(
          label: l10n.t(L10nKey.settingsAssistantsMaxTokens),
          displayValue: maxTok != null ? maxTok.toString() : defaultLabel,
          value: (maxTok ?? 4096).toDouble().clamp(256, 32768),
          min: 256,
          max: 32768,
          step: 256,
          unset: maxTok == null,
          unsetLabel: defaultLabel,
          onChanged: (v) => setState(() => _previewMaxTok = v.round()),
          onChangeEnd: (v) {
            _previewMaxTok = null;
            unawaited(
              ctrl.updateActiveThreadOverrides(maxOutputTokens: v.round()),
            );
          },
        ),
        const SizedBox(height: 10),
        InspectorSliderRow(
          label: l10n.t(L10nKey.settingsAssistantsTopP),
          displayValue: topPMilli != null
              ? (topPMilli / 1000.0).toStringAsFixed(2)
              : defaultLabel,
          value: (topPMilli ?? 1000) / 1000.0,
          min: 0.1,
          max: 1.0,
          step: 0.05,
          unset: topPMilli == null,
          unsetLabel: defaultLabel,
          onChanged: (v) =>
              setState(() => _previewTopPMilli = (v * 1000).round()),
          onChangeEnd: (v) {
            _previewTopPMilli = null;
            unawaited(
              ctrl.updateActiveThreadOverrides(topPMilli: (v * 1000).round()),
            );
          },
        ),
        if (thread?.hasAnyOverride == true) ...[
          const SizedBox(height: 10),
          EngravedButton(
            label: l10n.t(L10nKey.chatInspectorResetParams),
            compact: true,
            onPressed: () {
              _promptDebounce?.cancel();
              _pendingPromptTid = _pendingPromptText = null;
              _previewTempMilli = _previewMaxTok = _previewTopPMilli = null;
              _promptCtrl.clear();
              final id = _syncedThreadId;
              if (id != null) _unsavedPrompt[id] = '';
              unawaited(ctrl.resetActiveThreadOverrides());
            },
          ),
        ],
      ],
    );
  }

  Widget _buildHeader(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) => Padding(
    padding: const EdgeInsetsDirectional.fromSTEB(16, 10, 10, 10),
    child: Row(
      children: [
        BistreIcon(BistreUiIcon.sliders, size: 15, color: theme.accentBrass),
        const SizedBox(width: 8),
        Expanded(
          child: InkText(
            l10n.t(L10nKey.chatInspectorTitle),
            role: InkTextRole.labelStrong,
            color: theme.inkPrimary,
          ),
        ),
        BistreIconButton(
          icon: BistreUiIcon.close,
          size: 14,
          dimension: 28,
          semanticsLabel: l10n.t(L10nKey.settingsClose),
          onPressed: ctrl.toggleInspector,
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

    return FolioFadeSlide(
      beginOffset: const Offset(0.04, 0),
      fade: false,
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
              Expanded(
                child: ScrollEdgeFade.singleChild(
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
                              label: l10n.t(
                                L10nKey.chatPinnedTitle,
                                <String, Object?>{'count': pinnedCount},
                              ),
                              compact: true,
                              leading: BistreIcon(
                                BistreUiIcon.pin,
                                size: 12,
                                color: theme.accentBrass,
                              ),
                              onPressed: ctrl.togglePinnedPanel,
                            ),
                          ],
                        ),
                        const SizedBox(height: 14),
                        const FolioDivider(),
                        const SizedBox(height: 14),
                      ],
                      if (thread != null && ctrl.projects.isNotEmpty) ...[
                        _buildProjectDropdown(theme, l10n, ctrl, thread),
                        const SizedBox(height: 16),
                      ],
                      InkText(
                        l10n.t(L10nKey.chatInspectorOverridePrompt),
                        role: InkTextRole.captionMeta,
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
                        const SizedBox(height: 16),
                        const FolioDivider(),
                        const SizedBox(height: 16),
                        InspectorUsageSpendSection(
                          totalInputTokens: totalIn,
                          totalOutputTokens: totalOut,
                          totalCostMicros: totalMicros,
                          limitController: _chatLimitCtrl,
                          limitFocusNode: _chatLimitFocus,
                          hasActiveLimit:
                              ctrl.activeChatSpendLimitMicros != null,
                          limitInvalid: _chatLimitInvalid,
                          onLimitChanged: () {
                            if (_chatLimitInvalid) {
                              setState(() => _chatLimitInvalid = false);
                            }
                          },
                          onApplyLimit: _applyChatLimit,
                          onRemoveLimit: _removeChatLimit,
                        ),
                      ],
                      const SizedBox(height: 16),
                      const FolioDivider(),
                      const SizedBox(height: 8),
                      InspectorDisclosureSection(
                        label: l10n.t(L10nKey.chatInspectorGenerationParams),
                        badge: numericOverrides > 0
                            ? l10n.t(
                                L10nKey.chatInspectorGenerationCustomCount,
                                <String, Object?>{'count': numericOverrides},
                              )
                            : null,
                        open: _generationOpen,
                        reduceMotionOverride: ctrl.reduceMotionOverride,
                        onToggle: () =>
                            setState(() => _generationOpen = !_generationOpen),
                        child: _buildGenerationSliders(l10n, ctrl, thread),
                      ),
                      const SizedBox(height: 4),
                      InspectorDisclosureSection(
                        label: l10n.t(L10nKey.chatInspectorConversationActions),
                        open: _actionsOpen,
                        reduceMotionOverride: ctrl.reduceMotionOverride,
                        onToggle: () =>
                            setState(() => _actionsOpen = !_actionsOpen),
                        child: InspectorActionsSection(
                          controller: ctrl,
                          confirmClear: _confirmClear,
                          onPressClear: () {
                            if (!_confirmClear) {
                              setState(() => _confirmClear = true);
                              return;
                            }
                            setState(() => _confirmClear = false);
                            unawaited(ctrl.clearActiveMessages());
                          },
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
