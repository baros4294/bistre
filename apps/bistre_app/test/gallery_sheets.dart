/// Composite sheet builders and multi-provider fixture helpers for `gallery_test.dart`.
library;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_color_picker.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_asides.dart';
import 'package:bistre_app/features/chat/feed/usage_details_pill.dart';
import 'package:bistre_app/features/chat/markdown/code_syntax_highlighter.dart';
import 'package:bistre_app/features/chat/markdown/syntax_specimen.dart';
import 'package:bistre_app/features/chat/overlays/chat_overlays.dart';
import 'package:bistre_app/features/chat/overlays/floating_voice_pill.dart';
import 'package:bistre_app/features/chat/timeline/inline_sources_drawer.dart';
import 'package:bistre_app/features/settings/appearance/appearance_theme_customizer.dart';
import 'package:bistre_app/features/settings/appearance/shortcuts_settings_view.dart';
import 'package:bistre_app/features/settings/providers/model_picker_field.dart';
import 'package:bistre_app/features/settings/providers/provider_subpages.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/studio/runs_dock_panel.dart';
import 'package:flutter/widgets.dart';

import 'support/fake_context.dart' show kTestChatModel, kTestMiniModel;
import 'support/gallery_gateway.dart';

const List<(String, bool)> _kContrastMatrix = <(String, bool)>[
  ('day', false),
  ('day', true),
  ('night', false),
  ('night', true),
];
const List<(String, String)> _kPresetSyntaxPairs = <(String, String)>[
  ('day', 'sepia_warm'),
  ('day', 'github_light'),
  ('night', 'espresso_amber'),
  ('night', 'slate_dark'),
];
const String _kSyntaxSample =
    '// WCAG syntax check\n'
    'pub fn run_wal(limit: usize) -> Result<&str, Error> {\n'
    '    let mode = "TRUNCATE";\n'
    '    Ok(mode)\n'
    '}';

/// Exposes multiple stored API keys on OpenAI so Settings > Providers renders the multi-key list.
void seedMultiKeyProvider(GalleryGateway gw) {
  gw.on<List<String>>(
    'getProviderApiKeys',
    (c) => (c.arg(0) as String?) == 'openai'
        ? const <String>['••••primary-a1b2', '••••backup-c3d4']
        : const <String>[],
  );
}

Widget _sheetGrid(
  int rows,
  int cols,
  double pad,
  Widget Function(int i) cell,
) => Column(
  children: [
    for (var r = 0; r < rows; r++)
      Expanded(
        child: Row(
          children: [
            for (var c = 0; c < cols; c++)
              Expanded(
                child: Padding(
                  padding: EdgeInsets.all(pad),
                  child: cell(r * cols + c),
                ),
              ),
          ],
        ),
      ),
  ],
);

Widget buildHighContrastGrid() {
  const usage = NodeUsageMeta(
    providerId: 'openai',
    providerName: 'OpenAI',
    modelId: kTestChatModel,
    inputTokens: 1240,
    outputTokens: 380,
    cachedInputTokens: 960,
    costMicros: 4200,
    elapsedMs: 1850,
    decodeMs: 1200,
    decodeTokens: 78,
  );
  return _sheetGrid(
    2,
    2,
    6,
    (i) => _highContrastTile(
      _kContrastMatrix[i].$1,
      usage,
      highContrast: _kContrastMatrix[i].$2,
    ),
  );
}

Widget _highContrastTile(
  String presetId,
  NodeUsageMeta usage, {
  required bool highContrast,
}) {
  final isDark = presetId == 'night';
  final theme = BistreThemeData.resolve(
    isDark: isDark,
    themeId: presetId,
    highContrast: highContrast,
  );
  return BistreTheme(
    data: theme,
    child: DecoratedBox(
      decoration: BoxDecoration(
        color: theme.bgCanvas,
        border: Border.all(color: theme.borderHairline, width: 1.5),
        borderRadius: BistreRadius.card,
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                InkText(
                  '${isDark ? 'Dark' : 'Light'}${highContrast ? ' (High Contrast)' : ''}',
                  role: InkTextRole.titleMedium,
                ),
                const Spacer(),
                FolioSurface(
                  tone: FolioTone.plate,
                  padding: BistreSpacing.xy(10, 4),
                  borderColor: theme.statusOk,
                  child: InkText.caption(
                    highContrast ? 'WCAG AAA' : 'WCAG AA',
                    color: theme.statusOk,
                    singleLine: true,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            InkText(
              'Primary body ink & secondary caption contrast verification.',
              role: InkTextRole.bodyCompact,
              color: theme.inkSecondary,
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                EngravedButton(
                  label: 'Primary Action',
                  primary: true,
                  onPressed: () {},
                ),
                InkChip(label: 'Active', selected: true, onSelected: () {}),
                InkChip(label: 'Idle', selected: false, onSelected: () {}),
              ],
            ),
            const SizedBox(height: 10),
            UsageDetailsPill(
              usage: usage,
              summaryText: '1,240 -> 380 tok · 64.5 t/s · \$0.0042',
            ),
            const SizedBox(height: 6),
            Directionality(
              textDirection: TextDirection.rtl,
              child: UsageDetailsPill(
                usage: usage,
                summaryText: '1,240 -> 380 رمز · 64.5 ت/ث',
              ),
            ),
            const SizedBox(height: 8),
            DecoratedBox(
              decoration: BoxDecoration(
                color: theme.codeCardSurface,
                borderRadius: BistreRadius.surface,
                border: Border.all(color: theme.borderHairline),
              ),
              child: Padding(
                padding: const EdgeInsets.all(8),
                child: Text.rich(
                  highlightCodeSpans(_kSyntaxSample, theme, language: 'rust'),
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

Widget buildFourPresetsSyntaxGrid() => _sheetGrid(
  2,
  2,
  6,
  (i) =>
      _presetSyntaxTile(_kPresetSyntaxPairs[i].$1, _kPresetSyntaxPairs[i].$2),
);

Widget _presetSyntaxTile(String presetId, String syntaxId) {
  final preset = BistreThemePreset.tryById(presetId);
  final theme = BistreThemeData.resolve(
    isDark: preset?.theme.isDark ?? false,
    themeId: presetId,
    syntaxThemeId: syntaxId,
  );
  final modeLabel = theme.isDark ? 'dark' : 'light';
  return BistreTheme(
    data: theme,
    child: DecoratedBox(
      decoration: BoxDecoration(
        color: theme.bgCanvas,
        border: Border.all(
          color: theme.reducedEffects
              ? theme.borderControl
              : theme.borderHairline,
        ),
        borderRadius: BistreRadius.card,
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: InkText(
                    '$presetId · $syntaxId',
                    role: InkTextRole.captionMeta,
                    color: theme.inkPrimary,
                    fontWeight: FontWeight.w600,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                InkText.caption(
                  modeLabel,
                  color: theme.inkMuted,
                  fontWeight: FontWeight.w500,
                ),
              ],
            ),
            const SizedBox(height: 10),
            Expanded(
              child: Align(
                alignment: Alignment.topCenter,
                child: BistreSyntaxSpecimen(metaLabel: syntaxId),
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

Widget buildAsidesSheet(FolioController ctrl) {
  const previewAtt = ComposerAttachment(
    id: 'att-1',
    name: 'schema_migration_v18.sql',
    mimeType: 'text/plain',
    sizeBytes: 4120,
    path: '',
    inlineReference: 'crates/bistre-storage/src/migrations.rs:1-40',
  );
  const sources = <EngineGroundingSource>[
    EngineGroundingSource(
      nodeId: 'n-2b',
      url: 'https://sqlite.org/wal.html',
      title: 'SQLite Write-Ahead Logging',
      citedText: 'WAL provides significantly faster concurrent reads.',
    ),
    EngineGroundingSource(
      nodeId: 'n-2b',
      url: 'https://sqlite.org/fts5.html',
      title: 'SQLite FTS5 Extension',
    ),
  ];
  return _quadSplit(
    MediaQuery(
      data: const MediaQueryData(size: Size(650, 580)),
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ComposerAsides(controller: ctrl),
            const SizedBox(height: 10),
            FloatingVoicePill(controller: ctrl),
          ],
        ),
      ),
    ),
    Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InlineSourcesDrawer(
          sources: sources,
          onOpenLink: (_) {},
          onCopyLink: (_) {},
          reduceMotionOverride: true,
        ),
        const SizedBox(height: 12),
        Expanded(child: RunsDockPanel(controller: ctrl)),
      ],
    ),
    ClipRect(
      child: MediaQuery(
        data: const MediaQueryData(size: Size(650, 380)),
        child: PinnedRepliesModal(controller: ctrl, onClose: () {}),
      ),
    ),
    ClipRect(
      child: MediaQuery(
        data: const MediaQueryData(size: Size(650, 380)),
        child: AttachmentViewerModal(
          attachment: previewAtt,
          reduceMotionOverride: true,
          onClose: () {},
        ),
      ),
    ),
    topFlex: 3,
    bottomFlex: 2,
  );
}

Widget buildSettingsControlsSheet({
  required FolioController ctrl,
  required TextEditingController headersCtrl,
  required TextEditingController bodyCtrl,
  required TextEditingController modelCtrl,
  required FocusNode headersFocus,
  required FocusNode bodyFocus,
  required FocusNode modelFocus,
  required GlobalKey<NavigatorState> navKey,
}) {
  final provider = ctrl.providers.first;
  return _quadSplit(
    SingleChildScrollView(
      child: ProviderAdvancedSubpage(
        controller: ctrl,
        provider: provider,
        initialConfig: const ProviderAdvancedConfig(),
        headersCtrl: headersCtrl,
        headersFocus: headersFocus,
        bodyCtrl: bodyCtrl,
        bodyFocus: bodyFocus,
        onBack: () {},
        onSaved: (_) {},
      ),
    ),
    SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AppearanceThemeCustomizer(controller: ctrl),
          const SizedBox(height: 8),
          BistreColorPicker(
            color: BistreThemeData.warmSepia.accentWax,
            contrastAgainst: BistreThemeData.warmSepia.bgCanvas,
            compact: true,
            onChanged: (_) {},
          ),
          const SizedBox(height: 8),
          MediaQuery(
            data: const MediaQueryData(
              size: Size(640, 460),
              textScaler: TextScaler.linear(2.0),
            ),
            child: BistreDropdown<String>(
              selected: kTestChatModel,
              onSelected: (_) {},
              options: const <BistreDropdownOption<String>>[
                BistreDropdownOption(
                  value: kTestChatModel,
                  label: 'Test Chat Model',
                ),
                BistreDropdownOption(
                  value: kTestMiniModel,
                  label: 'Test Mini Model',
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
          ModelPickerField(
            controller: ctrl,
            providerId: provider.id,
            textController: modelCtrl,
            focusNode: modelFocus,
            placeholder: 'Select model',
            onSelectedModel: (_) {},
          ),
        ],
      ),
    ),
    SingleChildScrollView(
      child: ShortcutsSettingsView(controller: ctrl, embedded: true),
    ),
    ClipRect(
      child: MediaQuery(
        data: const MediaQueryData(size: Size(660, 440)),
        child: Navigator(
          key: navKey,
          onGenerateRoute: (_) => PageRouteBuilder<void>(
            pageBuilder: (_, _, _) => const SizedBox.expand(),
          ),
        ),
      ),
    ),
  );
}

Widget _quadSplit(
  Widget a,
  Widget b,
  Widget c,
  Widget d, {
  int topFlex = 1,
  int bottomFlex = 1,
}) => Column(
  children: [
    Expanded(
      flex: topFlex,
      child: Row(
        children: [
          Expanded(child: a),
          const SizedBox(width: 12),
          Expanded(child: b),
        ],
      ),
    ),
    const SizedBox(height: 12),
    Expanded(
      flex: bottomFlex,
      child: Row(
        children: [
          Expanded(child: c),
          const SizedBox(width: 12),
          Expanded(child: d),
        ],
      ),
    ),
  ],
);
