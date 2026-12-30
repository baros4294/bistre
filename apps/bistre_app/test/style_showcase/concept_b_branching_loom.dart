import 'package:bistre_app/design/primitives/ink_text_style.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:flutter/widgets.dart';

import 'showcase_primitives.dart';
import 'showcase_tokens.dart';

/// Concept B: Branching Loom (Desktop `1440x900`).
///
/// Elevates Bistre's local-first DAG branching engine into a continuous
/// `CustomPainter` Bezier branch spine, a live sidebar DAG topology minimap,
/// and an inline side-by-side split-branch comparison right in the flow.
class ConceptBBranchingLoomDesktop extends StatelessWidget {
  const ConceptBBranchingLoomDesktop({super.key, required this.palette});

  final ShowcasePalette palette;

  @override
  Widget build(BuildContext context) {
    final t = palette.theme;
    return ColoredBox(
      color: palette.canvas,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          _DagMinimapSidebar(palette: palette),
          SizedBox(width: 1, child: ColoredBox(color: t.borderHairline)),
          Expanded(
            child: Column(
              children: <Widget>[
                _LoomTopBar(palette: palette),
                SizedBox(height: 1, child: ColoredBox(color: t.borderHairline)),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsetsDirectional.fromSTEB(
                      32,
                      20,
                      32,
                      16,
                    ),
                    child: Center(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 920),
                        child: _BezierBranchConversation(palette: palette),
                      ),
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsetsDirectional.fromSTEB(32, 0, 32, 20),
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 720),
                      child: _LoomComposer(
                        scope: 'concept_b_${t.isDark ? 'dark' : 'sepia'}',
                        palette: palette,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _DagMinimapSidebar extends StatelessWidget {
  const _DagMinimapSidebar({required this.palette});

  final ShowcasePalette palette;

  @override
  Widget build(BuildContext context) {
    final t = palette.theme;
    return SizedBox(
      width: 276,
      child: ColoredBox(
        color: palette.rail,
        child: Padding(
          padding: const EdgeInsetsDirectional.fromSTEB(16, 16, 16, 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                children: <Widget>[
                  ShowcaseIcon(
                    ShowcaseGlyph.branch,
                    color: palette.ochreThread,
                    size: 16,
                  ),
                  const SizedBox(width: 8),
                  ShowcaseText(
                    'BRANCH TOPOLOGY',
                    theme: t,
                    role: InkTextRole.sectionEyebrow,
                    color: t.inkSecondary,
                  ),
                  const Spacer(),
                  ShowcaseText(
                    '4 nodes',
                    theme: t,
                    role: InkTextRole.captionMeta,
                    color: t.inkMuted,
                    tabular: true,
                  ),
                ],
              ),
              const SizedBox(height: 14),
              DecoratedBox(
                decoration: BoxDecoration(
                  color: palette.recessed,
                  borderRadius: BistreRadius.card,
                ),
                child: Padding(
                  padding: const EdgeInsetsDirectional.fromSTEB(14, 14, 14, 14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      SizedBox(
                        height: 186,
                        width: double.infinity,
                        child: CustomPaint(
                          painter: _DagMinimapPainter(
                            activeColor: palette.ochreThread,
                            mutedColor: palette.branchMuted,
                            canvasColor: palette.recessed,
                          ),
                        ),
                      ),
                      const SizedBox(height: 10),
                      Row(
                        children: <Widget>[
                          bistreDot(palette.ochreThread, 7),
                          const SizedBox(width: 8),
                          Expanded(
                            child: ShowcaseText(
                              'trunk / fork-2a (active)',
                              theme: t,
                              role: InkTextRole.captionMeta,
                              color: t.inkPrimary,
                              tabular: true,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Row(
                        children: <Widget>[
                          bistreDot(palette.branchMuted, 7),
                          const SizedBox(width: 8),
                          Expanded(
                            child: ShowcaseText(
                              'trunk / fork-2b (compare)',
                              theme: t,
                              role: InkTextRole.captionMeta,
                              color: t.inkMuted,
                              tabular: true,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 20),
              ShowcaseText(
                'SESSIONS',
                theme: t,
                role: InkTextRole.sectionEyebrow,
                color: t.inkMuted,
              ),
              const SizedBox(height: 10),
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
      ),
    );
  }
}

class _DagMinimapPainter extends CustomPainter {
  const _DagMinimapPainter({
    required this.activeColor,
    required this.mutedColor,
    required this.canvasColor,
  });

  final Color activeColor;
  final Color mutedColor;
  final Color canvasColor;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty || !size.isFinite) return;
    final trunkX = size.width * 0.24;
    final forkBX = size.width * 0.68;
    final archivedX = size.width * 0.46;

    final n0 = Offset(trunkX, 16);
    final n1 = Offset(trunkX, 66);
    final n2a = Offset(trunkX, 126);
    final n2b = Offset(forkBX, 126);
    final n3a = Offset(trunkX, 170);
    final nOld = Offset(archivedX, 92);

    final mutedPaint = Paint()
      ..color = mutedColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5
      ..strokeCap = StrokeCap.round;

    final activePaint = Paint()
      ..color = activeColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.0
      ..strokeCap = StrokeCap.round;

    // Secondary archived branch from n0.
    final oldPath = Path()
      ..moveTo(n0.dx, n0.dy)
      ..cubicTo(n0.dx, n0.dy + 34, nOld.dx, nOld.dy - 28, nOld.dx, nOld.dy);
    canvas.drawPath(oldPath, mutedPaint);

    // Parallel comparison branch n1 -> n2b.
    final forkPath = Path()
      ..moveTo(n1.dx, n1.dy)
      ..cubicTo(n1.dx, n1.dy + 32, n2b.dx, n2b.dy - 34, n2b.dx, n2b.dy);
    canvas.drawPath(forkPath, mutedPaint);

    // Active trunk n0 -> n1 -> n2a -> n3a.
    canvas.drawLine(n0, n3a, activePaint);

    void drawNode(Offset c, Color color, {bool ring = false}) {
      canvas.drawCircle(c, ring ? 6.0 : 4.5, Paint()..color = color);
      if (ring) {
        canvas.drawCircle(c, 2.5, Paint()..color = canvasColor);
      }
    }

    drawNode(n0, activeColor);
    drawNode(n1, activeColor, ring: true);
    drawNode(n2a, activeColor);
    drawNode(n3a, activeColor);
    drawNode(n2b, mutedColor, ring: true);
    drawNode(nOld, mutedColor);
  }

  @override
  bool shouldRepaint(_DagMinimapPainter oldDelegate) =>
      oldDelegate.activeColor != activeColor ||
      oldDelegate.mutedColor != mutedColor ||
      oldDelegate.canvasColor != canvasColor;
}

class _LoomTopBar extends StatelessWidget {
  const _LoomTopBar({required this.palette});

  final ShowcasePalette palette;

  @override
  Widget build(BuildContext context) {
    final t = palette.theme;
    return SizedBox(
      height: 52,
      child: Padding(
        padding: const EdgeInsetsDirectional.symmetric(horizontal: 24),
        child: Row(
          children: <Widget>[
            ShowcaseText(
              ShowcaseFixtures.sessionTitle,
              theme: t,
              role: InkTextRole.titleMedium,
              color: t.inkPrimary,
            ),
            const SizedBox(width: 16),
            ShowcaseText(
              'Fork depth 2',
              theme: t,
              role: InkTextRole.captionMeta,
              color: palette.ochreThread,
              tabular: true,
            ),
            const Spacer(),
            ShowcaseText(
              'Comparing 2 branches',
              theme: t,
              role: InkTextRole.captionMeta,
              color: t.inkSecondary,
              tabular: true,
            ),
          ],
        ),
      ),
    );
  }
}

class _BezierBranchConversation extends StatelessWidget {
  const _BezierBranchConversation({required this.palette});

  final ShowcasePalette palette;

  @override
  Widget build(BuildContext context) {
    final t = palette.theme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            SizedBox(
              width: 44,
              height: 112,
              child: CustomPaint(
                painter: _SpineSegmentPainter(
                  activeColor: palette.ochreThread,
                  canvasColor: palette.canvas,
                  isForkJunction: true,
                ),
              ),
            ),
            Expanded(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: palette.tonalWash,
                  borderRadius: BistreRadius.card,
                ),
                child: Padding(
                  padding: const EdgeInsetsDirectional.fromSTEB(18, 14, 18, 14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Row(
                        children: <Widget>[
                          ShowcaseText(
                            'FORK JUNCTION #2',
                            theme: t,
                            role: InkTextRole.sectionEyebrow,
                            color: palette.ochreThread,
                          ),
                          const Spacer(),
                          ShowcaseText(
                            '14:21',
                            theme: t,
                            role: InkTextRole.captionMeta,
                            color: t.inkMuted,
                            tabular: true,
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      ShowcaseText(
                        ShowcaseFixtures.userPrompt,
                        theme: t,
                        role: InkTextRole.bodyProse,
                        color: t.inkPrimary,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
        SizedBox(
          height: 44,
          child: CustomPaint(
            painter: _ForkSplitterPainter(
              activeColor: palette.ochreThread,
              mutedColor: palette.branchMuted,
              canvasColor: palette.canvas,
            ),
          ),
        ),
        Expanded(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Expanded(
                child: _SplitBranchColumn(
                  palette: palette,
                  title: ShowcaseFixtures.branchATitle,
                  model: ShowcaseFixtures.compareModelA,
                  telemetry: ShowcaseFixtures.branchAMeta,
                  body: ShowcaseFixtures.branchABody,
                  code: ShowcaseFixtures.branchACode,
                  active: true,
                ),
              ),
              const SizedBox(width: 20),
              Expanded(
                child: _SplitBranchColumn(
                  palette: palette,
                  title: ShowcaseFixtures.branchBTitle,
                  model: ShowcaseFixtures.compareModelB,
                  telemetry: ShowcaseFixtures.branchBMeta,
                  body: ShowcaseFixtures.branchBBody,
                  code: ShowcaseFixtures.branchBCode,
                  active: false,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _SpineSegmentPainter extends CustomPainter {
  const _SpineSegmentPainter({
    required this.activeColor,
    required this.canvasColor,
    required this.isForkJunction,
  });

  final Color activeColor;
  final Color canvasColor;
  final bool isForkJunction;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty || !size.isFinite) return;
    final cx = size.width * 0.45;
    final paint = Paint()
      ..color = activeColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5;
    canvas.drawLine(Offset(cx, 0), Offset(cx, size.height), paint);
    const nodeY = 26.0;
    canvas.drawCircle(
      Offset(cx, nodeY),
      isForkJunction ? 6.5 : 4.5,
      Paint()..color = activeColor,
    );
    if (isForkJunction) {
      canvas.drawCircle(Offset(cx, nodeY), 3.0, Paint()..color = canvasColor);
    }
  }

  @override
  bool shouldRepaint(_SpineSegmentPainter oldDelegate) =>
      oldDelegate.activeColor != activeColor ||
      oldDelegate.canvasColor != canvasColor ||
      oldDelegate.isForkJunction != isForkJunction;
}

class _ForkSplitterPainter extends CustomPainter {
  const _ForkSplitterPainter({
    required this.activeColor,
    required this.mutedColor,
    required this.canvasColor,
  });

  final Color activeColor;
  final Color mutedColor;
  final Color canvasColor;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty || !size.isFinite) return;
    const trunkX = 44.0 * 0.45;
    final leftTargetX = size.width * 0.24;
    final rightTargetX = size.width * 0.76;

    final rightPath = Path()
      ..moveTo(trunkX, 0)
      ..cubicTo(
        trunkX,
        size.height * 0.72,
        rightTargetX,
        size.height * 0.18,
        rightTargetX,
        size.height,
      );
    canvas.drawPath(
      rightPath,
      Paint()
        ..color = mutedColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5,
    );

    final leftPath = Path()
      ..moveTo(trunkX, 0)
      ..cubicTo(
        trunkX,
        size.height * 0.6,
        leftTargetX,
        size.height * 0.35,
        leftTargetX,
        size.height,
      );
    canvas.drawPath(
      leftPath,
      Paint()
        ..color = activeColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.75,
    );

    canvas.drawCircle(
      const Offset(trunkX, 2),
      4.0,
      Paint()..color = activeColor,
    );
    canvas.drawCircle(
      const Offset(trunkX, 2),
      1.8,
      Paint()..color = canvasColor,
    );
  }

  @override
  bool shouldRepaint(_ForkSplitterPainter oldDelegate) =>
      oldDelegate.activeColor != activeColor ||
      oldDelegate.mutedColor != mutedColor ||
      oldDelegate.canvasColor != canvasColor;
}

class _SplitBranchColumn extends StatelessWidget {
  const _SplitBranchColumn({
    required this.palette,
    required this.title,
    required this.model,
    required this.telemetry,
    required this.body,
    required this.code,
    required this.active,
  });

  final ShowcasePalette palette;
  final String title;
  final String model;
  final String telemetry;
  final String body;
  final String code;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final t = palette.theme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: active ? palette.surface : palette.recessed,
        borderRadius: BistreRadius.card,
        border: Border.all(
          color: active
              ? palette.ochreThread.withValues(alpha: 0.55)
              : t.borderHairline,
          width: 1,
        ),
      ),
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(18, 16, 18, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                bistreDot(
                  active ? palette.ochreThread : palette.branchMuted,
                  7,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: ShowcaseText(
                    title,
                    theme: t,
                    role: InkTextRole.labelStrong,
                    color: t.inkPrimary,
                  ),
                ),
                ShowcaseText(
                  telemetry,
                  theme: t,
                  role: InkTextRole.captionMeta,
                  color: t.inkSecondary,
                  tabular: true,
                ),
              ],
            ),
            const SizedBox(height: 4),
            ShowcaseText(
              model,
              theme: t,
              role: InkTextRole.captionMeta,
              color: t.inkMuted,
            ),
            const SizedBox(height: 12),
            ShowcaseText(
              body,
              theme: t,
              role: InkTextRole.bodyProse,
              color: t.inkPrimary,
            ),
            const SizedBox(height: 14),
            DecoratedBox(
              decoration: BoxDecoration(
                color: palette.deepWell,
                borderRadius: BistreRadius.control,
              ),
              child: Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(12, 10, 12, 10),
                child: ShowcaseText(
                  code,
                  theme: t,
                  role: InkTextRole.codeBlock,
                  color: t.inkSecondary,
                  tabular: true,
                ),
              ),
            ),
            const SizedBox(height: 16),
            Row(
              children: <Widget>[
                if (active)
                  ShowcaseText(
                    'Active path',
                    theme: t,
                    role: InkTextRole.labelStrong,
                    color: palette.ochreThread,
                  )
                else
                  DecoratedBox(
                    decoration: BoxDecoration(
                      color: t.accentWax,
                      borderRadius: BistreRadius.control,
                    ),
                    child: Padding(
                      padding: const EdgeInsetsDirectional.symmetric(
                        horizontal: 12,
                        vertical: 7,
                      ),
                      child: ShowcaseText(
                        'Promote branch',
                        theme: t,
                        role: InkTextRole.labelStrong,
                        color: t.onAccentWax,
                      ),
                    ),
                  ),
                const Spacer(),
                ShowcaseText(
                  active ? 'p99 3.4 ms' : 'p99 2.1 ms',
                  theme: t,
                  role: InkTextRole.captionMeta,
                  color: t.inkMuted,
                  tabular: true,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _LoomComposer extends StatelessWidget {
  const _LoomComposer({required this.scope, required this.palette});

  final String scope;
  final ShowcasePalette palette;

  @override
  Widget build(BuildContext context) {
    final t = palette.theme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: palette.elevated,
        borderRadius: BistreRadius.modal,
        border: Border.all(color: t.borderHairline, width: 1),
      ),
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(16, 12, 14, 10),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            ShowcaseText(
              'Continue on trunk / fork-2a...',
              theme: t,
              role: InkTextRole.bodyProse,
              color: t.inkMuted,
            ),
            const SizedBox(height: 10),
            ShowcaseActionBar(
              scope: scope,
              palette: palette,
              modelLabel: ShowcaseFixtures.activeModel,
              contextPercent: 0.44,
              extraTag: 'fork-2a',
            ),
          ],
        ),
      ),
    );
  }
}

/// Concept B Mobile (`390x844`): left-edge fork spine with 48 dp fork tap target
/// and clean vertical branch switcher sheet.
class ConceptBBranchingLoomMobile extends StatelessWidget {
  const ConceptBBranchingLoomMobile({super.key, required this.palette});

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
                    key: touchTargetKey('mobile_b', 'sidebar'),
                    width: 44,
                    height: 44,
                    child: Center(
                      child: ShowcaseIcon(
                        ShowcaseGlyph.branch,
                        color: palette.ochreThread,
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
                    '2 forks',
                    theme: t,
                    role: InkTextRole.captionMeta,
                    color: palette.ochreThread,
                    tabular: true,
                  ),
                ],
              ),
            ),
          ),
          SizedBox(height: 1, child: ColoredBox(color: t.borderHairline)),
          Expanded(
            child: Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(8, 12, 14, 12),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  SizedBox(
                    width: 48,
                    child: Stack(
                      children: <Widget>[
                        Positioned.fill(
                          child: CustomPaint(
                            painter: _SpineSegmentPainter(
                              activeColor: palette.ochreThread,
                              canvasColor: palette.canvas,
                              isForkJunction: true,
                            ),
                          ),
                        ),
                        PositionedDirectional(
                          top: 4,
                          start: 0,
                          width: 48,
                          height: 48,
                          child: SizedBox(
                            key: touchTargetKey('mobile_b', 'fork_node'),
                            width: 48,
                            height: 48,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        DecoratedBox(
                          decoration: BoxDecoration(
                            color: palette.tonalWash,
                            borderRadius: BistreRadius.card,
                          ),
                          child: Padding(
                            padding: const EdgeInsetsDirectional.all(12),
                            child: ShowcaseText(
                              ShowcaseFixtures.userPrompt,
                              theme: t,
                              role: InkTextRole.bodyCompact,
                              color: t.inkPrimary,
                              maxLines: 3,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ),
                        const SizedBox(height: 14),
                        ShowcaseText(
                          ShowcaseFixtures.branchABody,
                          theme: t,
                          role: InkTextRole.bodyProse,
                          color: t.inkPrimary,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          _MobileBranchSwitcherSheet(palette: palette),
        ],
      ),
    );
  }
}

class _MobileBranchSwitcherSheet extends StatelessWidget {
  const _MobileBranchSwitcherSheet({required this.palette});

  final ShowcasePalette palette;

  @override
  Widget build(BuildContext context) {
    final t = palette.theme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: palette.elevated,
        borderRadius: const BorderRadius.vertical(
          top: Radius.circular(BistreRadius.r16),
        ),
        border: Border(top: BorderSide(color: t.borderHairline, width: 1)),
      ),
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(16, 12, 16, 18),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Center(
              child: SizedBox(
                width: 36,
                height: 4,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: t.inkMuted.withValues(alpha: 0.4),
                    borderRadius: BistreRadius.full,
                  ),
                ),
              ),
            ),
            const SizedBox(height: 12),
            ShowcaseText(
              'FORK JUNCTION #2',
              theme: t,
              role: InkTextRole.sectionEyebrow,
              color: t.inkMuted,
            ),
            const SizedBox(height: 10),
            _sheetBranchRow(
              key: touchTargetKey('mobile_b', 'branch_a'),
              title: ShowcaseFixtures.branchATitle,
              meta: ShowcaseFixtures.branchAMeta,
              active: true,
            ),
            const SizedBox(height: 8),
            _sheetBranchRow(
              key: touchTargetKey('mobile_b', 'branch_b'),
              title: ShowcaseFixtures.branchBTitle,
              meta: ShowcaseFixtures.branchBMeta,
              active: false,
            ),
          ],
        ),
      ),
    );
  }

  Widget _sheetBranchRow({
    required Key key,
    required String title,
    required String meta,
    required bool active,
  }) {
    final t = palette.theme;
    return SizedBox(
      key: key,
      height: 52,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: active ? palette.tonalWash : palette.recessed,
          borderRadius: BistreRadius.control,
        ),
        child: Padding(
          padding: const EdgeInsetsDirectional.symmetric(horizontal: 12),
          child: Row(
            children: <Widget>[
              bistreDot(active ? palette.ochreThread : palette.branchMuted, 8),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    ShowcaseText(
                      title,
                      theme: t,
                      role: InkTextRole.labelStrong,
                      color: t.inkPrimary,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    ShowcaseText(
                      meta,
                      theme: t,
                      role: InkTextRole.captionMeta,
                      color: t.inkMuted,
                      tabular: true,
                    ),
                  ],
                ),
              ),
              ShowcaseText(
                active ? 'Active' : 'Switch',
                theme: t,
                role: InkTextRole.captionMeta,
                color: active ? palette.ochreThread : t.inkSecondary,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
