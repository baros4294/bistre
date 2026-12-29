import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_action_row.dart';
import '../../../design/controls/bistre_haptics.dart';
import '../../../design/layout/formatters.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/overlays/context_menu.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/primitives/user_avatar_thumb.dart';
import '../../../design/theme/bistre_decorations.dart' show textScaleOf;
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../markdown/markdown_code_card.dart' show CopiedFeedbackMixin;
import '../markdown/markdown_folio_view.dart';
import '../timeline/inline_sources_drawer.dart';
import '../timeline/turn_timeline.dart';
import '../timeline/unified_thinking_tool_drawer.dart';
import 'cost_unavailable_button.dart';
import 'folio_message_cards.dart';
import 'search_highlight_spans.dart';
import 'sent_picture_thumb.dart';
import 'usage_details_pill.dart';

part 'folio_passage_action_bar.dart';
part 'folio_passage_sections.dart';

/// Longest message you sent that shows in full at once (characters); a longer one opens
/// with Show more.
const int kLongMessageChars = 3000;

/// Height a collapsed long message shows, in logical pixels at 100% text.
const double kCollapsedMessageHeight = 220;

class PassageItem extends StatefulWidget {
  const PassageItem({
    super.key,
    required this.node,
    this.displayContent,
    this.contextChips = const <EngineContextChip>[],
    required this.onOpenAttachment,
    this.attachmentPath,
    this.userName = '',
    this.userAvatarPath = '',
    required this.assistantName,
    required this.activeProvider,
    required this.showTokenMetrics,
    this.prefs = const UiDisplayPrefs(),
    this.isPinnedContextStart = false,
    required this.branchInfo,
    required this.showBottomDivider,
    required this.reduceMotionOverride,
    this.showActionsAtRest = false,
    required this.onCopy,
    this.onCopyPlain,
    this.onBranchNewChat,
    this.onSaveAsSkill,
    required this.onCopyCode,
    required this.onSaveCode,
    required this.onReply,
    required this.onQuoteThinking,
    required this.onToggleContextPin,
    required this.onEditResend,
    required this.onRegenerate,
    this.controller,
    this.onRegenerateWithModel,
    this.onContinue,
    required this.onDelete,
    required this.onBranchDelta,
    this.onBranchSelectIndex,
    this.isComparingBranch = false,
    this.onToggleBranchCompare,
    this.isPinnedReply = false,
    this.onTogglePinReply,
    this.onInspectTurnDetails,
    this.onTranslate,
    this.sources = const [],
    this.onOpenLink,
    this.renderTurn,
    this.onRewindCheckpoint,
    this.isSpeaking = false,
    this.speakingNodeIdListenable,
    this.onSpeak,
    this.isExcluded = false,
    this.onToggleExcluded,
    this.onEditReply,
  });

  final EngineNode node;
  final String? displayContent;
  final List<EngineContextChip> contextChips;
  final ValueChanged<EngineNodeAttachment> onOpenAttachment;
  final String Function(EngineNodeAttachment)? attachmentPath;
  final String userName, userAvatarPath, assistantName;
  final EngineProvider? activeProvider;
  final FolioController? controller;
  final void Function(String providerId, String modelId)? onRegenerateWithModel;
  final UiDisplayPrefs prefs;
  final BranchSlotInfo? branchInfo;
  final bool showTokenMetrics, isPinnedContextStart, isPinnedReply;
  final bool showBottomDivider, reduceMotionOverride, showActionsAtRest;
  final bool isSpeaking, isExcluded, isComparingBranch;
  final ValueNotifier<String?>? speakingNodeIdListenable;
  final VoidCallback? onCopy, onReply;
  final VoidCallback? onCopyPlain, onBranchNewChat, onSaveAsSkill;
  final VoidCallback? onToggleContextPin,
      onTogglePinReply,
      onInspectTurnDetails;
  final VoidCallback? onTranslate, onSpeak, onToggleExcluded, onRegenerate;
  final VoidCallback? onContinue, onDelete;
  final ValueChanged<String> onCopyCode, onQuoteThinking;
  final ValueChanged<String>? onOpenLink, onRewindCheckpoint;
  final Future<void> Function(String code, String language) onSaveCode;
  final Future<bool> Function(String edited)? onEditResend, onEditReply;
  final List<EngineGroundingSource> sources;
  final EngineRenderTurn? renderTurn;
  final ValueChanged<int>? onBranchDelta;
  final ValueChanged<int>? onBranchSelectIndex;
  final VoidCallback? onToggleBranchCompare;

  @override
  State<PassageItem> createState() => _PassageItemState();
}

class _PassageItemState extends State<PassageItem>
    with
        AutomaticKeepAliveClientMixin<PassageItem>,
        InlineEditCardMixin<PassageItem>,
        CopiedFeedbackMixin {
  final ValueNotifier<bool> _hovered = ValueNotifier<bool>(false);
  bool _focused = false, _actionFocusWithin = false, _revealed = false;
  bool _moreActionsOpen = false, _longOpen = false;
  bool _regenerateArmed = false, _pickerMounted = false;
  PickerAnchorSlot? _headerPicker, _phonePicker, _branchNavSlot;

  static PickerAnchorSlot _makeSlot() =>
      (ctrl: FolioOverlayController(), link: LayerLink(), key: GlobalKey());

  PickerAnchorSlot _branchSlot() => _branchNavSlot ??= _makeSlot();
  PickerAnchorSlot _pickerSlot(bool phone) =>
      phone ? (_phonePicker ??= _makeSlot()) : (_headerPicker ??= _makeSlot());

  bool get _canRegenerateWithModel =>
      widget.controller != null && widget.onRegenerateWithModel != null;

  String get _displayContent => widget.displayContent ?? widget.node.content;

  List<EngineContextChip> get _effectiveContextChips =>
      widget.node.role == 'assistant'
      ? const <EngineContextChip>[]
      : (widget.displayContent != null || widget.contextChips.isNotEmpty)
      ? widget.contextChips
      : widget.node.contextChips;

  void _showModelPicker(bool phone) {
    final slot = _pickerSlot(phone);
    if (_pickerMounted) {
      slot.ctrl.show();
      return;
    }
    setState(() => _pickerMounted = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) slot.ctrl.show();
    });
  }

  void _handleRegenerateWithModel(String providerId, String modelId) {
    if (_regenerateArmed) setState(() => _regenerateArmed = false);
    widget.onRegenerateWithModel?.call(providerId, modelId);
  }

  void _copyMessage() {
    widget.onCopy?.call();
    flashCopied();
  }

  void _onRegeneratePressed() {
    final regenerate = widget.onRegenerate;
    if (regenerate == null) return;
    final arm = widget.prefs.confirmBeforeRegenerating && !_regenerateArmed;
    setState(() => _regenerateArmed = arm);
    if (!arm) regenerate();
  }

  void _startEdit() => beginEdit(_displayContent);

  Future<void> _submitEdit() async {
    final cb = widget.node.role == 'assistant'
        ? widget.onEditReply
        : widget.onEditResend;
    if (cb != null) await runSaveEdit(cb);
  }

  Widget _buildInner(
    BistreThemeData theme, {
    required bool isAssistant,
    required bool phone,
    required Color borderColor,
    required Widget speakerHeader,
    required Widget contentBody,
    required Widget actionBar,
  }) {
    if (isAssistant) {
      return BistreSpacing.only(t: 14, b: 20).pad(
        bistreColumn([
          speakerHeader,
          const SizedBox(height: 10),
          contentBody,
          if (phone) BistreSpacing.only(t: 6).pad(actionBar),
          if (widget.showBottomDivider) ...[
            const SizedBox(height: BistreSpacing.s24),
            const FolioDivider(),
          ],
        ], start: true),
      );
    }
    final hasCustomUserHeader =
        (widget.prefs.showUserName && widget.userName.isNotEmpty) ||
        (widget.prefs.showUserAvatar && widget.userAvatarPath.isNotEmpty) ||
        (widget.prefs.showUserTimestamp && widget.node.createdAtMs > 0);
    final promptFill = theme.reducedEffects
        ? theme.bgSurface
        : BistreHsv.blendOver(
            theme.bgSurface.withValues(alpha: theme.isDark ? 0.62 : 0.56),
            theme.bgCanvas,
          );
    final userRegister = DecoratedBox(
      decoration: BoxDecoration(
        color: promptFill,
        borderRadius: BistreRadius.card,
        border: Border.all(color: borderColor),
      ),
      child:
          (phone
                  ? BistreSpacing.steb(12, 10, 12, 10)
                  : BistreSpacing.steb(16, 12, 16, 12))
              .pad(
                bistreColumn(
                  [
                    if (hasCustomUserHeader) speakerHeader,
                    contentBody,
                    if (phone) actionBar,
                  ],
                  spacing: 6,
                  start: true,
                ),
              ),
    );
    return BistreSpacing.only(t: 14, b: 10).pad(
      bistreColumn([
        userRegister,
        if (!phone && !hasCustomUserHeader)
          BistreSpacing.only(t: 4).pad(
            Align(alignment: AlignmentDirectional.centerEnd, child: actionBar),
          ),
      ]),
    );
  }

  void _setActionFocusWithin(bool v) {
    if (_actionFocusWithin != v) setState(() => _actionFocusWithin = v);
  }

  void _setMoreActionsOpen(bool open) {
    if (_moreActionsOpen != open && mounted) {
      setState(() => _moreActionsOpen = open);
    }
  }

  void _toggleLongOpen() => setState(() => _longOpen = !_longOpen);

  void _handleSaveCode(String code, String language) =>
      unawaited(widget.onSaveCode(code, language));

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final isAssistant = widget.node.role == 'assistant';
    final usage = isAssistant ? widget.node.usageMeta : null;
    final phone = isPhoneWidth(context);
    final borderColor = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;

    final actionBar = _buildActionBar(
      theme,
      l10n,
      isAssistant: isAssistant,
      phone: phone,
    );

    final readBody = editing
        ? _buildInlineEditor(l10n, isAssistant)
        : _buildReadBody(context, theme, l10n, isAssistant, usage);

    final contentBody = widget.isExcluded && !editing
        ? bistreColumn([
            InkText.caption(l10n.t(L10nKey.chatExcludedNote)),
            DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: BistreRadius.chip,
                border: Border.all(color: borderColor),
              ),
              child: BistreSpacing.xy(10, 8).pad(
                BistreTheme(data: excludedMutedTheme(theme), child: readBody),
              ),
            ),
          ], spacing: BistreSpacing.s4)
        : readBody;

    final inner = _buildInner(
      theme,
      isAssistant: isAssistant,
      phone: phone,
      borderColor: borderColor,
      speakerHeader: _buildSpeakerHeader(
        context,
        theme,
        l10n,
        isAssistant: isAssistant,
        usage: usage,
        actionBar: phone ? const SizedBox.shrink() : actionBar,
      ),
      contentBody: contentBody,
      actionBar: actionBar,
    );

    return MouseRegion(
      onEnter: (_) => _hovered.value = true,
      onExit: (_) => _hovered.value = false,
      child: FocusableActionDetector(
        onShowFocusHighlight: (v) => setState(() => _focused = v),
        child: ContextMenuRegion(
          entriesBuilder: () => editing
              ? const <ContextMenuEntry>[]
              : buildPassageMenuEntries(
                  w: widget,
                  l10n: l10n,
                  onStartEdit: _startEdit,
                  onRegenerateWithModel: _canRegenerateWithModel
                      ? () => _showModelPicker(phone)
                      : null,
                ),
          child: isTouchPlatform
              ? GestureDetector(
                  onTap: () => setState(() => _revealed = !_revealed),
                  child: inner,
                )
              : inner,
        ),
      ),
    );
  }

  @override
  void dispose() {
    _hovered.dispose();
    super.dispose();
  }
}
