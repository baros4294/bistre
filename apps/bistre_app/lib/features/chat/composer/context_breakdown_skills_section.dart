import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

/// Callback fired when a user toggles a skill on or off for the active thread.
typedef ContextSkillToggle = Future<void> Function(String slug, bool enabled);

/// Stateful hairline ledger for thread skills with built-in fuzzy search and
/// per-thread enable/disable toggles.
class ContextNotSentSkillsSection extends StatefulWidget {
  const ContextNotSentSkillsSection({
    super.key,
    required this.skillsState,
    this.onToggleSkill,
    this.reduceMotionOverride = false,
  });

  final List<EngineSkillStateEntry> skillsState;
  final ContextSkillToggle? onToggleSkill;
  final bool reduceMotionOverride;

  @override
  State<ContextNotSentSkillsSection> createState() =>
      _ContextNotSentSkillsSectionState();
}

class _ContextNotSentSkillsSectionState
    extends State<ContextNotSentSkillsSection> {
  static const int _kSearchThreshold = 4;

  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _searchFocus = FocusNode(debugLabel: 'context_skills_search');
  late List<EngineSkillStateEntry> _entries;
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
    if (oldWidget.skillsState != widget.skillsState ||
        (oldWidget.onToggleSkill == null) != (widget.onToggleSkill == null)) {
      _rebuild();
    }
  }

  @override
  void dispose() {
    _searchFocus.dispose();
    _searchCtrl.dispose();
    super.dispose();
  }

  void _rebuild() {
    _entries = widget.onToggleSkill != null
        ? List<EngineSkillStateEntry>.of(widget.skillsState)
        : widget.skillsState
              .where((s) => s.notSent || !s.effectiveEnabled)
              .toList();
    _index = FuzzySearchIndex<EngineSkillStateEntry>(
      _entries,
      fieldsOf: (s) => <String>[s.name, s.description],
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_entries.isEmpty) return const SizedBox.shrink();
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    final showSearch =
        _entries.length >= _kSearchThreshold || _query.isNotEmpty;
    final trimmed = _query.trim();
    final visible = trimmed.isEmpty ? _entries : _index.search(trimmed);
    final toggle = widget.onToggleSkill;
    final headingKey = toggle != null
        ? L10nKey.chatContextSkills
        : L10nKey.chatContextNotSentSkills;
    return bistreColumn([
      const FolioDivider(),
      BistreSpacing.only(t: 10, b: 4).pad(
        InkText(
          l10n.t(headingKey, {'count': _entries.length}),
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
                  color: visible[i].effectiveEnabled
                      ? theme.inkPrimary
                      : theme.inkSecondary,
                  singleLine: true,
                ).exp,
                if (!visible[i].effectiveEnabled || visible[i].notSent)
                  InkText.caption(
                    l10n.t(
                      !visible[i].effectiveEnabled
                          ? L10nKey.skillsStateDisabled
                          : L10nKey.skillsStateNotSent,
                    ),
                    color: theme.inkMuted,
                    singleLine: true,
                  ),
                if (toggle != null)
                  BistreSwitch(
                    key: ValueKey<String>(
                      'context_skill_toggle_${visible[i].slug}',
                    ),
                    value: visible[i].effectiveEnabled,
                    enabled: visible[i].enabledGlobal,
                    semanticsLabel: l10n.t(
                      L10nKey.skillsToggleThreadSemantics,
                      {'name': visible[i].name},
                    ),
                    reduceMotionOverride: widget.reduceMotionOverride,
                    onChanged: (enabled) =>
                        unawaited(toggle(visible[i].slug, enabled)),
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
