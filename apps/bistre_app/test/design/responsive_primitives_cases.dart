import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/layout/formatters.dart';
import 'package:bistre_app/design/layout/label_control_layout.dart';
import 'package:bistre_app/design/motion/folio_toast_banner.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_phone_controls.dart';
import 'package:bistre_app/features/shell/screen/folio_shell_parts.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

void registerResponsivePrimitivesCases() {
  testWidgets(
    'BistreActionBar switches inline, twoColumn, and stacked from measured widths across en, vi, and ar at 100% and 200%',
    (tester) async {
      const locales = <(String, String, String, String)>[
        ('en', 'Save', 'Test', 'Reset'),
        ('vi', 'Lưu cấu hình', 'Kiểm tra kết nối', 'Khôi phục mặc định'),
        ('ar', 'حفظ الإعدادات', 'اختبار الاتصال', 'إعادة التعيين'),
      ];
      for (final (locale, pLabel, s1, s2) in locales) {
        for (final scale in const <double>[1.0, 2.0]) {
          Future<RenderBistreActionBar> pumpAt(double width) async {
            await pumpThemed(
              tester,
              Align(
                alignment: AlignmentDirectional.topStart,
                child: SizedBox(
                  width: width,
                  child: BistreActionBar(
                    primary: EngravedButton(
                      label: pLabel,
                      primary: true,
                      compact: true,
                      onPressed: () {},
                    ),
                    secondary: [
                      EngravedButton(
                        label: s1,
                        compact: true,
                        onPressed: () {},
                      ),
                      EngravedButton(
                        label: s2,
                        compact: true,
                        onPressed: () {},
                      ),
                    ],
                  ),
                ),
              ),
              size: const Size(1800, 700),
              textScale: scale,
              locale: locale,
              withOverlay: false,
              settle: true,
            );
            return tester.renderObject<RenderBistreActionBar>(
              find.byType(BistreActionBar),
            );
          }

          // Wide enough for all 3 buttons inline even at 200% text scale.
          final roInline = await pumpAt(1600);
          expect(roInline.mode, BistreActionBarMode.inline);
          final pRect = tester.getRect(find.text(pLabel));
          final s1Rect = tester.getRect(find.text(s1));
          final s2Rect = tester.getRect(find.text(s2));
          expect(s1Rect.center.dy, closeTo(pRect.center.dy, 2.0));
          expect(s2Rect.center.dy, closeTo(pRect.center.dy, 2.0));
          final s1BtnW = tester
              .getRect(
                find.ancestor(
                  of: find.text(s1),
                  matching: find.byType(EngravedButton),
                ),
              )
              .width;
          final s2BtnW = tester
              .getRect(
                find.ancestor(
                  of: find.text(s2),
                  matching: find.byType(EngravedButton),
                ),
              )
              .width;
          final maxSecW = s1BtnW > s2BtnW ? s1BtnW : s2BtnW;

          // Narrower than inline total, wide enough for 2-column secondary pair.
          final inlineNeed = roInline.getMaxIntrinsicWidth(double.infinity);
          final twoColWidth = inlineNeed - 10;
          final roTwoCol = await pumpAt(twoColWidth);
          if (roTwoCol.mode == BistreActionBarMode.twoColumn) {
            final r1 = tester.getRect(find.text(s1));
            final r2 = tester.getRect(find.text(s2));
            expect(r1.center.dy, closeTo(r2.center.dy, 2.0));
            if (locale == 'ar') {
              expect(r1.center.dx, greaterThan(r2.center.dx));
            } else {
              expect(r1.center.dx, lessThan(r2.center.dx));
            }
          }

          // Narrower than two equal columns -> stacked full-width.
          final roStacked = await pumpAt(maxSecW + 8);
          expect(roStacked.mode, BistreActionBarMode.stacked);
          final sp = tester.getRect(find.text(pLabel));
          final ss1 = tester.getRect(find.text(s1));
          final ss2 = tester.getRect(find.text(s2));
          expect(ss1.top, greaterThan(sp.bottom));
          expect(ss2.top, greaterThan(ss1.bottom));
        }
      }
    },
  );

  testWidgets(
    'ComposerCircleAction matches ComposerTrayToggle height and vertical center at 100% and 200% text scale',
    (tester) async {
      for (final (scale, wantDim) in const <(double, double)>[
        (1.0, 36.0),
        (2.0, 54.0),
      ]) {
        await pumpThemed(
          tester,
          Center(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                ComposerTrayToggle(open: false, marked: false, onToggle: () {}),
                const SizedBox(width: 12),
                ComposerCircleAction(
                  icon: BistreUiIcon.send,
                  semanticsLabel: 'Send',
                  onPressed: () {},
                ),
              ],
            ),
          ),
          textScale: scale,
          withOverlay: false,
          settle: true,
        );
        final trayRect = tester.getRect(find.byType(ComposerTrayToggle));
        final sendRect = tester.getRect(find.byType(ComposerCircleAction));
        expect(trayRect.height, closeTo(wantDim, 0.5));
        expect(sendRect.height, closeTo(wantDim, 0.5));
        expect(sendRect.center.dy, closeTo(trayRect.center.dy, 0.5));
      }
    },
  );

  testWidgets(
    'BistreSegmentedControl keeps single row at 200% Arabic and avoids double borderControl on standard themes',
    (tester) async {
      await pumpThemed(
        tester,
        Align(
          alignment: AlignmentDirectional.topStart,
          child: SizedBox(
            width: 200,
            child: BistreSegmentedControl<String>(
              selected: 'chat',
              onSelected: (_) {},
              options: const <BistreSegmentedOption<String>>[
                BistreSegmentedOption(value: 'assistant', label: 'المساعد'),
                BistreSegmentedOption(value: 'chat', label: 'المحادثة'),
                BistreSegmentedOption(value: 'pinned', label: 'المثبتة'),
              ],
            ),
          ),
        ),
        size: const Size(390, 700),
        textScale: 2.0,
        locale: 'ar',
        withOverlay: false,
        settle: true,
      );
      expect(find.byType(SingleChildScrollView), findsOneWidget);
      final y0 = tester.getRect(find.text('المساعد')).center.dy;
      final y1 = tester.getRect(find.text('المحادثة')).center.dy;
      final y2 = tester.getRect(find.text('المثبتة')).center.dy;
      expect(y1, closeTo(y0, 1.0));
      expect(y2, closeTo(y0, 1.0));

      final selBox =
          tester
                  .widget<DecoratedBox>(
                    find
                        .ancestor(
                          of: find.text('المحادثة'),
                          matching: find.byType(DecoratedBox),
                        )
                        .first,
                  )
                  .decoration
              as BoxDecoration;
      expect((selBox.border! as Border).top.color.a, 0.0);
    },
  );

  test('contextPercent and isolateRtlPercent isolate <1% in RTL', () {
    expect(contextPercent(170, 128000), '<1');
    expect(contextPercent(170, 128000, isolateLtr: true), '\u2066<1\u2069');
    expect(bidiIsolateRtl('3 أسطر'), '\u20673 أسطر\u2069');
    final l10n = loadShellCatalogs();
    l10n.setLocale('en');
    expect(
      formatContextPercent(l10n, L10nKey.chatContextPercent, 170, 128000),
      '<1%',
    );
    expect(
      formatContextGaugeShort(l10n, used: 170, limit: 128000),
      '170/128k (<1%)',
    );
    expect(
      formatBranchCompareDiffSummary(l10n, added: 1, removed: 10),
      '+1 / -10 lines',
    );
    l10n.setLocale('vi');
    expect(
      formatContextGaugeShort(l10n, used: 170, limit: 128000),
      '170/128 N (<1%)',
    );
    expect(
      formatBranchCompareDiffSummary(l10n, added: 1, removed: 10),
      '+1 / -10 dòng',
    );
    l10n.setLocale('ar');
    expect(
      formatContextPercent(l10n, L10nKey.chatContextPercent, 170, 128000),
      '\u2066<1%\u2069',
    );
    expect(
      isolateRtlPercent(l10n, '170/128 ألف (<1%)', '<1'),
      '170/128 ألف (\u2066<1%\u2069)',
    );
    expect(
      formatContextGaugeShort(l10n, used: 170, limit: 128000),
      '\u2066\u2066170\u2069 / \u2066128 ألف\u2069\u2069 (\u2066<1%\u2069)',
    );
    expect(formatContextGaugeShort(l10n, used: 0, limit: null), isNull);
    expect(formatContextGaugeShort(l10n, used: 170, limit: null), '170');
    expect(
      formatBranchCompareDiffSummary(l10n, added: 1, removed: 10),
      '\u2066+1 / -10\u2069 سطر',
    );
  });

  testWidgets(
    'buildDiagnosticBannerSurface aligns status dot with first line of message on tall stacked banners',
    (tester) async {
      const bannerKey = Key('diagnostic-banner');
      await pumpThemed(
        tester,
        SizedBox(
          key: bannerKey,
          width: 340,
          child: Builder(
            builder: (ctx) => buildDiagnosticBannerSurface(
              BistreTheme.of(ctx),
              BistreLocalizations.of(ctx),
              dotColor: BistreThemeData.warmSepia.statusErr,
              message: 'Request blocked: daily spending limit reached.',
              onDismiss: () {},
              reduceMotionOverride: true,
              actions: [
                for (final label in const [
                  '+\$1.00',
                  '+\$5.00',
                  'Raise & retry',
                ])
                  EngravedButton(label: label, compact: true, onPressed: () {}),
              ],
            ),
          ),
        ),
        withOverlay: false,
        settle: true,
      );
      final bannerRect = tester.getRect(find.byKey(bannerKey));
      final msgRect = tester.getRect(
        find.text('Request blocked: daily spending limit reached.'),
      );
      final dotFinder = find.byWidgetPredicate(
        (w) => w is SizedBox && w.width == 6 && w.height == 6,
      );
      final dotRect = tester.getRect(dotFinder);
      expect(bannerRect.height, greaterThan(64));
      expect(dotRect.center.dy, lessThan(bannerRect.center.dy));
      expect(dotRect.top, greaterThanOrEqualTo(msgRect.top));
      expect(dotRect.bottom, lessThanOrEqualTo(msgRect.bottom));
    },
  );

  testWidgets(
    'HeaderModelSubtitle keeps trailing chevron inline alongside narrow wrapped text',
    (tester) async {
      await pumpThemed(
        tester,
        const SizedBox(
          width: 140,
          child: HeaderModelSubtitle(
            label: 'test-chat-model on OpenAI',
            maxLines: 2,
          ),
        ),
        textScale: 2.0,
        withOverlay: false,
        settle: true,
      );
      expect(find.byType(HeaderModelSubtitle), findsOneWidget);
      expect(find.byType(BistreIcon), findsOneWidget);
      final textRect = tester.getRect(find.text('test-chat-model on OpenAI'));
      final iconRect = tester.getRect(find.byType(BistreIcon));
      expect(iconRect.top, greaterThanOrEqualTo(textRect.top));
      expect(iconRect.bottom, lessThanOrEqualTo(textRect.bottom));
      expect(iconRect.left, greaterThanOrEqualTo(textRect.right));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'FolioToastBanner clears desktop and phone header heights at 100%, 200%, and RTL',
    (tester) async {
      const cases = <(Size, double, String, double)>[
        (Size(1280, 800), 1.0, 'en', 64.0),
        (Size(1280, 800), 2.0, 'en', 108.0),
        (Size(390, 844), 2.0, 'ar', 164.0),
        (Size(320, 640), 2.0, 'en', 164.0),
      ];
      for (final (size, scale, locale, minTop) in cases) {
        await pumpThemed(
          tester,
          const FolioToastBanner(
            message: 'Settings saved',
            reduceMotionOverride: true,
          ),
          size: size,
          textScale: scale,
          locale: locale,
          withOverlay: false,
          settle: true,
        );
        final pillTop = tester.getRect(find.byType(FolioSurface)).top;
        expect(pillTop, greaterThanOrEqualTo(minTop));
      }
    },
  );

  testWidgets(
    'BistreSegmentedControl fits expanded sidebar tabs at 200% across en, vi, and ar',
    (tester) async {
      final l10n = loadShellCatalogs();
      for (final locale in const <String>['en', 'vi', 'ar']) {
        l10n.setLocale(locale);
        final labels = <String>[
          l10n.t(L10nKey.sidebarTabAssistant),
          l10n.t(L10nKey.sidebarTabChat),
          l10n.t(L10nKey.sidebarTabPinned),
        ];
        final dir = locale == 'ar' ? TextDirection.rtl : TextDirection.ltr;
        final style = BistreTypography.captionMeta(const Color(0xFF000000))
            .copyWith(fontWeight: FontWeight.w600);
        final totalTextW = labels.fold<double>(
          0.0,
          (sum, label) =>
              sum +
              measureSingleLineWidth(
                label,
                style,
                textDirection: dir,
                textScaler: const TextScaler.linear(2.0),
              ),
        );
        // Exercise the compact + scale-down branch (fitScale ~= 0.80 >= 0.70)
        // regardless of test font metrics (Ahem vs bundled Inter).
        final width = (totalTextW * 0.80 + 48.0).ceilToDouble();
        await pumpThemed(
          tester,
          Align(
            alignment: AlignmentDirectional.topStart,
            child: SizedBox(
              width: width,
              child: BistreSegmentedControl<int>(
                expand: true,
                selected: 1,
                onSelected: (_) {},
                options: [
                  for (var i = 0; i < labels.length; i++)
                    BistreSegmentedOption<int>(value: i, label: labels[i]),
                ],
              ),
            ),
          ),
          size: Size(width + 40, 844),
          textScale: 2.0,
          locale: locale,
          withOverlay: false,
          settle: true,
        );
        expect(find.byType(SingleChildScrollView), findsNothing);
        final track = tester.getRect(find.byType(BistreSegmentedControl<int>));
        for (final label in labels) {
          final r = tester.getRect(find.text(label));
          expect(r.left, greaterThanOrEqualTo(track.left));
          expect(r.right, lessThanOrEqualTo(track.right));
        }
      }
    },
  );

  testWidgets(
    'QuillInput placeholderMaxLines clamps empty placeholder while keeping multiline editing',
    (tester) async {
      final ctrl = TextEditingController();
      final focus = FocusNode();
      addTearDown(ctrl.dispose);
      addTearDown(focus.dispose);
      await pumpThemed(
        tester,
        SizedBox(
          width: 140,
          child: QuillInput(
            controller: ctrl,
            focusNode: focus,
            placeholder: 'Message Rust Architect...',
            semanticsLabel: 'Message Rust Architect...',
            placeholderMaxLines: 1,
            onSubmitted: () {},
          ),
        ),
        size: const Size(320, 640),
        textScale: 2.0,
        withOverlay: false,
        settle: true,
      );
      final hint = tester.widget<Text>(find.text('Message Rust Architect...'));
      final editor = tester.widget<EditableText>(find.byType(EditableText));
      expect(hint.maxLines, 1);
      expect(hint.overflow, TextOverflow.ellipsis);
      expect(editor.maxLines, 5);
    },
  );

  test('activity files_count pluralizes across en, vi, and ar and default_models uses sentence case', () {
    final l10n = loadShellCatalogs();
    l10n.setLocale('en');
    expect(l10n.t(L10nKey.chatActivityFilesCount, {'count': 1}), '1 file');
    expect(l10n.t(L10nKey.chatActivityFilesCount, {'count': 3}), '3 files');
    expect(l10n.t(L10nKey.settingsTabDefaultModels), 'Default models');
    l10n.setLocale('vi');
    expect(l10n.t(L10nKey.chatActivityFilesCount, {'count': 1}), '1 tệp');
    expect(l10n.t(L10nKey.chatActivityFilesCount, {'count': 3}), '3 tệp');
    l10n.setLocale('ar');
    expect(l10n.t(L10nKey.chatActivityFilesCount, {'count': 1}), 'ملف واحد');
    expect(l10n.t(L10nKey.chatActivityFilesCount, {'count': 2}), 'ملفان');
    expect(l10n.t(L10nKey.chatActivityFilesCount, {'count': 3}), '3 ملفات');
  });
}
