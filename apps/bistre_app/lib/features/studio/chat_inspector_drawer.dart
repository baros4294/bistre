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
import '../chat/composer/thinking_control.dart';
import '../settings/providers/model_picker_field.dart';
import '../shell/controller/folio_controller.dart';
import 'chat_inspector_parts.dart';

/// Collapsible right-side `312px` Chat Parameters & Export Inspector.
/// Closed by default so the main reading canvas stays completely distraction-free.
class ChatInspectorDrawer extends StatefulWidget {
  const ChatInspectorDrawer({super.key, required this.controller});

  final FolioController controller;

  @override
  State<ChatInspectorDrawer> createState() => _ChatInspectorDrawerState();
}

class _ChatInspectorDrawerState extends State<ChatInspectorDrawer> {
  final TextEditingController _promptCtrl = TextEditingController();
  final FocusNode _promptFocus = FocusNode();
  final TextEditingController _modelOverrideCtrl = TextEditingController();
  final FocusNode _modelOverrideFocus = FocusNode();
  String? _syncedThreadId;

  /// Clear messages was pressed once in this chat; the next press clears.
  bool _confirmClear = false;

  /// Edits typed per chat whose save is not confirmed yet. Switching chats never
  /// replaces them with an older stored value; an entry goes once the chat stores it.
  final Map<String, String> _unsavedPrompt = <String, String>{};
  final Map<String, String> _unsavedModel = <String, String>{};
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
    _modelOverrideCtrl.dispose();
    _modelOverrideFocus.dispose();
    super.dispose();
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

  void _syncFromThread() {
    final t = widget.controller.activeThread;
    if (t == null) return;
    final storedPrompt = t.systemPromptOverride ?? '';
    final storedModel = t.modelIdOverride ?? '';
    if (_unsavedPrompt[t.id]?.trim() == storedPrompt) {
      _unsavedPrompt.remove(t.id);
    }
    if (_unsavedModel[t.id]?.trim() == storedModel) _unsavedModel.remove(t.id);
    if (t.id == _syncedThreadId) return;
    _flushPendingPrompt();
    _syncedThreadId = t.id;
    _confirmClear = false;
    _previewTempMilli = _previewMaxTok = _previewTopPMilli = null;
    _promptCtrl.text = _unsavedPrompt[t.id] ?? storedPrompt;
    _modelOverrideCtrl.text = _unsavedModel[t.id] ?? storedModel;
  }

  void _noteUnsaved(Map<String, String> edits, String text) {
    final id = _syncedThreadId;
    if (id != null) edits[id] = text;
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final thread = ctrl.activeThread;

    final tempMilli = _previewTempMilli ?? thread?.temperatureMilli;
    final maxTok = _previewMaxTok ?? thread?.maxOutputTokens;
    final topPMilli = _previewTopPMilli ?? thread?.topPMilli;

    // Prefer lightweight SQLite thread summary (`A-076`) when loaded for full-thread accuracy
    // even on windowed chats; fall back to summing loaded visible branch nodes.
    final summary = ctrl.activeThreadSummary;
    var totalIn = summary != null && summary.threadId == thread?.id
        ? summary.totalInputTokens
        : 0;
    var totalOut = summary != null && summary.threadId == thread?.id
        ? summary.totalOutputTokens
        : 0;
    var totalMicros = summary != null && summary.threadId == thread?.id
        ? summary.settledCostMicros
        : 0;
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
        : (summary != null && summary.threadId == thread?.id
              ? summary.pinnedCount
              : 0);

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
              Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(16, 10, 10, 10),
                child: Row(
                  children: [
                    BistreIcon(
                      BistreUiIcon.sliders,
                      size: 15,
                      color: theme.accentBrass,
                    ),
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
              ),
              const FolioDivider(),
              Expanded(
                child: ScrollEdgeFade(
                  fadeColor: theme.bgSurface,
                  child: SingleChildScrollView(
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
                          InkText(
                            l10n.t(L10nKey.chatInspectorProject),
                            role: InkTextRole.captionMeta,
                            color: theme.inkMuted,
                          ),
                          const SizedBox(height: 6),
                          InspectorOverrideChoiceList<EngineProject>(
                            items: ctrl.projects,
                            idOf: (p) => p.id,
                            labelOf: (p) => p.name,
                            selectedId: ctrl.projectOf(thread)?.id,
                            noneLabel: l10n.t(L10nKey.chatInspectorNoProject),
                            noneIcon: BistreUiIcon.chat,
                            leadingOf: (p, sel) => BistreIcon(
                              BistreUiIcon.folder,
                              size: 14,
                              color: sel ? theme.accentBrass : theme.inkMuted,
                            ),
                            onSelect: (id) => unawaited(
                              ctrl.moveThreadToProject(thread.id, id),
                            ),
                          ),
                          const SizedBox(height: 16),
                        ],
                        // Provider override
                        InkText(
                          l10n.t(L10nKey.settingsAssistantsDefaultProvider),
                          role: InkTextRole.captionMeta,
                          color: theme.inkMuted,
                        ),
                        const SizedBox(height: 6),
                        InspectorOverrideChoiceList<EngineProvider>(
                          items: ctrl.providers,
                          idOf: (p) => p.id,
                          labelOf: (p) => p.name,
                          selectedId: thread?.providerIdOverride,
                          noneLabel: l10n.t(
                            L10nKey.settingsAssistantsUseGlobalDefault,
                          ),
                          noneIcon: BistreUiIcon.assistant,
                          leadingOf: (p, _) => LabIcon(
                            iconSlug: p.iconSlug,
                            customIconPath: p.customIconPath,
                            dialect: p.dialect,
                            providerName: p.name,
                            size: 14,
                          ),
                          onSelect: (pid) {
                            if (pid == null) {
                              unawaited(
                                ctrl.updateActiveThreadOverrides(
                                  clearProviderOverride: true,
                                ),
                              );
                            } else {
                              unawaited(
                                ctrl.updateActiveThreadOverrides(
                                  providerIdOverride: pid,
                                ),
                              );
                            }
                          },
                        ),
                        const SizedBox(height: 16),

                        // Model override
                        InkText(
                          l10n.t(L10nKey.providerFieldModel),
                          role: InkTextRole.captionMeta,
                          color: theme.inkMuted,
                        ),
                        const SizedBox(height: 6),
                        ModelPickerField(
                          controller: ctrl,
                          providerId: ctrl.activeProvider?.id ?? '',
                          textController: _modelOverrideCtrl,
                          focusNode: _modelOverrideFocus,
                          placeholder: ctrl.activeModelId.isNotEmpty
                              ? ctrl.activeModelId
                              : l10n.t(L10nKey.providerFieldModelPlaceholder),
                          onSelectedModel: (v) {
                            _noteUnsaved(_unsavedModel, v);
                            final trimmed = v.trim();
                            unawaited(
                              ctrl.updateActiveThreadOverrides(
                                modelIdOverride: trimmed.isEmpty
                                    ? null
                                    : trimmed,
                                clearModelOverride: trimmed.isEmpty,
                              ),
                            );
                          },
                        ),
                        const SizedBox(height: 16),

                        // System prompt override
                        InkText(
                          l10n.t(L10nKey.chatInspectorOverridePrompt),
                          role: InkTextRole.captionMeta,
                          color: theme.inkMuted,
                        ),
                        const SizedBox(height: 6),
                        QuillInput(
                          controller: _promptCtrl,
                          focusNode: _promptFocus,
                          placeholder: l10n.t(
                            L10nKey.chatInspectorOverridePromptHint,
                          ),
                          minLines: 3,
                          submitOnEnter: false,
                          onSubmitted: () {},
                          onChanged: (v) {
                            _noteUnsaved(_unsavedPrompt, v);
                            _pendingPromptTid = _syncedThreadId;
                            _pendingPromptText = v;
                            _promptDebounce?.cancel();
                            _promptDebounce = Timer(
                              _kPromptSaveDebounce,
                              _flushPendingPrompt,
                            );
                          },
                        ),
                        const SizedBox(height: 18),

                        InspectorSliderRow(
                          label: l10n.t(L10nKey.settingsAssistantsTemperature),
                          displayValue: tempMilli != null
                              ? (tempMilli / 1000.0).toStringAsFixed(2)
                              : l10n.t(L10nKey.settingsAssistantsParamsDefault),
                          value: (tempMilli ?? 700) / 1000.0,
                          min: 0.0,
                          max: 2.0,
                          step: 0.05,
                          unset: tempMilli == null,
                          unsetLabel: l10n.t(
                            L10nKey.settingsAssistantsParamsDefault,
                          ),
                          onChanged: (v) => setState(
                            () => _previewTempMilli = (v * 1000).round(),
                          ),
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
                          displayValue: maxTok != null
                              ? maxTok.toString()
                              : l10n.t(L10nKey.settingsAssistantsParamsDefault),
                          value: (maxTok ?? 4096).toDouble().clamp(256, 32768),
                          min: 256,
                          max: 32768,
                          step: 256,
                          unset: maxTok == null,
                          unsetLabel: l10n.t(
                            L10nKey.settingsAssistantsParamsDefault,
                          ),
                          onChanged: (v) =>
                              setState(() => _previewMaxTok = v.round()),
                          onChangeEnd: (v) {
                            _previewMaxTok = null;
                            unawaited(
                              ctrl.updateActiveThreadOverrides(
                                maxOutputTokens: v.round(),
                              ),
                            );
                          },
                        ),
                        const SizedBox(height: 10),
                        InspectorSliderRow(
                          label: l10n.t(L10nKey.settingsAssistantsTopP),
                          displayValue: topPMilli != null
                              ? (topPMilli / 1000.0).toStringAsFixed(2)
                              : l10n.t(L10nKey.settingsAssistantsParamsDefault),
                          value: (topPMilli ?? 1000) / 1000.0,
                          min: 0.1,
                          max: 1.0,
                          step: 0.05,
                          unset: topPMilli == null,
                          unsetLabel: l10n.t(
                            L10nKey.settingsAssistantsParamsDefault,
                          ),
                          onChanged: (v) => setState(
                            () => _previewTopPMilli = (v * 1000).round(),
                          ),
                          onChangeEnd: (v) {
                            _previewTopPMilli = null;
                            unawaited(
                              ctrl.updateActiveThreadOverrides(
                                topPMilli: (v * 1000).round(),
                              ),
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
                              _previewTempMilli = _previewMaxTok =
                                  _previewTopPMilli = null;
                              _promptCtrl.clear();
                              _modelOverrideCtrl.clear();
                              _noteUnsaved(_unsavedPrompt, '');
                              _noteUnsaved(_unsavedModel, '');
                              unawaited(ctrl.resetActiveThreadOverrides());
                            },
                          ),
                        ],

                        const SizedBox(height: 18),
                        const FolioDivider(),
                        const SizedBox(height: 14),

                        // Global setting separated from per-chat overrides above.
                        Row(
                          children: [
                            Expanded(
                              child: InkText(
                                l10n.t(
                                  L10nKey.settingsDefaultModelsGlobalHeading,
                                ),
                                role: InkTextRole.captionMeta,
                                color: theme.inkMuted,
                              ),
                            ),
                            WaxSealBadge(
                              label: l10n.t(
                                L10nKey.settingsAssistantToolsInherit,
                              ),
                              status: WaxSealStatus.neutral,
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Row(
                          children: [
                            Expanded(
                              child: InkText(
                                l10n.t(L10nKey.chatReasoningEffort),
                                role: InkTextRole.captionMeta,
                                color: theme.inkSecondary,
                              ),
                            ),
                            if (isExplicitThinkingValue(
                              ctrl.settings.reasoningEffort,
                            ))
                              InkText(
                                thinkingDisplayLabel(
                                  l10n,
                                  ctrl.settings.reasoningEffort,
                                ),
                                role: InkTextRole.captionMeta,
                                color: theme.accentBrass,
                              ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        ThinkingEffortPicker(
                          value: ctrl.settings.reasoningEffort,
                          reduceMotionOverride: ctrl.reduceMotionOverride,
                          disabledLevels: ctrl.disabledThinkingLevels,
                          onChanged: (effort) =>
                              unawaited(ctrl.setReasoningEffort(effort)),
                        ),
                        const SizedBox(height: 14),
                        const FolioDivider(),
                        const SizedBox(height: 14),
                        EngravedButton(
                          label: l10n.t(L10nKey.chatCompactAction),
                          compact: true,
                          leading: BistreIcon(
                            BistreUiIcon.document,
                            size: 13,
                            color: theme.inkSecondary,
                          ),
                          onPressed:
                              !ctrl.isStreaming &&
                                  ctrl.visibleBranchNodes.length > 4
                              ? () => unawaited(ctrl.compactActiveThread())
                              : null,
                        ),
                        const SizedBox(height: 8),
                        EngravedButton(
                          label: l10n.t(L10nKey.chatInspectorSummarizeNewChat),
                          compact: true,
                          leading: BistreIcon(
                            BistreUiIcon.newChat,
                            size: 13,
                            color: theme.inkSecondary,
                          ),
                          onPressed:
                              !ctrl.isStreaming &&
                                  ctrl.visibleBranchNodes.isNotEmpty
                              ? () => unawaited(ctrl.summarizeIntoNewChat())
                              : null,
                        ),
                        const SizedBox(height: 8),
                        // Clearing cannot be undone: the first press asks, the second clears.
                        EngravedButton(
                          label: l10n.t(
                            _confirmClear
                                ? L10nKey.chatInspectorClearConfirm
                                : L10nKey.chatInspectorClearMessages,
                          ),
                          compact: true,
                          leading: BistreIcon(
                            BistreUiIcon.trash,
                            size: 13,
                            color: _confirmClear
                                ? theme.statusErr
                                : theme.inkSecondary,
                          ),
                          onPressed:
                              !ctrl.isStreaming &&
                                  ctrl.visibleBranchNodes.isNotEmpty
                              ? () {
                                  if (!_confirmClear) {
                                    setState(() => _confirmClear = true);
                                    return;
                                  }
                                  setState(() => _confirmClear = false);
                                  unawaited(ctrl.clearActiveMessages());
                                }
                              : null,
                        ),

                        const SizedBox(height: 20),
                        const FolioDivider(),
                        const SizedBox(height: 16),

                        // Export section
                        InkText(
                          l10n.t(L10nKey.chatInspectorExportSection),
                          role: InkTextRole.captionMeta,
                          color: theme.inkMuted,
                        ),
                        const SizedBox(height: 10),
                        _exportBtn(
                          l10n,
                          ctrl,
                          'markdown',
                          L10nKey.chatInspectorExportMd,
                          BistreUiIcon.exportIcon,
                        ),
                        const SizedBox(height: 8),
                        _exportBtn(
                          l10n,
                          ctrl,
                          'json',
                          L10nKey.chatInspectorExportJson,
                          BistreUiIcon.code,
                        ),

                        if (totalIn > 0 || totalOut > 0) ...[
                          const SizedBox(height: 18),
                          FolioSurface(
                            tone: FolioTone.canvas,
                            padding: const EdgeInsetsDirectional.all(10),
                            borderRadius: 9,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                InkText(
                                  l10n.t(
                                    L10nKey.chatTokensMeta,
                                    <String, Object?>{
                                      'input': totalIn,
                                      'output': totalOut,
                                    },
                                  ),
                                  role: InkTextRole.captionMeta,
                                  color: theme.inkSecondary,
                                ),
                                if (totalMicros > 0) ...[
                                  const SizedBox(height: 2),
                                  InkText(
                                    formatMicrosUsd(
                                      totalMicros,
                                      showSubCent: true,
                                      isolateLtr:
                                          l10n.textDirection ==
                                          TextDirection.rtl,
                                    ),
                                    role: InkTextRole.labelStrong,
                                    color: theme.accentBrass,
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _exportBtn(
    BistreLocalizationController l10n,
    FolioController ctrl,
    String format,
    L10nKey key,
    BistreUiIcon icon,
  ) => EngravedButton(
    label: l10n.t(key),
    compact: true,
    leading: BistreIcon(icon, size: 13),
    onPressed: () => unawaited(
      ctrl.exportActiveThreadToFileOrClipboard(format, saveTitle: l10n.t(key)),
    ),
  );
}
