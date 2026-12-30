import 'package:bistre_app/design/primitives/ink_text_style.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:flutter/widgets.dart';

/// Locked baseline font sizes read directly from [BistreTypography] and [resolveInkTextStyle]
/// at [BistreTypographyConfig.defaults] (`baseFontSizePx = 14.0`).
final class ShowcaseBaselineFonts {
  const ShowcaseBaselineFonts._();

  static final Set<double> allowedSizes = <double>{
    resolveInkTextStyle(
      InkTextRole.displayHero,
      BistreThemeData.warmDark,
      color: null,
      boldText: false,
    ).fontSize!,
    BistreTypography.titleLarge(BistreThemeData.warmDark.inkPrimary).fontSize!,
    BistreTypography.titleMedium(BistreThemeData.warmDark.inkPrimary).fontSize!,
    BistreTypography.bodyProse(BistreThemeData.warmDark.inkPrimary).fontSize!,
    BistreTypography.bodyCompact(BistreThemeData.warmDark.inkPrimary).fontSize!,
    BistreTypography.labelStrong(BistreThemeData.warmDark.inkPrimary).fontSize!,
    BistreTypography.captionMeta(BistreThemeData.warmDark.inkPrimary).fontSize!,
    resolveInkTextStyle(
      InkTextRole.sectionEyebrow,
      BistreThemeData.warmDark,
      color: null,
      boldText: false,
    ).fontSize!,
    BistreTypography.codeBlock(BistreThemeData.warmDark.inkPrimary).fontSize!,
    BistreTypography.kbdKey(BistreThemeData.warmDark.inkPrimary).fontSize!,
  };

  static TextStyle style(
    BistreThemeData theme,
    InkTextRole role, {
    Color? color,
    FontWeight? fontWeight,
    bool tabular = false,
  }) => resolveInkTextStyle(
    role,
    theme,
    color: color,
    boldText: false,
    fontWeight: fontWeight,
    tabularFigures: tabular,
  );
}

/// Calibrated OKLCH surface planes anchored in Bistre soot-and-sepia (`H = 52..68 deg`).
@immutable
class ShowcasePalette {
  const ShowcasePalette({
    required this.theme,
    required this.canvas,
    required this.rail,
    required this.surface,
    required this.elevated,
    required this.recessed,
    required this.deepWell,
    required this.tonalWash,
    required this.specularRim,
    required this.contactShadow,
    required this.ochreThread,
    required this.branchMuted,
    required this.critical,
  });

  final BistreThemeData theme;
  final Color canvas;
  final Color rail;
  final Color surface;
  final Color elevated;
  final Color recessed;
  final Color deepWell;
  final Color tonalWash;
  final Color specularRim;
  final Color contactShadow;
  final Color ochreThread;
  final Color branchMuted;
  final Color critical;

  bool get isDark => theme.isDark;

  static Color _oklch(double l, double c, double h) =>
      Color(BistreOklch(l, c, h).toArgb());

  static final ShowcasePalette dark = () {
    const t = BistreThemeData.warmDark;
    return ShowcasePalette(
      theme: t,
      canvas: t.bgCanvas,
      rail: _oklch(0.185, 0.008, 58.0),
      surface: t.bgSurface,
      elevated: t.bgElevated,
      recessed: _oklch(0.176, 0.009, 59.0),
      deepWell: _oklch(0.158, 0.011, 58.0),
      tonalWash: _oklch(0.242, 0.011, 60.0),
      specularRim: _oklch(0.84, 0.022, 62.0).withValues(alpha: 0.055),
      contactShadow: const Color(0x7A090807),
      ochreThread: _oklch(0.77, 0.088, 62.0),
      branchMuted: _oklch(0.46, 0.016, 58.0),
      critical: _oklch(0.73, 0.115, 26.0),
    );
  }();

  static final ShowcasePalette sepia = () {
    final t = BistreThemePreset.resolvePreset('sepia', isDark: false).theme;
    return ShowcasePalette(
      theme: t,
      canvas: _oklch(0.936, 0.020, 64.0),
      rail: _oklch(0.905, 0.018, 62.0),
      surface: _oklch(0.910, 0.020, 62.0),
      elevated: _oklch(0.962, 0.014, 64.0),
      recessed: _oklch(0.885, 0.020, 60.0),
      deepWell: _oklch(0.858, 0.022, 58.0),
      tonalWash: _oklch(0.902, 0.019, 62.0),
      specularRim: _oklch(0.99, 0.008, 64.0).withValues(alpha: 0.72),
      contactShadow: const Color(0x22201712),
      ochreThread: _oklch(0.45, 0.085, 62.0),
      branchMuted: _oklch(0.66, 0.024, 60.0),
      critical: _oklch(0.44, 0.125, 26.0),
    );
  }();

  static ShowcasePalette forMode({required bool isDark}) =>
      isDark ? dark : sepia;

  /// All opaque soot-brown structural tokens audited for `H = 52..68 deg` when chromatic.
  List<Color> get structuralTokens => <Color>[
    canvas,
    rail,
    surface,
    elevated,
    recessed,
    deepWell,
    tonalWash,
    ochreThread,
    branchMuted,
  ];
}

/// Shared local-first conversation fixtures used across all three concepts.
final class ShowcaseFixtures {
  const ShowcaseFixtures._();

  static const String sessionTitle = 'SQLite WAL checkpoint latency';
  static const String activeModel = 'bistre-reason-32b';
  static const String compareModelA = 'bistre-reason-32b';
  static const String compareModelB = 'local-coder-14b';

  static const String userPrompt =
      'Checkpoint spikes hit 42 ms during concurrent tool writes on the local '
      'SQLite ledger. Compare a batched WAL frame flush against an async ring '
      'buffer without adding daemon memory overhead.';

  static const String assistantLead =
      'A passive checkpoint stalls when a long read transaction pins the WAL '
      'frame index. Splitting frame writes from checkpoint passes removes the '
      '42 ms tail without holding an extra ring buffer in memory.';

  static const String assistantDetail =
      'Keep busy_timeout at 150 ms, run PRAGMA wal_checkpoint(PASSIVE) on '
      'idle turn boundaries, and cap journal size at 16 MiB so cold startup '
      'recovery stays under 8 ms.';

  static const String toolName = 'workspace.grep';
  static const String toolArgs = 'wal_checkpoint crates/bistre-storage';
  static const String toolLatency = '14 ms';
  static const List<String> toolLines = <String>[
    'crates/bistre-storage/src/wal.rs:84   PRAGMA wal_autocheckpoint = 0;',
    'crates/bistre-storage/src/wal.rs:112  conn.pragma_update(None, "journal_size_limit", limit)?;',
    'crates/bistre-storage/src/wal.rs:149  checkpoint_passive(&conn, CheckpointBudget::Ms(4))?;',
  ];

  static const String branchATitle = 'Branch A: Passive boundary flush';
  static const String branchAMeta = '412 tok  1.2 s';
  static const String branchABody =
      'Run PASSIVE checkpoints between completed agent turns. Peak RSS stays '
      'flat at 41 MiB and p99 write latency drops from 42 ms to 3.4 ms.';
  static const String branchACode =
      'PRAGMA wal_checkpoint(PASSIVE);\n// p99: 3.4 ms, +0 KiB RSS';

  static const String branchBTitle = 'Branch B: Async ring coalescer';
  static const String branchBMeta = '538 tok  1.8 s';
  static const String branchBBody =
      'Queue write batches in a 2 MiB lock-free ring and flush every 50 ms. '
      'Throughput scales higher, but crash replay adds 19 ms recovery cost.';
  static const String branchBCode =
      'RingFlush::new(2048 * 1024)\n// p99: 2.1 ms, +2.0 MiB RSS';

  static const List<(String, String, bool)> sessions = <(String, String, bool)>[
    ('SQLite WAL checkpoint latency', '14:22', true),
    ('FFI frame buffer alignment', '11:08', false),
    ('APCA dark ink calibration', 'Yesterday', false),
    ('Local tool sandbox policy', 'Mon', false),
    ('Offline bundle size audit', 'Dec 21', false),
  ];

  static const List<(String, String, String, String, bool)> pickerModels =
      <(String, String, String, String, bool)>[
        ('qwen-local-32b', 'Local', '128k', 'Reasoning', true),
        ('qwen-coder-14b', 'Local', '64k', 'Code', false),
        ('qwen-fast-7b', 'Local', '32k', 'Fast', false),
        ('open-qwen-72b', 'OpenRouter', '200k', 'Reasoning', false),
        ('bistre-reason-32b', 'Local', '128k', 'Reasoning', false),
        ('local-analyst-24b', 'Local', '1M', 'Long ctx', false),
      ];
}
