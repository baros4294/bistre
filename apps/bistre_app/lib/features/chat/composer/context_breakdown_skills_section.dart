import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_search_field.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

/// Stateful hairline ledger for not-sent/disabled skills with built-in fuzzy search.
class ContextNotSentSkillsSection extends StatefulWidget {
  const ContextNotSentSkillsSection({super.key, required this.skillsState});

  final List<EngineSkillStateEntry> skillsState;

  @override
  State<ContextNotSentSkillsSection> createState() =>
      _ContextNotSentSkillsSectionState();
}

class _ContextNotSentSkillsSectionState
    extends State<ContextNotSentSkillsSection> {
  static const int _kSearchThreshold = 4;

  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _searchFocus = FocusNode(debugLabel: 'context_skills_search');
  late List<EngineSkillStateEntry> _skipped;
  late FuzzySearchIndex<EngineSkillStateEntry> _index;
  String _query = '';

  @override
  void initState() {
    super.initState();
    _rebuild();
  }

  @override
  void didUpdateWidget(covariant ContextNotSentSkillsSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.skillsState != widget.skillsState) _rebuild();
  }

  @override
  void dispose() {
    _searchFocus.dispose();
    _searchCtrl.dispose();
    super.dispose();
  }

  void _rebuild() {
    _skipped = widget.skillsState
        .where((s) => s.notSent || !s.effectiveEnabled)
        .toList();
    _index = FuzzySearchIndex<EngineSkillStateEntry>(
      _skipped,
      fieldsOf: (s) => <String>[s.name, s.description],
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_skipped.isEmpty) return const SizedBox.shrink();
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    final showSearch =
        _skipped.length >= _kSearchThreshold || _query.isNotEmpty;
    final trimmed = _query.trim();
    final visible = trimmed.isEmpty ? _skipped : _index.search(trimmed);
    return bistreColumn([
      const FolioDivider(),
      BistreSpacing.only(t: 10, b: 4).pad(
        InkText(
          l10n.t(L10nKey.chatContextNotSentSkills, {'count': _skipped.length}),
          role: InkTextRole.sectionEyebrow,
          color: theme.inkMuted,
          isHeader: true,
        ),
      ),
      if (showSearch)
        BistreSpacing.only(b: 6).pad(
          BistreSearchField(
            controller: _searchCtrl,
            focusNode: _searchFocus,
            inputKey: const Key('context_skills_search_input'),
            placeholder: l10n.t(L10nKey.skillsTitle),
            compact: true,
            canvasBase: false,
            onChanged: (v) => setState(() => _query = v),
          ),
        ),
      if (visible.isEmpty)
        BistreSpacing.symV(8).pad(
          InkText.caption(
            l10n.t(L10nKey.commonNoMatches),
            color: theme.inkMuted,
          ),
        )
      else
        for (var i = 0; i < visible.length; i++) ...[
          if (i > 0) const FolioDivider(),
          BistreSpacing.symV(5).pad(
            bistreRow(
              [
                InkText.compact(
                  l10n.isolate(visible[i].name),
                  color: theme.inkSecondary,
                  singleLine: true,
                ).exp,
                InkText.caption(
                  l10n.t(
                    !visible[i].effectiveEnabled
                        ? L10nKey.skillsStateDisabled
                        : L10nKey.skillsStateNotSent,
                  ),
                  color: theme.inkMuted,
                  singleLine: true,
                ),
              ],
              spacing: BistreSpacing.s12,
              max: true,
            ),
          ),
        ],
    ]);
  }
}
