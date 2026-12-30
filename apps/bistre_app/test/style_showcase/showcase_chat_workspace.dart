import 'package:bistre_app/design/controls/bistre_focus_ring.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/folio_surfaces.dart';
import 'package:bistre_app/design/primitives/ink_text.dart';
import 'package:bistre_app/design/primitives/ink_text_style.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:flutter/widgets.dart';

import 'showcase_directions.dart';

/// Full desktop (`1440x900`) chat workspace showcasing one [StyleDirectionSpec].
class ShowcaseDesktopWorkspace extends StatelessWidget {
  const ShowcaseDesktopWorkspace({super.key, required this.spec});

  final StyleDirectionSpec spec;

  @override
  Widget build(BuildContext context) {
    final theme = spec.theme;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        SizedBox(
          width: spec.sidebarWidth,
          child: _ShowcaseSidebar(spec: spec),
        ),
        if (!spec.borderlessTonal)
          SizedBox(width: 1, child: ColoredBox(color: theme.borderHairline)),
        Expanded(
          child: ColoredBox(
            color: theme.bgCanvas,
            child: Column(
              children: <Widget>[
                _DesktopTopBar(spec: spec),
                if (!spec.borderlessTonal) const FolioDivider(),
                Expanded(
                  child: Align(
                    alignment: Alignment.topCenter,
                    child: ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: spec.proseMaxWidth),
                      child: Padding(
                        padding: const EdgeInsetsDirectional.fromSTEB(
                          24,
                          20,
                          24,
                          12,
                        ),
                        child: _ConversationStream(spec: spec, compact: false),
                      ),
                    ),
                  ),
                ),
                Align(
                  alignment: Alignment.bottomCenter,
                  child: ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: spec.proseMaxWidth),
                    child: Padding(
                      padding: const EdgeInsetsDirectional.fromSTEB(
                        24,
                        0,
                        24,
                        18,
                      ),
                      child: _ShowcaseComposer(spec: spec, mobile: false),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

/// Mobile (`390x844`) chat workspace with verified `44-48 dp` touch targets.
class ShowcaseMobileWorkspace extends StatelessWidget {
  const ShowcaseMobileWorkspace({super.key, required this.spec});

  final StyleDirectionSpec spec;

  @override
  Widget build(BuildContext context) {
    final theme = spec.theme;
    return ColoredBox(
      color: theme.bgCanvas,
      child: Column(
        children: <Widget>[
          _MobileTopBar(spec: spec),
          if (!spec.borderlessTonal) const FolioDivider(),
          Expanded(
            child: Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(16, 14, 16, 8),
              child: _ConversationStream(spec: spec, compact: true),
            ),
          ),
          Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(12, 4, 12, 16),
            child: _ShowcaseComposer(spec: spec, mobile: true),
          ),
        ],
      ),
    );
  }
}

class _ShowcaseSidebar extends StatelessWidget {
  const _ShowcaseSidebar({required this.spec});

  final StyleDirectionSpec spec;

  @override
  Widget build(BuildContext context) {
    final theme = spec.theme;
    return ColoredBox(
      color: spec.bgSidebar,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          SizedBox(
            height: BistreSpacing.topBarHeight,
            child: Padding(
              padding: const EdgeInsetsDirectional.symmetric(horizontal: 12),
              child: Row(
                children: <Widget>[
                  const BistreIcon(BistreUiIcon.bookOpen, size: 17),
                  const SizedBox(width: 8),
                  const InkText(
                    'Bistre',
                    role: InkTextRole.titleMedium,
                    singleLine: true,
                  ),
                  const SizedBox(width: 6),
                  _MetaTag(spec: spec, text: spec.code),
                  const Spacer(),
                  _DesktopIconSlot(
                    icon: BistreUiIcon.newChat,
                    color: theme.inkSecondary,
                  ),
                  const SizedBox(width: 2),
                  _DesktopIconSlot(
                    icon: BistreUiIcon.sidebar,
                    color: theme.inkSecondary,
                  ),
                ],
              ),
            ),
          ),
          if (!spec.borderlessTonal) const FolioDivider(),
          Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(10, 10, 10, 8),
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: theme.recessedSurfaceOn(spec.bgSidebar),
                borderRadius: BistreRadius.control,
                border: spec.borderlessTonal
                    ? null
                    : Border.all(color: theme.borderHairline),
              ),
              child: Padding(
                padding: const EdgeInsetsDirectional.symmetric(
                  horizontal: 10,
                  vertical: 7,
                ),
                child: Row(
                  children: <Widget>[
                    BistreIcon(
                      BistreUiIcon.search,
                      size: 14,
                      color: theme.inkMuted,
                    ),
                    const SizedBox(width: 8),
                    InkText.caption('Search threads', color: theme.inkMuted),
                  ],
                ),
              ),
            ),
          ),
          Expanded(
            child: Padding(
              padding: const EdgeInsetsDirectional.symmetric(horizontal: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  _SidebarGroupHeader(spec: spec, title: 'PINNED', count: '2'),
                  _SidebarThreadRow(
                    spec: spec,
                    title: 'Local SQLite WAL audit',
                    time: '14:20',
                    active: true,
                    pinned: true,
                  ),
                  _SidebarThreadRow(
                    spec: spec,
                    title: 'OKLCH contrast ramp',
                    time: '09:15',
                    pinned: true,
                  ),
                  const SizedBox(height: 10),
                  _SidebarGroupHeader(spec: spec, title: 'TODAY', count: '3'),
                  _SidebarThreadRow(
                    spec: spec,
                    title: 'Audio ring buffer sizing',
                    time: '11:42',
                  ),
                  _SidebarThreadRow(
                    spec: spec,
                    title: 'VSYNC scroll smoothing',
                    time: '10:08',
                  ),
                  _SidebarThreadRow(
                    spec: spec,
                    title: 'MCP tool timeout policy',
                    time: '08:30',
                  ),
                  const SizedBox(height: 10),
                  _SidebarGroupHeader(
                    spec: spec,
                    title: 'YESTERDAY',
                    count: '2',
                  ),
                  _SidebarThreadRow(
                    spec: spec,
                    title: 'Rust FFI arena bounds',
                    time: '18:05',
                  ),
                  _SidebarThreadRow(
                    spec: spec,
                    title: 'Android NDK strip flags',
                    time: '15:40',
                  ),
                ],
              ),
            ),
          ),
          if (!spec.borderlessTonal) const FolioDivider(),
          Padding(
            padding: const EdgeInsetsDirectional.symmetric(
              horizontal: 12,
              vertical: 10,
            ),
            child: Row(
              children: <Widget>[
                BistreIcon(
                  BistreUiIcon.settings,
                  size: 16,
                  color: theme.inkSecondary,
                ),
                const SizedBox(width: 8),
                InkText.compact('Settings', color: theme.inkSecondary),
                const Spacer(),
                bistreDot(theme.statusOk, 6),
                const SizedBox(width: 6),
                _MetaText(spec: spec, text: 'Local'),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _SidebarGroupHeader extends StatelessWidget {
  const _SidebarGroupHeader({
    required this.spec,
    required this.title,
    required this.count,
  });

  final StyleDirectionSpec spec;
  final String title;
  final String count;

  @override
  Widget build(BuildContext context) {
    final theme = spec.theme;
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(8, 6, 8, 4),
      child: Row(
        children: <Widget>[
          InkText(
            title,
            role: InkTextRole.sectionEyebrow,
            color: theme.inkMuted,
          ),
          const Spacer(),
          _MetaText(spec: spec, text: count),
        ],
      ),
    );
  }
}

class _SidebarThreadRow extends StatelessWidget {
  const _SidebarThreadRow({
    required this.spec,
    required this.title,
    required this.time,
    this.active = false,
    this.pinned = false,
  });

  final StyleDirectionSpec spec;
  final String title;
  final String time;
  final bool active;
  final bool pinned;

  @override
  Widget build(BuildContext context) {
    final theme = spec.theme;
    return SizedBox(
      height: spec.sidebarRowHeight,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: active ? theme.activeSelectionFill(spec.bgSidebar) : null,
          borderRadius: BistreRadius.control,
        ),
        child: Padding(
          padding: const EdgeInsetsDirectional.symmetric(horizontal: 8),
          child: Row(
            children: <Widget>[
              if (pinned) ...<Widget>[
                BistreIcon(
                  BistreUiIcon.pinFilled,
                  size: 12,
                  color: active ? theme.accentBrass : theme.inkMuted,
                ),
                const SizedBox(width: 6),
              ],
              Expanded(
                child: InkText(
                  title,
                  role: InkTextRole.bodyCompact,
                  color: active ? theme.inkPrimary : theme.inkSecondary,
                  fontWeight: active ? FontWeight.w500 : FontWeight.w400,
                  singleLine: true,
                ),
              ),
              const SizedBox(width: 8),
              _MetaText(spec: spec, text: time),
            ],
          ),
        ),
      ),
    );
  }
}

class _DesktopTopBar extends StatelessWidget {
  const _DesktopTopBar({required this.spec});

  final StyleDirectionSpec spec;

  @override
  Widget build(BuildContext context) {
    final theme = spec.theme;
    final lc = formatApcaLc(theme.inkPrimary, theme.bgCanvas);
    final step = spec.sidebarLightnessDelta.toStringAsFixed(3);
    final summary =
        '${spec.code} ${spec.name}  |  $lc  |  dL $step  |  ${spec.proseMaxWidth.round()} dp rail';
    return SizedBox(
      height: BistreSpacing.topBarHeight,
      child: Padding(
        padding: const EdgeInsetsDirectional.symmetric(horizontal: 18),
        child: Row(
          children: <Widget>[
            const InkText(
              'Local SQLite WAL audit',
              role: InkTextRole.titleMedium,
              singleLine: true,
            ),
            const Spacer(),
            _MetaText(spec: spec, text: summary),
            const SizedBox(width: 12),
            _DesktopIconSlot(
              icon: BistreUiIcon.exportIcon,
              color: theme.inkSecondary,
            ),
            const SizedBox(width: 4),
            _DesktopIconSlot(
              icon: BistreUiIcon.sliders,
              color: theme.inkSecondary,
            ),
          ],
        ),
      ),
    );
  }
}

class _MobileTopBar extends StatelessWidget {
  const _MobileTopBar({required this.spec});

  final StyleDirectionSpec spec;

  @override
  Widget build(BuildContext context) {
    final theme = spec.theme;
    return SizedBox(
      height: 56,
      child: Padding(
        padding: const EdgeInsetsDirectional.symmetric(horizontal: 8),
        child: Row(
          children: <Widget>[
            _MobileTouchButton(
              key: ValueKey<String>('mobile_menu_${spec.id}'),
              icon: BistreUiIcon.sidebar,
              color: theme.inkPrimary,
            ),
            const SizedBox(width: 4),
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  const InkText(
                    'Local SQLite WAL audit',
                    role: InkTextRole.labelStrong,
                    singleLine: true,
                  ),
                  _MetaText(
                    spec: spec,
                    text:
                        '${spec.code} ${spec.name}  |  ${formatApcaLc(theme.inkPrimary, theme.bgCanvas)}',
                  ),
                ],
              ),
            ),
            _MobileTouchButton(
              key: ValueKey<String>('mobile_new_${spec.id}'),
              icon: BistreUiIcon.newChat,
              color: theme.inkPrimary,
            ),
          ],
        ),
      ),
    );
  }
}

class _ConversationStream extends StatelessWidget {
  const _ConversationStream({required this.spec, required this.compact});

  final StyleDirectionSpec spec;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final theme = spec.theme;
    final gap = compact ? 12.0 : spec.blockGap;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        DecoratedBox(
          decoration: BoxDecoration(
            color: theme.bgSurface,
            borderRadius: BistreRadius.card,
            border: spec.borderlessTonal
                ? null
                : Border.all(color: theme.borderHairline),
          ),
          child: Padding(
            padding: EdgeInsetsDirectional.symmetric(
              horizontal: compact ? 12 : 16,
              vertical: compact ? 10 : 12,
            ),
            child: const InkText(
              'Inspect the WAL checkpoint path in crates/bistre-storage and summarize how frame contention stays bounded.',
            ),
          ),
        ),
        SizedBox(height: gap),
        Row(
          children: <Widget>[
            BistreIcon(
              BistreUiIcon.assistant,
              size: 16,
              color: theme.accentBrass,
            ),
            const SizedBox(width: 8),
            const InkText('bistre-reasoner-32b', role: InkTextRole.labelStrong),
            const Spacer(),
            _MetaText(
              spec: spec,
              text: compact
                  ? '14:20  |  0.42 s'
                  : '14:20  |  18.4 tok/s  |  1,420 tok',
            ),
          ],
        ),
        const SizedBox(height: 10),
        _ToolDisclosureBlock(spec: spec, compact: compact),
        SizedBox(height: gap),
        const InkText(
          'Bounded WAL Checkpoint Strategy',
          role: InkTextRole.titleMedium,
        ),
        const SizedBox(height: 8),
        InkText(
          compact
              ? 'Write-ahead frames batch under one writer lease so reader snapshots stay lock-free while checkpoints remain below 16 ms.'
              : 'Write-ahead frames batch under one writer lease so foreground read pools stay lock-free. Passive checkpoints run after commit windows and yield immediately when a reader holds an active snapshot, keeping UI frame times below 16 ms.',
        ),
        SizedBox(height: gap),
        _CodeBlockSpecimen(spec: spec, compact: compact),
      ],
    );
  }
}

class _ToolDisclosureBlock extends StatelessWidget {
  const _ToolDisclosureBlock({required this.spec, required this.compact});

  final StyleDirectionSpec spec;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final theme = spec.theme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.bgSurface,
        borderRadius: BistreRadius.card,
        border: spec.borderlessTonal
            ? null
            : Border.all(color: theme.borderHairline),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Padding(
            padding: const EdgeInsetsDirectional.symmetric(
              horizontal: 12,
              vertical: 9,
            ),
            child: Row(
              children: <Widget>[
                BistreIcon(BistreUiIcon.check, size: 15, color: theme.statusOk),
                const SizedBox(width: 8),
                Expanded(
                  child: InkText(
                    compact
                        ? 'Read 2 storage files'
                        : 'Read 2 files and verified checkpoint lock',
                    role: InkTextRole.bodyCompact,
                    fontWeight: FontWeight.w500,
                    singleLine: true,
                  ),
                ),
                const SizedBox(width: 8),
                _MetaText(spec: spec, text: '0.42 s'),
                const SizedBox(width: 6),
                BistreIcon(
                  BistreUiIcon.chevronDown,
                  size: 16,
                  color: theme.inkMuted,
                ),
              ],
            ),
          ),
          if (!compact) ...<Widget>[
            const FolioDivider(),
            _ToolFileRow(
              spec: spec,
              path: 'crates/bistre-storage/src/wal.rs',
              detail: 'L42-L98  |  18 ms',
            ),
            const FolioDivider(),
            _ToolFileRow(
              spec: spec,
              path: 'crates/bistre-storage/src/pool.rs',
              detail: 'L110-L152  |  12 ms',
            ),
          ],
        ],
      ),
    );
  }
}

class _ToolFileRow extends StatelessWidget {
  const _ToolFileRow({
    required this.spec,
    required this.path,
    required this.detail,
  });

  final StyleDirectionSpec spec;
  final String path;
  final String detail;

  @override
  Widget build(BuildContext context) {
    final theme = spec.theme;
    return Padding(
      padding: const EdgeInsetsDirectional.symmetric(
        horizontal: 12,
        vertical: 7,
      ),
      child: Row(
        children: <Widget>[
          BistreIcon(BistreUiIcon.document, size: 14, color: theme.inkMuted),
          const SizedBox(width: 8),
          Expanded(
            child: InkText(
              path,
              role: InkTextRole.codeBlock,
              color: theme.inkSecondary,
              singleLine: true,
            ),
          ),
          const SizedBox(width: 8),
          _MetaText(spec: spec, text: detail),
        ],
      ),
    );
  }
}

class _CodeBlockSpecimen extends StatelessWidget {
  const _CodeBlockSpecimen({required this.spec, required this.compact});

  final StyleDirectionSpec spec;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final theme = spec.theme;
    final lines = compact
        ? const <String>[
            'pub fn checkpoint_wal(conn: &Conn) {',
            '    conn.pragma_wal_passive(1000);',
            '}',
          ]
        : const <String>[
            'pub fn checkpoint_wal(conn: &Conn, max_frames: u32) -> Result<WalStats> {',
            '    let guard = conn.writer_lease()?;',
            '    guard.exec_passive_checkpoint(max_frames.min(1000))',
            '}',
          ];
    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.codeCardSurface,
        borderRadius: BistreRadius.surface,
        border: spec.borderlessTonal
            ? null
            : Border.all(color: theme.borderHairline),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          DecoratedBox(
            decoration: BoxDecoration(
              color: theme.recessedSurfaceOn(theme.codeCardSurface),
              borderRadius: const BorderRadius.vertical(
                top: Radius.circular(BistreRadius.r12),
              ),
            ),
            child: Padding(
              padding: const EdgeInsetsDirectional.symmetric(
                horizontal: 12,
                vertical: 7,
              ),
              child: Row(
                children: <Widget>[
                  BistreIcon(
                    BistreUiIcon.code,
                    size: 14,
                    color: theme.inkMuted,
                  ),
                  const SizedBox(width: 6),
                  InkText(
                    'RUST  |  WAL.RS',
                    role: InkTextRole.sectionEyebrow,
                    color: theme.inkMuted,
                    tabularFigures: true,
                  ),
                  const Spacer(),
                  BistreIcon(
                    BistreUiIcon.copy,
                    size: 14,
                    color: theme.inkSecondary,
                  ),
                  const SizedBox(width: 4),
                  InkText.caption('Copy', color: theme.inkSecondary),
                ],
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(12, 10, 12, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                for (var i = 0; i < lines.length; i++)
                  Padding(
                    padding: const EdgeInsetsDirectional.only(bottom: 2),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        SizedBox(
                          width: 22,
                          child: InkText(
                            '${i + 1}',
                            role: InkTextRole.codeBlock,
                            color: theme.inkMuted,
                            tabularFigures: true,
                          ),
                        ),
                        Expanded(
                          child: InkText(
                            lines[i],
                            role: InkTextRole.codeBlock,
                            color: theme.inkPrimary,
                          ),
                        ),
                      ],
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

class _ShowcaseComposer extends StatelessWidget {
  const _ShowcaseComposer({required this.spec, required this.mobile});

  final StyleDirectionSpec spec;
  final bool mobile;

  @override
  Widget build(BuildContext context) {
    final theme = spec.theme;
    final focusShadows = spec.showFocusRingSample
        ? calibratedFocusRingShadows(theme)
        : null;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.bgElevated,
        borderRadius: BorderRadius.circular(spec.composerRadius),
        border: Border.all(
          color: spec.showFocusRingSample
              ? calibratedFocusRingColor(theme)
              : theme.borderHairline,
        ),
        boxShadow: focusShadows,
      ),
      child: Padding(
        padding: EdgeInsetsDirectional.fromSTEB(
          mobile ? 10 : 14,
          mobile ? 10 : 12,
          mobile ? 10 : 12,
          mobile ? 8 : 10,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            InkText(
              mobile
                  ? 'Ask a follow-up...'
                  : 'Ask a follow-up or mention @crates/bistre-storage...',
              color: theme.inkMuted,
            ),
            SizedBox(height: mobile ? 10 : 12),
            Row(
              children: <Widget>[
                if (mobile)
                  _MobileTouchButton(
                    key: ValueKey<String>('mobile_add_${spec.id}'),
                    icon: BistreUiIcon.plus,
                    color: theme.inkSecondary,
                  )
                else
                  _DesktopIconSlot(
                    icon: BistreUiIcon.plus,
                    color: theme.inkSecondary,
                  ),
                const SizedBox(width: 6),
                DecoratedBox(
                  decoration: BoxDecoration(
                    color: theme.bgSurface,
                    borderRadius: BistreRadius.control,
                    border: spec.borderlessTonal
                        ? null
                        : Border.all(color: theme.borderHairline),
                  ),
                  child: Padding(
                    padding: EdgeInsetsDirectional.symmetric(
                      horizontal: 10,
                      vertical: mobile ? 10 : 6,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        InkText.compact(
                          mobile ? 'reasoner-32b' : 'bistre-reasoner-32b',
                          color: theme.inkPrimary,
                        ),
                        const SizedBox(width: 6),
                        BistreIcon(
                          BistreUiIcon.chevronDown,
                          size: 16,
                          color: theme.inkMuted,
                        ),
                      ],
                    ),
                  ),
                ),
                const Spacer(),
                _MetaText(spec: spec, text: '14%'),
                const SizedBox(width: 8),
                if (mobile)
                  _MobileTouchButton(
                    key: ValueKey<String>('mobile_mic_${spec.id}'),
                    icon: BistreUiIcon.mic,
                    color: theme.inkSecondary,
                  )
                else
                  _DesktopIconSlot(
                    icon: BistreUiIcon.mic,
                    color: theme.inkSecondary,
                  ),
                const SizedBox(width: 6),
                SizedBox(
                  key: mobile
                      ? ValueKey<String>('mobile_send_${spec.id}')
                      : null,
                  width: mobile ? 44 : 32,
                  height: mobile ? 44 : 32,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: theme.accentWax,
                      borderRadius: BistreRadius.control,
                    ),
                    child: Center(
                      child: BistreIcon(
                        BistreUiIcon.send,
                        size: 16,
                        color: theme.onAccentWax,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _DesktopIconSlot extends StatelessWidget {
  const _DesktopIconSlot({required this.icon, required this.color});

  final BistreUiIcon icon;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 32,
      height: 32,
      child: Center(child: BistreIcon(icon, size: 16, color: color)),
    );
  }
}

class _MobileTouchButton extends StatelessWidget {
  const _MobileTouchButton({
    super.key,
    required this.icon,
    required this.color,
  });

  final BistreUiIcon icon;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 44,
      height: 44,
      child: Center(child: BistreIcon(icon, size: 18, color: color)),
    );
  }
}

class _MetaText extends StatelessWidget {
  const _MetaText({required this.spec, required this.text});

  final StyleDirectionSpec spec;
  final String text;

  @override
  Widget build(BuildContext context) {
    return InkText(
      text,
      role: spec.monoMetadata ? InkTextRole.codeBlock : InkTextRole.captionMeta,
      color: spec.theme.inkMuted,
      tabularFigures: true,
      singleLine: true,
    );
  }
}

class _MetaTag extends StatelessWidget {
  const _MetaTag({required this.spec, required this.text});

  final StyleDirectionSpec spec;
  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = spec.theme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.activeSelectionFill(spec.bgSidebar),
        borderRadius: BistreRadius.tiny,
      ),
      child: Padding(
        padding: const EdgeInsetsDirectional.symmetric(
          horizontal: 5,
          vertical: 2,
        ),
        child: InkText(
          text,
          role: InkTextRole.sectionEyebrow,
          color: theme.accentBrass,
          tabularFigures: true,
        ),
      ),
    );
  }
}
