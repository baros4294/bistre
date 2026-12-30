import 'package:bistre_app/design/primitives/ink_text_style.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:flutter/widgets.dart';

import 'showcase_primitives.dart';
import 'showcase_tokens.dart';

/// Concept A: Inkwell Manuscript (Desktop `1440x900`).
///
/// Removes permanent boxed sidebar chrome and edge-to-edge bottom dividers.
/// Pairs a 44 dp whisper index rail with Tufte outer-margin metadata beside
/// the 720 dp reading column and a lifted `radius.lg = 14` floating command dock.
class ConceptAInkwellManuscriptDesktop extends StatelessWidget {
  const ConceptAInkwellManuscriptDesktop({
    super.key,
    required this.palette,
    this.showSummonedSidebar = false,
  });

  final ShowcasePalette palette;
  final bool showSummonedSidebar;

  @override
  Widget build(BuildContext context) {
    final t = palette.theme;
    return ColoredBox(
      color: palette.canvas,
      child: Stack(
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              _WhisperEdgeRail(palette: palette),
              Expanded(
                child: Column(
                  children: <Widget>[
                    _ManuscriptHeader(palette: palette),
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsetsDirectional.fromSTEB(
                          24,
                          16,
                          24,
                          124,
                        ),
                        child: _ManuscriptBody(palette: palette),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (showSummonedSidebar)
            PositionedDirectional(
              start: 44,
              top: 0,
              bottom: 0,
              width: 244,
              child: _SummonedTonalSidebar(palette: palette),
            ),
          PositionedDirectional(
            start: 44,
            end: 0,
            bottom: 22,
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 720),
                child: _FloatingCommandDock(
                  scope: 'concept_a_${t.isDark ? 'dark' : 'sepia'}',
                  palette: palette,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _WhisperEdgeRail extends StatelessWidget {
  const _WhisperEdgeRail({required this.palette});

  final ShowcasePalette palette;

  @override
  Widget build(BuildContext context) {
    final t = palette.theme;
    return SizedBox(
      width: 44,
      child: Padding(
        padding: const EdgeInsetsDirectional.symmetric(vertical: 18),
        child: Column(
          children: <Widget>[
            SizedBox(
              width: 32,
              height: 32,
              child: Center(
                child: ShowcaseIcon(
                  ShowcaseGlyph.sidebar,
                  color: t.inkMuted,
                  size: 16,
                ),
              ),
            ),
            const SizedBox(height: 6),
            ShowcaseText(
              '^B',
              theme: t,
              role: InkTextRole.kbdKey,
              color: t.inkMuted,
              tabular: true,
            ),
            const SizedBox(height: 36),
            for (var i = 0; i < 6; i++)
              Padding(
                padding: const EdgeInsetsDirectional.only(bottom: 14),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: <Widget>[
                    if (i == 0)
                      Padding(
                        padding: const EdgeInsetsDirectional.only(end: 4),
                        child: bistreDot(palette.ochreThread, 5),
                      ),
                    SizedBox(
                      width: i == 0 ? 16 : 10,
                      height: i == 0 ? 2.5 : 1.5,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: i == 0
                              ? palette.ochreThread
                              : t.inkMuted.withValues(alpha: 0.35),
                          borderRadius: BistreRadius.full,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            const Spacer(),
            ShowcaseText(
              '01',
              theme: t,
              role: InkTextRole.captionMeta,
              color: t.inkMuted,
              tabular: true,
            ),
          ],
        ),
      ),
    );
  }
}

class _SummonedTonalSidebar extends StatelessWidget {
  const _SummonedTonalSidebar({required this.palette});

  final ShowcasePalette palette;

  @override
  Widget build(BuildContext context) {
    final t = palette.theme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: palette.rail,
        boxShadow: <BoxShadow>[
          BoxShadow(
            color: palette.contactShadow,
            blurRadius: 24,
            offset: const Offset(8, 0),
          ),
        ],
      ),
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(16, 18, 14, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            ShowcaseText(
              'SESSIONS',
              theme: t,
              role: InkTextRole.sectionEyebrow,
              color: t.inkMuted,
            ),
            const SizedBox(height: 12),
            for (final (title, time, active) in ShowcaseFixtures.sessions)
              Padding(
                padding: const EdgeInsetsDirectional.only(bottom: 4),
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: active ? palette.tonalWash : null,
                    borderRadius: BistreRadius.control,
                  ),
                  child: SizedBox(
                    height: 32,
                    child: Padding(
                      padding: const EdgeInsetsDirectional.symmetric(
                        horizontal: 10,
                      ),
                      child: Row(
                        children: <Widget>[
                          Expanded(
                            child: ShowcaseText(
                              title,
                              theme: t,
                              role: InkTextRole.bodyCompact,
                              color: active ? t.inkPrimary : t.inkSecondary,
                              fontWeight: active
                                  ? FontWeight.w500
                                  : FontWeight.w400,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          const SizedBox(width: 8),
                          ShowcaseText(
                            time,
                            theme: t,
                            role: InkTextRole.captionMeta,
                            color: t.inkMuted,
                            tabular: true,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _ManuscriptHeader extends StatelessWidget {
  const _ManuscriptHeader({required this.palette});

  final ShowcasePalette palette;

  @override
  Widget build(BuildContext context) {
    final t = palette.theme;
    return SizedBox(
      height: 52,
      child: Padding(
        padding: const EdgeInsetsDirectional.symmetric(horizontal: 28),
        child: Row(
          children: <Widget>[
            ShowcaseText(
              'Bistre',
              theme: t,
              role: InkTextRole.labelStrong,
              color: t.inkMuted,
            ),
            Padding(
              padding: const EdgeInsetsDirectional.symmetric(horizontal: 10),
              child: ShowcaseText(
                '/',
                theme: t,
                role: InkTextRole.captionMeta,
                color: t.inkMuted,
              ),
            ),
            ShowcaseText(
              ShowcaseFixtures.sessionTitle,
              theme: t,
              role: InkTextRole.labelStrong,
              color: t.inkPrimary,
            ),
            const Spacer(),
            ShowcaseText(
              'Local vault',
              theme: t,
              role: InkTextRole.captionMeta,
              color: t.inkMuted,
            ),
            const SizedBox(width: 16),
            ShowcaseText(
              '14:22',
              theme: t,
              role: InkTextRole.captionMeta,
              color: t.inkMuted,
              tabular: true,
            ),
          ],
        ),
      ),
    );
  }
}

class _ManuscriptBody extends StatelessWidget {
  const _ManuscriptBody({required this.palette});

  final ShowcasePalette palette;

  @override
  Widget build(BuildContext context) {
    final t = palette.theme;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 1180),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            _MarginAnchoredTurn(
              palette: palette,
              leftMargin: Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: <Widget>[
                  ShowcaseText(
                    '14:21',
                    theme: t,
                    role: InkTextRole.captionMeta,
                    color: t.inkMuted,
                    tabular: true,
                  ),
                  const SizedBox(height: 2),
                  ShowcaseText(
                    'Prompt 01',
                    theme: t,
                    role: InkTextRole.sectionEyebrow,
                    color: t.inkMuted,
                  ),
                ],
              ),
              prose: DecoratedBox(
                decoration: BoxDecoration(
                  color: palette.tonalWash,
                  borderRadius: BistreRadius.card,
                ),
                child: Padding(
                  padding: const EdgeInsetsDirectional.fromSTEB(20, 16, 20, 16),
                  child: ShowcaseText(
                    ShowcaseFixtures.userPrompt,
                    theme: t,
                    role: InkTextRole.bodyProse,
                    color: t.inkPrimary,
                  ),
                ),
              ),
              rightMargin: const SizedBox.shrink(),
            ),
            const SizedBox(height: 28),
            _MarginAnchoredTurn(
              palette: palette,
              leftMargin: Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: <Widget>[
                  ShowcaseText(
                    '14:22',
                    theme: t,
                    role: InkTextRole.captionMeta,
                    color: t.inkMuted,
                    tabular: true,
                  ),
                  const SizedBox(height: 4),
                  ShowcaseText(
                    ShowcaseFixtures.activeModel,
                    theme: t,
                    role: InkTextRole.captionMeta,
                    color: palette.ochreThread,
                  ),
                ],
              ),
              prose: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  ShowcaseText(
                    ShowcaseFixtures.assistantLead,
                    theme: t,
                    role: InkTextRole.bodyProse,
                    color: t.inkPrimary,
                  ),
                  const SizedBox(height: 18),
                  _FlushInlineToolTrace(palette: palette),
                  const SizedBox(height: 18),
                  ShowcaseText(
                    ShowcaseFixtures.assistantDetail,
                    theme: t,
                    role: InkTextRole.bodyProse,
                    color: t.inkPrimary,
                  ),
                  const SizedBox(height: 16),
                  Row(
                    children: <Widget>[
                      ShowcaseText(
                        'Copy',
                        theme: t,
                        role: InkTextRole.captionMeta,
                        color: t.inkMuted,
                      ),
                      const SizedBox(width: 16),
                      ShowcaseText(
                        'Fork',
                        theme: t,
                        role: InkTextRole.captionMeta,
                        color: t.inkMuted,
                      ),
                      const SizedBox(width: 16),
                      ShowcaseText(
                        'Compare',
                        theme: t,
                        role: InkTextRole.captionMeta,
                        color: t.inkMuted,
                      ),
                    ],
                  ),
                ],
              ),
              rightMargin: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  ShowcaseText(
                    'TELEMETRY',
                    theme: t,
                    role: InkTextRole.sectionEyebrow,
                    color: t.inkMuted,
                  ),
                  const SizedBox(height: 6),
                  ShowcaseText(
                    '1,420 tok  184 ms',
                    theme: t,
                    role: InkTextRole.captionMeta,
                    color: t.inkSecondary,
                    tabular: true,
                  ),
                  const SizedBox(height: 4),
                  ShowcaseText(
                    'Cache hit 88%',
                    theme: t,
                    role: InkTextRole.captionMeta,
                    color: t.inkMuted,
                    tabular: true,
                  ),
                  const SizedBox(height: 28),
                  ShowcaseText(
                    'TOOL ANCHOR',
                    theme: t,
                    role: InkTextRole.sectionEyebrow,
                    color: t.inkMuted,
                  ),
                  const SizedBox(height: 6),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      ShowcaseIcon(
                        ShowcaseGlyph.check,
                        color: t.statusOk,
                        size: 13,
                      ),
                      const SizedBox(width: 6),
                      ShowcaseText(
                        '${ShowcaseFixtures.toolName}  ${ShowcaseFixtures.toolLatency}',
                        theme: t,
                        role: InkTextRole.captionMeta,
                        color: t.inkSecondary,
                        tabular: true,
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  ShowcaseText(
                    '3 matches in wal.rs',
                    theme: t,
                    role: InkTextRole.captionMeta,
                    color: t.inkMuted,
                    tabular: true,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _MarginAnchoredTurn extends StatelessWidget {
  const _MarginAnchoredTurn({
    required this.palette,
    required this.leftMargin,
    required this.prose,
    required this.rightMargin,
  });

  final ShowcasePalette palette;
  final Widget leftMargin;
  final Widget prose;
  final Widget rightMargin;

  @override
  Widget build(BuildContext context) => Row(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: <Widget>[
      SizedBox(
        width: 170,
        child: Padding(
          padding: const EdgeInsetsDirectional.only(top: 4, end: 24),
          child: leftMargin,
        ),
      ),
      SizedBox(width: 720, child: prose),
      const SizedBox(width: 32),
      Expanded(
        child: Padding(
          padding: const EdgeInsetsDirectional.only(top: 4),
          child: rightMargin,
        ),
      ),
    ],
  );
}

class _FlushInlineToolTrace extends StatelessWidget {
  const _FlushInlineToolTrace({required this.palette});

  final ShowcasePalette palette;

  @override
  Widget build(BuildContext context) {
    final t = palette.theme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: palette.recessed,
        borderRadius: BistreRadius.card,
      ),
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(16, 12, 16, 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                ShowcaseIcon(
                  ShowcaseGlyph.terminal,
                  color: palette.ochreThread,
                  size: 14,
                ),
                const SizedBox(width: 8),
                ShowcaseText(
                  ShowcaseFixtures.toolName,
                  theme: t,
                  role: InkTextRole.labelStrong,
                  color: t.inkPrimary,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: ShowcaseText(
                    ShowcaseFixtures.toolArgs,
                    theme: t,
                    role: InkTextRole.codeBlock,
                    color: t.inkMuted,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                ShowcaseText(
                  ShowcaseFixtures.toolLatency,
                  theme: t,
                  role: InkTextRole.captionMeta,
                  color: t.inkSecondary,
                  tabular: true,
                ),
                const SizedBox(width: 8),
                ShowcaseIcon(
                  ShowcaseGlyph.chevronDown,
                  color: t.inkMuted,
                  size: 16,
                ),
              ],
            ),
            const SizedBox(height: 10),
            for (final line in ShowcaseFixtures.toolLines)
              Padding(
                padding: const EdgeInsetsDirectional.only(bottom: 4),
                child: ShowcaseText(
                  line,
                  theme: t,
                  role: InkTextRole.codeBlock,
                  color: t.inkSecondary,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _FloatingCommandDock extends StatelessWidget {
  const _FloatingCommandDock({
    required this.scope,
    required this.palette,
    this.mobile = false,
  });

  final String scope;
  final ShowcasePalette palette;
  final bool mobile;

  @override
  Widget build(BuildContext context) {
    final t = palette.theme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: palette.elevated,
        borderRadius: BistreRadius.modal,
        boxShadow: <BoxShadow>[
          BoxShadow(
            color: palette.contactShadow,
            blurRadius: 28,
            offset: const Offset(0, 10),
          ),
        ],
      ),
      child: Padding(
        padding: EdgeInsetsDirectional.fromSTEB(
          mobile ? 14 : 18,
          mobile ? 12 : 14,
          mobile ? 14 : 16,
          mobile ? 10 : 12,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            ShowcaseText(
              'Ask a follow-up or run a workspace check...',
              theme: t,
              role: InkTextRole.bodyProse,
              color: t.inkMuted,
            ),
            SizedBox(height: mobile ? 10 : 12),
            ShowcaseActionBar(
              scope: scope,
              palette: palette,
              modelLabel: ShowcaseFixtures.activeModel,
              contextPercent: 0.38,
              mobile: mobile,
            ),
          ],
        ),
      ),
    );
  }
}

/// Concept A Mobile (`390x844`): chrome-free reading canvas + floating dock.
class ConceptAInkwellManuscriptMobile extends StatelessWidget {
  const ConceptAInkwellManuscriptMobile({super.key, required this.palette});

  final ShowcasePalette palette;

  @override
  Widget build(BuildContext context) {
    final t = palette.theme;
    return ColoredBox(
      color: palette.canvas,
      child: Column(
        children: <Widget>[
          SizedBox(
            height: 52,
            child: Padding(
              padding: const EdgeInsetsDirectional.symmetric(horizontal: 12),
              child: Row(
                children: <Widget>[
                  SizedBox(
                    key: touchTargetKey('mobile_a', 'sidebar'),
                    width: 44,
                    height: 44,
                    child: Center(
                      child: ShowcaseIcon(
                        ShowcaseGlyph.sidebar,
                        color: t.inkSecondary,
                        size: 18,
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  Expanded(
                    child: ShowcaseText(
                      ShowcaseFixtures.sessionTitle,
                      theme: t,
                      role: InkTextRole.labelStrong,
                      color: t.inkPrimary,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  ShowcaseText(
                    '14:22',
                    theme: t,
                    role: InkTextRole.captionMeta,
                    color: t.inkMuted,
                    tabular: true,
                  ),
                ],
              ),
            ),
          ),
          Expanded(
            child: Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(16, 12, 16, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  DecoratedBox(
                    decoration: BoxDecoration(
                      color: palette.tonalWash,
                      borderRadius: BistreRadius.card,
                    ),
                    child: Padding(
                      padding: const EdgeInsetsDirectional.all(14),
                      child: ShowcaseText(
                        ShowcaseFixtures.userPrompt,
                        theme: t,
                        role: InkTextRole.bodyProse,
                        color: t.inkPrimary,
                      ),
                    ),
                  ),
                  const SizedBox(height: 18),
                  Row(
                    children: <Widget>[
                      ShowcaseText(
                        ShowcaseFixtures.activeModel,
                        theme: t,
                        role: InkTextRole.captionMeta,
                        color: palette.ochreThread,
                      ),
                      const Spacer(),
                      ShowcaseText(
                        '1,420 tok  184 ms',
                        theme: t,
                        role: InkTextRole.captionMeta,
                        color: t.inkMuted,
                        tabular: true,
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  ShowcaseText(
                    ShowcaseFixtures.assistantLead,
                    theme: t,
                    role: InkTextRole.bodyProse,
                    color: t.inkPrimary,
                  ),
                  const SizedBox(height: 14),
                  DecoratedBox(
                    decoration: BoxDecoration(
                      color: palette.recessed,
                      borderRadius: BistreRadius.card,
                    ),
                    child: Padding(
                      padding: const EdgeInsetsDirectional.all(12),
                      child: Row(
                        children: <Widget>[
                          ShowcaseIcon(
                            ShowcaseGlyph.check,
                            color: t.statusOk,
                            size: 14,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: ShowcaseText(
                              ShowcaseFixtures.toolName,
                              theme: t,
                              role: InkTextRole.labelStrong,
                              color: t.inkPrimary,
                            ),
                          ),
                          ShowcaseText(
                            ShowcaseFixtures.toolLatency,
                            theme: t,
                            role: InkTextRole.captionMeta,
                            color: t.inkSecondary,
                            tabular: true,
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 14),
                  ShowcaseText(
                    ShowcaseFixtures.assistantDetail,
                    theme: t,
                    role: InkTextRole.bodyProse,
                    color: t.inkPrimary,
                  ),
                ],
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(12, 0, 12, 16),
            child: _FloatingCommandDock(
              scope: 'mobile_a',
              palette: palette,
              mobile: true,
            ),
          ),
        ],
      ),
    );
  }
}
