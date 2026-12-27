import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_status_mark.dart';
import '../../../design/overlays/bistre_modal_dialog.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'prompt_tag_picker.dart';

void _focusNextFrame(State s, FocusNode? n) =>
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (s.mounted) n?.requestFocus();
    });

final RegExp _kTemplateVarPattern = RegExp(r'\{\{\s*([a-zA-Z0-9_\-.]+)\s*\}\}');

List<String> _extractTemplateVars(String text) {
  final vars = <String>[];
  final seen = <String>{};
  for (final m in _kTemplateVarPattern.allMatches(text)) {
    final name = m.group(1);
    if (name != null && seen.add(name)) vars.add(name);
  }
  return vars;
}

Widget _promptDialogFrame(
  BuildContext context, {
  required Key key,
  required String title,
  BistreUiIcon? icon,
  required VoidCallback? onCancel,
  required Key primaryKey,
  required String primaryLabel,
  required VoidCallback? onPrimary,
  required bool reduceMotionOverride,
  required List<Widget> fields,
  String? footerHint,
}) {
  final l10n = BistreLocalizations.of(context), theme = BistreTheme.of(context);
  return BistreModalDialog(
    key: key,
    title: title,
    icon: icon,
    showDivider: true,
    closeLabel: l10n.t(L10nKey.shellClose),
    onClose: onCancel,
    maxWidth: 520,
    maxHeight: (MediaQuery.sizeOf(context).height - 64).clamp(280.0, 620.0),
    reduceMotionOverride: reduceMotionOverride,
    child: bistreColumn([
      SingleChildScrollView(
        child: bistreColumn(fields, spacing: BistreSpacing.s12),
      ).flexible,
      bistreWrap(
        [
          if (footerHint != null)
            InkText.caption(
              footerHint,
              key: const Key('prompt_dialog_keyboard_hint'),
              color: theme.inkMuted,
            ),
          bistreRow([
            EngravedButton(
              label: l10n.t(L10nKey.threadCancel),
              onPressed: onCancel,
            ),
            EngravedButton(
              key: primaryKey,
              label: primaryLabel,
              primary: true,
              onPressed: onPrimary,
            ),
          ], spacing: BistreSpacing.s8),
        ],
        spacing: BistreSpacing.s12,
        runSpacing: BistreSpacing.s8,
        alignment: footerHint == null
            ? WrapAlignment.end
            : WrapAlignment.spaceBetween,
        center: true,
      ),
    ], spacing: BistreSpacing.s16),
  );
}

Widget _labeledField(
  BistreThemeData theme, {
  required Key inputKey,
  required String label,
  required String placeholder,
  required TextEditingController controller,
  required FocusNode focusNode,
  required VoidCallback onSubmitted,
  ValueChanged<String>? onChanged,
  int minLines = 1,
  int maxLines = 1,
  bool submitOnEnter = true,
}) => bistreColumn([
  InkText.label(label, color: theme.inkSecondary),
  QuillInput(
    key: inputKey,
    controller: controller,
    focusNode: focusNode,
    minLines: minLines,
    maxLines: maxLines,
    submitOnEnter: submitOnEnter,
    semanticsLabel: label,
    placeholder: placeholder,
    onChanged: onChanged,
    onSubmitted: onSubmitted,
  ),
], spacing: BistreSpacing.s4);

/// Pure-Widgets modal dialog for creating or editing a custom prompt template.
class PromptEditorDialog extends StatefulWidget {
  const PromptEditorDialog({
    super.key,
    this.initial,
    this.initialBody = '',
    this.availableTags = const <String>[],
    required this.onSave,
    required this.onCancel,
    this.reduceMotionOverride = false,
  });

  final EnginePromptTemplate? initial;
  final String initialBody;
  final List<String> availableTags;
  final Future<bool> Function(EnginePromptTemplate) onSave;
  final VoidCallback onCancel;
  final bool reduceMotionOverride;

  @override
  State<PromptEditorDialog> createState() => _PromptEditorDialogState();
}

class _PromptEditorDialogState extends State<PromptEditorDialog> {
  late final _title = TextEditingController(text: widget.initial?.title ?? '');
  late final _body = TextEditingController(
    text: widget.initial?.body ?? widget.initialBody,
  );
  late List<String> _selectedTags = <String>[
    for (final t in widget.initial?.tags ?? const <String>[])
      if (t.trim().isNotEmpty) t.trim().toLowerCase(),
  ];
  final _focus = List<FocusNode>.generate(3, (_) => FocusNode());
  bool _saving = false, _saveFailed = false;

  @override
  void initState() {
    super.initState();
    _focusNextFrame(this, _focus.first);
  }

  @override
  void dispose() {
    for (final ChangeNotifier n in [_title, _body, ..._focus]) {
      n.dispose();
    }
    super.dispose();
  }

  bool get _canSave =>
      _title.text.trim().isNotEmpty && _body.text.trim().isNotEmpty;

  void _insertVariablePlaceholder() {
    const token = '{{variable}}';
    final text = _body.text;
    final sel = _body.selection;
    final start = sel.isValid && sel.start >= 0 ? sel.start : text.length;
    final end = sel.isValid && sel.end >= 0 ? sel.end : text.length;
    final updated = text.replaceRange(start, end, token);
    _body.value = TextEditingValue(
      text: updated,
      selection: TextSelection(baseOffset: start + 2, extentOffset: start + 10),
    );
    _focus[2].requestFocus();
    setState(() {});
  }

  Future<void> _submit() async {
    if (!_canSave || _saving) return;
    setState(() => (_saving = true, _saveFailed = false));
    var ok = false;
    try {
      final base = widget.initial;
      ok = await widget.onSave(
        EnginePromptTemplate(
          id: base?.id ?? '',
          title: _title.text.trim(),
          body: _body.text.trim(),
          tags: {
            for (final t in _selectedTags)
              if (t.trim().isNotEmpty) t.trim().toLowerCase(),
          }.toList(growable: false),
          scope: base?.scope ?? 'user',
          createdAtMs: base?.createdAtMs ?? 0,
        ),
      );
    } finally {
      if (mounted) setState(() => (_saving = false, _saveFailed = !ok));
    }
  }

  Widget _buildVariableRow(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    List<String> detectedVars,
  ) {
    if (detectedVars.isEmpty) {
      return EngravedButton(
        key: const Key('prompt_editor_insert_var_btn'),
        label: '{{variable}}',
        icon: BistreUiIcon.plus,
        compact: true,
        semanticsLabel: l10n.t(L10nKey.composerPromptsInsertVariable),
        onPressed: _saving ? null : _insertVariablePlaceholder,
      ).align(AlignmentDirectional.centerStart);
    }
    return KeyedSubtree(
      key: const Key('prompt_editor_var_chips'),
      child: bistreWrap(
        [
          for (final v in detectedVars)
            bistrePanel(
              BistreHsv.blendOver(
                theme.accentBrass.withValues(alpha: theme.isDark ? 0.16 : 0.10),
                theme.bgSurface,
              ),
              radius: BistreRadius.full,
              border: theme.borderHairline,
              padding: BistreSpacing.xy(8, 2),
              child: InkText.caption(
                '{{$v}}',
                color: theme.accentBrass,
                fontWeight: FontWeight.w600,
                textDirection: TextDirection.ltr,
              ),
            ),
        ],
        spacing: 6,
        runSpacing: 6,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context),
        theme = BistreTheme.of(context);
    final isEdit = widget.initial != null && widget.initial!.id.isNotEmpty;
    final titleKey = isEdit
        ? L10nKey.composerPromptsEditorEditTitle
        : L10nKey.composerPromptsEditorNewTitle;
    final detectedVars = _extractTemplateVars(_body.text);
    return _promptDialogFrame(
      context,
      key: const Key('prompt_editor_dialog'),
      title: l10n.t(titleKey),
      icon: isEdit ? BistreUiIcon.edit : BistreUiIcon.bookOpen,
      onCancel: _saving ? null : widget.onCancel,
      primaryKey: const Key('prompt_editor_save_btn'),
      primaryLabel: l10n.t(L10nKey.threadSave),
      onPrimary: _canSave && !_saving ? () => unawaited(_submit()) : null,
      reduceMotionOverride: widget.reduceMotionOverride,
      fields: [
        bistreColumn([
          _labeledField(
            theme,
            inputKey: const Key('prompt_editor_title_input'),
            label: l10n.t(L10nKey.composerPromptsTitleLabel),
            placeholder: l10n.t(L10nKey.composerPromptsTitleHint),
            controller: _title,
            focusNode: _focus[0],
            onChanged: (_) => setState(() {}),
            onSubmitted: _focus[1].requestFocus,
          ),
          bistreColumn([
            InkText.label(
              l10n.t(L10nKey.composerPromptsTagsLabel),
              color: theme.inkSecondary,
            ),
            PromptTagPicker(
              key: const Key('prompt_editor_tags_picker'),
              selectedTags: _selectedTags,
              availableTags: widget.availableTags,
              semanticsLabel: l10n.t(L10nKey.composerPromptsTagsLabel),
              placeholder: l10n.t(L10nKey.composerPromptsTagsHint),
              focusNode: _focus[1],
              reduceMotionOverride: widget.reduceMotionOverride,
              onChanged: (next) => setState(() => _selectedTags = next),
            ),
          ], spacing: BistreSpacing.s4),
        ], spacing: BistreSpacing.s12),
        const FolioDivider(),
        bistreColumn([
          _labeledField(
            theme,
            inputKey: const Key('prompt_editor_body_input'),
            label: l10n.t(L10nKey.composerPromptsBodyLabel),
            placeholder: l10n.t(L10nKey.composerPromptsBodyHint),
            controller: _body,
            focusNode: _focus[2],
            minLines: 4,
            maxLines: 8,
            submitOnEnter: false,
            onChanged: (_) => setState(() {}),
            onSubmitted: () => unawaited(_submit()),
          ),
          _buildVariableRow(theme, l10n, detectedVars),
        ], spacing: BistreSpacing.s8),
        if (_saveFailed)
          KeyedSubtree(
            key: const Key('prompt_editor_error_banner'),
            child: buildDiagnosticBannerSurface(
              theme,
              l10n,
              dotColor: theme.statusErr,
              message: l10n.t(L10nKey.diagStorageIoError),
              reduceMotionOverride: widget.reduceMotionOverride,
              onDismiss: () => setState(() => _saveFailed = false),
            ),
          ),
      ],
    );
  }
}
