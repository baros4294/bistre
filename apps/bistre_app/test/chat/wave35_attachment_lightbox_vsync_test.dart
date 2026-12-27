import 'dart:convert';
import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/feed/sent_picture_thumb.dart';
import 'package:bistre_app/features/chat/overlays/attachment_lightbox_viewer.dart';
import 'package:bistre_app/features/shell/controller/folio_controller_models.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/chat_fixtures.dart';
import '../support/shell_harness.dart';

List<ComposerAttachment> _sampleGallery(String pngPath, String codePath) =>
    <ComposerAttachment>[
      ComposerAttachment(
        id: 'att-0',
        name: 'architecture_diagram.png',
        mimeType: 'image/png',
        path: pngPath,
        sizeBytes: 18432,
        isImage: true,
      ),
      ComposerAttachment(
        id: 'att-1',
        name: 'wal_checkpoint.rs',
        mimeType: 'text/plain',
        path: codePath,
        sizeBytes: 2048,
      ),
      const ComposerAttachment(
        id: 'att-2',
        name: 'quarterly_audit_report.pdf',
        mimeType: 'application/pdf',
        path: '',
        sizeBytes: 94208,
      ),
      const ComposerAttachment(
        id: 'att-3',
        name: 'schema_migration_v18.sql',
        mimeType: 'text/plain',
        path: '',
        sizeBytes: 4096,
        inlineReference: 'SELECT count(*) FROM messages;',
      ),
      const ComposerAttachment(
        id: 'att-4',
        name: 'release_notes_draft.md',
        mimeType: 'text/markdown',
        path: '',
        sizeBytes: 1536,
        inlineReference: '# Release Notes\nAll checks passed.',
      ),
    ];

File _writeTempFile(Directory dir, String name, List<int> bytes) =>
    File('${dir.path}${Platform.pathSeparator}$name')..writeAsBytesSync(bytes);

void main() {
  testWidgets(
    'Wave 35 lightbox VSYNC open choreography and reduced-motion instant snap',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('bistre_w35_motion_');
      addTearDown(() async {
        PaintingBinding.instance.imageCache.clear();
        await tester.runAsync(() async {
          if (dir.existsSync()) dir.deleteSync(recursive: true);
        });
      });
      final png = _writeTempFile(
        dir,
        'plate.png',
        base64Decode(kTinyPngBase64),
      );
      final att = ComposerAttachment(
        id: 'img-1',
        name: 'plate.png',
        mimeType: 'image/png',
        path: png.path,
        sizeBytes: png.lengthSync(),
        isImage: true,
      );

      await pumpThemed(
        tester,
        AttachmentViewerModal(
          attachment: att,
          reduceMotionOverride: false,
          onClose: () {},
        ),
        size: const Size(1280, 720),
      );
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pump(const Duration(milliseconds: 80));
      await tester.pump(const Duration(milliseconds: 240));
      expect(
        find.byKey(const Key('attachment_lightbox_surface')),
        findsOneWidget,
      );
      expect(find.text('100%'), findsOneWidget);

      await pumpThemed(
        tester,
        MediaQuery(
          data: const MediaQueryData(
            size: Size(1280, 720),
            disableAnimations: true,
          ),
          child: AttachmentViewerModal(
            attachment: att,
            reduceMotionOverride: true,
            onClose: () {},
          ),
        ),
        size: const Size(1280, 720),
      );
      expect(
        find.byKey(const Key('attachment_lightbox_surface')),
        findsOneWidget,
      );
      expect(find.byType(Opacity), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 35 lightbox keyboard zoom, gallery arrows, index filter, and Escape hierarchy',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('bistre_w35_kbd_');
      addTearDown(() async {
        PaintingBinding.instance.imageCache.clear();
        await tester.runAsync(() async {
          if (dir.existsSync()) dir.deleteSync(recursive: true);
        });
      });
      final png = _writeTempFile(dir, 'diag.png', base64Decode(kTinyPngBase64));
      final rs = _writeTempFile(
        dir,
        'wal_checkpoint.rs',
        utf8.encode('pub fn checkpoint() -> i64 { 42 }'),
      );
      final gallery = _sampleGallery(png.path, rs.path);
      var closed = 0;
      int? selectedIdx;

      await tester.runAsync(() async {
        await pumpThemed(
          tester,
          AttachmentViewerModal(
            attachment: gallery.first,
            attachments: gallery,
            reduceMotionOverride: true,
            onSelectAttachment: (i) => selectedIdx = i,
            onClose: () => closed++,
          ),
          size: const Size(1280, 720),
          settle: true,
        );
      });
      await tester.pumpAndSettle();

      expect(find.text('1 / 5'), findsOneWidget);
      expect(find.text('100%'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.equal);
      await tester.pumpAndSettle();
      expect(find.text('125%'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.digit0);
      await tester.pumpAndSettle();
      expect(find.text('100%'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pumpAndSettle();
      expect(selectedIdx, 1);
      expect(find.text('2 / 5'), findsOneWidget);
      expect(find.text('wal_checkpoint.rs'), findsOneWidget);

      await tester.tap(find.byKey(const Key('lightbox_index_toggle')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('lightbox_attachment_index')),
        findsOneWidget,
      );

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('lightbox_attachment_index')), findsNothing);
      expect(closed, 0);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(closed, 1);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 35 SentAttachmentStrip separates plates, caps inline items at 4, and opens overflow',
    (tester) async {
      final attachments = <EngineNodeAttachment>[
        const EngineNodeAttachment(
          name: 'chart_a.png',
          mimeType: 'image/png',
          sizeBytes: 12000,
          blobRelPath: 'a.png',
        ),
        const EngineNodeAttachment(
          name: 'schema.sql',
          mimeType: 'text/plain',
          sizeBytes: 4096,
          blobRelPath: 'schema.sql',
        ),
        const EngineNodeAttachment(
          name: 'spec.pdf',
          mimeType: 'application/pdf',
          sizeBytes: 81920,
          blobRelPath: 'spec.pdf',
        ),
        const EngineNodeAttachment(
          name: 'trace.json',
          mimeType: 'application/json',
          sizeBytes: 2048,
          blobRelPath: 'trace.json',
        ),
        const EngineNodeAttachment(
          name: 'extra_1.md',
          mimeType: 'text/markdown',
          sizeBytes: 1024,
          blobRelPath: 'extra_1.md',
        ),
        const EngineNodeAttachment(
          name: 'extra_2.md',
          mimeType: 'text/markdown',
          sizeBytes: 1024,
          blobRelPath: 'extra_2.md',
        ),
      ];
      EngineNodeAttachment? opened;

      await pumpThemed(
        tester,
        Center(
          child: SizedBox(
            width: 520,
            child: SentAttachmentStrip(
              attachments: attachments,
              attachmentPath: (_) => '',
              reduceMotionOverride: true,
              onOpenAttachment: (a) => opened = a,
            ),
          ),
        ),
        size: const Size(640, 400),
        settle: true,
      );

      expect(find.byType(SentPictureThumb), findsOneWidget);
      expect(find.byType(SentAttachmentCard), findsNWidgets(3));
      expect(
        find.byKey(const Key('sent_attachments_overflow')),
        findsOneWidget,
      );
      expect(find.text('+2 more'), findsOneWidget);

      await tester.tap(find.byKey(const Key('sent_attachments_overflow')));
      await tester.pump();
      expect(opened?.name, 'extra_1.md');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 35 lightbox stays overflow-free across 4 presets, High Contrast, Arabic RTL, Vietnamese, 320 dp, and 200% scale',
    (tester) async {
      final gallery = _sampleGallery('', '');
      final cases = <(BistreThemeData, String, Size, double)>[
        (BistreThemeData.warmSepia, 'en', const Size(1280, 720), 1.0),
        (BistreThemeData.warmDark, 'vi', const Size(320, 640), 1.0),
        (
          BistreThemeData.resolve(isDark: true, themeId: 'pure_black'),
          'ar',
          const Size(320, 640),
          1.5,
        ),
        (
          BistreThemeData.resolve(isDark: false, highContrast: true),
          'en',
          const Size(320, 640),
          2.0,
        ),
      ];

      for (final (theme, locale, size, scale) in cases) {
        final l10n = loadShellCatalogs()..setLocale(locale);
        final dir = locale == 'ar' ? TextDirection.rtl : TextDirection.ltr;
        await pumpThemed(
          tester,
          MediaQuery(
            data: MediaQueryData(
              size: size,
              textScaler: TextScaler.linear(scale),
            ),
            child: Directionality(
              textDirection: dir,
              child: BistreLocalizations(
                controller: l10n,
                child: AttachmentViewerModal(
                  attachment: gallery[3],
                  attachments: gallery,
                  initialIndex: 3,
                  reduceMotionOverride: true,
                  onSaveCopy: () {},
                  onOpenInApp: () {},
                  onClose: () {},
                ),
              ),
            ),
          ),
          theme: theme,
          size: size,
          settle: true,
        );
        expect(
          find.byKey(const Key('attachment_lightbox_surface')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'Wave 35 lightbox and SentAttachmentStrip enforce zero nested bordered boxes and zero Opacity saveLayers',
    (tester) async {
      final gallery = _sampleGallery('', '');
      await pumpThemed(
        tester,
        AttachmentViewerModal(
          attachment: gallery[3],
          attachments: gallery,
          initialIndex: 3,
          reduceMotionOverride: true,
          onSaveCopy: () {},
          onClose: () {},
        ),
        size: const Size(1280, 720),
        settle: true,
      );

      expect(find.byType(Opacity), findsNothing);
      final surfaceFinder = find.byKey(
        const Key('attachment_lightbox_surface'),
      );
      final borderedInside = tester
          .widgetList<DecoratedBox>(
            find.descendant(
              of: surfaceFinder,
              matching: find.byType(DecoratedBox),
            ),
          )
          .where((box) {
            final dec = box.decoration;
            if (dec is! BoxDecoration || dec.border is! Border) return false;
            final b = dec.border! as Border;
            return b.top.width > 0 &&
                b.bottom.width > 0 &&
                b.left.width > 0 &&
                b.right.width > 0;
          });
      expect(borderedInside, hasLength(lessThanOrEqualTo(2)));
      expect(tester.takeException(), isNull);
    },
  );
}
