import 'package:bistre_app/design/layout/label_control_layout.dart';
import 'package:bistre_app/design/layout/vertical_fuzzy_picker.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/primitives/user_avatar_thumb.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/gallery_harness.dart';

void _setView(WidgetTester tester, Size size) {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
}

double _centerY(Rect r) => (r.top + r.bottom) / 2.0;

void _expectAlignedCenterY(List<Rect> rects, {double tolerance = 1.5}) {
  expect(rects.length, greaterThanOrEqualTo(2));
  final centers = rects.map(_centerY).toList(growable: false);
  final minY = centers.reduce((a, b) => a < b ? a : b);
  final maxY = centers.reduce((a, b) => a > b ? a : b);
  expect(maxY - minY, lessThanOrEqualTo(tolerance));
}

Widget _harness({
  required Widget child,
  Size size = const Size(1280, 720),
  TextDirection dir = TextDirection.ltr,
  double textScale = 1.0,
  bool disableAnimations = false,
}) => MediaQuery(
  data: MediaQueryData(
    size: size,
    textScaler: TextScaler.linear(textScale),
    disableAnimations: disableAnimations,
  ),
  child: Directionality(
    textDirection: dir,
    child: BistreLocalizations(
      controller: BistreLocalizationController(
        initialLocale: dir == TextDirection.rtl ? 'ar' : 'en',
      ),
      child: BistreTheme(
        data: BistreThemeData.warmSepia,
        child: ViewportLayoutScope(
          child: ColoredBox(
            color: BistreThemeData.warmSepia.bgCanvas,
            child: Overlay(
              initialEntries: [
                OverlayEntry(
                  builder: (_) => Align(
                    alignment: AlignmentDirectional.topStart,
                    child: SizedBox(width: size.width, child: child),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  ),
);

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await loadBundledFonts();
  });

  testWidgets(
    'Desktop: LabelControlLayout, EngravedButton, QuillInput, and InkChip align within 1.5 dp',
    (tester) async {
      _setView(tester, const Size(1280, 720));
      final ctrl = TextEditingController();
      final focus = FocusNode();
      addTearDown(() {
        ctrl.dispose();
        focus.dispose();
      });

      await tester.pumpWidget(
        _harness(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 12,
              children: [
                LabelControlLayout(
                  key: const Key('lcl_row'),
                  label: const InkText.label('Workspace theme'),
                  control: EngravedButton(
                    key: const Key('lcl_btn'),
                    label: 'Apply',
                    compact: true,
                    onPressed: () {},
                  ),
                ),
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: LabelControlLayout(
                    key: const Key('lcl_unbounded'),
                    label: const InkText.label('Unbounded'),
                    control: EngravedButton(
                      label: 'Go',
                      compact: true,
                      onPressed: () {},
                    ),
                  ),
                ),
                Row(
                  spacing: 8,
                  children: [
                    EngravedButton(
                      key: const Key('sibling_btn'),
                      label: 'Save',
                      compact: true,
                      icon: BistreUiIcon.check,
                      onPressed: () {},
                    ),
                    BistreIconButton(
                      key: const Key('sibling_icon_btn'),
                      icon: BistreUiIcon.settings,
                      semanticsLabel: 'Settings',
                      onPressed: () {},
                    ),
                    InkChip(
                      key: const Key('sibling_chip'),
                      label: 'Draft',
                      selected: true,
                      onSelected: () {},
                    ),
                    Expanded(
                      child: QuillInput(
                        key: const Key('sibling_input'),
                        controller: ctrl,
                        focusNode: focus,
                        placeholder: 'Filter items',
                        semanticsLabel: 'Filter items',
                        maxLines: 1,
                        compact: true,
                        leading: const BistreIcon(
                          BistreUiIcon.search,
                          key: Key('input_lead'),
                          size: 14,
                        ),
                        trailing: const BistreIcon(
                          BistreUiIcon.chevronEnd,
                          key: Key('input_trail'),
                          size: 14,
                        ),
                        onSubmitted: () {},
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();

      expect(tester.takeException(), isNull);
      final lclRender = tester.renderObject<RenderLabelControlLayout>(
        find.byKey(const Key('lcl_row')),
      );
      expect(lclRender.isStacked, isFalse);
      _expectAlignedCenterY([
        tester.getRect(find.text('Workspace theme')),
        tester.getRect(find.byKey(const Key('lcl_btn'))),
      ]);
      _expectAlignedCenterY([
        tester.getRect(find.byKey(const Key('sibling_btn'))),
        tester.getRect(find.byKey(const Key('sibling_icon_btn'))),
        tester.getRect(find.byKey(const Key('sibling_chip'))),
        tester.getRect(find.byKey(const Key('sibling_input'))),
      ]);
      _expectAlignedCenterY([
        tester.getRect(find.byKey(const Key('input_lead'))),
        tester.getRect(find.byType(EditableText)),
        tester.getRect(find.byKey(const Key('input_trail'))),
      ]);
      expect(
        tester.getRect(find.byKey(const Key('lcl_unbounded'))).width,
        greaterThan(0),
      );
    },
  );

  testWidgets(
    'Mobile 360x780 @ 200% text scale & Arabic RTL: 48 dp touch targets, RTL direction, zero overflow',
    (tester) async {
      const mobileSize = Size(360, 780);
      _setView(tester, mobileSize);
      final ctrl = TextEditingController();
      final focus = FocusNode();
      addTearDown(() {
        ctrl.dispose();
        focus.dispose();
      });

      await tester.pumpWidget(
        _harness(
          size: mobileSize,
          dir: TextDirection.rtl,
          textScale: 2.0,
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 12,
              children: [
                LabelControlLayout(
                  key: const Key('rtl_lcl'),
                  label: const InkText.label('السمة'),
                  control: EngravedButton(
                    key: const Key('rtl_btn'),
                    label: 'تطبيق',
                    compact: true,
                    onPressed: () {},
                  ),
                ),
                Row(
                  spacing: 8,
                  children: [
                    BistreIconButton(
                      key: const Key('mobile_icon_btn'),
                      icon: BistreUiIcon.chevronEnd,
                      semanticsLabel: 'التالي',
                      onPressed: () {},
                    ),
                    InkChip(
                      key: const Key('mobile_chip'),
                      label: 'نشط',
                      selected: false,
                      onSelected: () {},
                    ),
                  ],
                ),
                QuillInput(
                  key: const Key('rtl_tech_input'),
                  controller: ctrl,
                  focusNode: focus,
                  placeholder: 'https://api.io',
                  semanticsLabel: 'Endpoint URL',
                  maxLines: 1,
                  compact: true,
                  technical: true,
                  onSubmitted: () {},
                ),
                FolioEmptyState.compact(
                  icon: BistreUiIcon.search,
                  title: 'لا توجد نتائج',
                  actionLabel: 'إعادة',
                  onAction: () {},
                ),
                FolioErrorFallback(
                  title: 'تعذر التحميل',
                  detail: 'فشل الاتصال بالخادم المحلي',
                  onRetry: () {},
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();

      expect(tester.takeException(), isNull);
      for (final key in const [
        Key('rtl_btn'),
        Key('mobile_icon_btn'),
        Key('mobile_chip'),
      ]) {
        final exp = tester.widget<TapTargetExpander>(
          find.descendant(
            of: find.byKey(key),
            matching: find.byType(TapTargetExpander),
          ),
        );
        expect(exp.minSize, greaterThanOrEqualTo(48.0));
      }
      final techEditable = tester.widget<EditableText>(
        find.descendant(
          of: find.byKey(const Key('rtl_tech_input')),
          matching: find.byType(EditableText),
        ),
      );
      expect(techEditable.textDirection, TextDirection.ltr);
      expect(
        Directionality.of(tester.element(find.text('https://api.io'))),
        TextDirection.rtl,
      );
      expect(isWindowsUncPath(r'\\server\share\icon.png'), isTrue);
      expect(isWindowsUncPath('/tmp/local_icon.png'), isFalse);
    },
  );

  testWidgets(
    'VerticalFuzzyPicker scales for 500 items with keyboard nav and 48 dp mobile touch rows',
    (tester) async {
      const mobileSize = Size(360, 780);
      _setView(tester, mobileSize);
      final items = List<String>.generate(500, (i) => 'Catalog item $i');
      String? picked;

      await tester.pumpWidget(
        _harness(
          size: mobileSize,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: VerticalFuzzyPicker<String>(
              items: items,
              labelOf: (s) => s,
              searchFieldsOf: (s) => <String>[s],
              isSelected: (s) => s == picked,
              onSelected: (s) => picked = s,
              searchPlaceholder: 'Filter catalog',
              autofocus: true,
              maxHeight: 240,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('Catalog item 0'), findsOneWidget);
      expect(find.text('Catalog item 499'), findsNothing);
      final rowExpander = tester.widget<TapTargetExpander>(
        find
            .ancestor(
              of: find.text('Catalog item 0'),
              matching: find.byType(TapTargetExpander),
            )
            .first,
      );
      expect(rowExpander.minSize, greaterThanOrEqualTo(48.0));

      await tester.sendKeyEvent(LogicalKeyboardKey.end);
      await tester.pumpAndSettle();
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      expect(picked, 'Catalog item 499');

      await tester.enterText(find.byType(EditableText), 'item 42');
      await tester.pump();
      _expectAlignedCenterY([
        tester.getRect(find.byType(QuillInput)),
        tester.getRect(find.byType(BistreIconButton)),
      ]);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      expect(picked, 'Catalog item 42');
    },
  );

  testWidgets(
    'disableAnimations: true settles BistreMorphIcon, BistreKeycap, and FolioOverlay in 0 ms',
    (tester) async {
      _setView(tester, const Size(1280, 720));
      final overlayCtrl = FolioOverlayController();
      var morphIcon = BistreUiIcon.copy;
      var highlighted = false;

      Widget buildTree() => _harness(
        disableAnimations: true,
        child: FolioOverlay(
          controller: overlayCtrl,
          overlayBuilder: (_) => const Padding(
            padding: EdgeInsets.all(8),
            child: InkText.label('Overlay ready'),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 8,
            children: [
              BistreMorphIcon(morphIcon, size: 16),
              BistreKeycap(label: 'Esc', highlighted: highlighted),
            ],
          ),
        ),
      );

      await tester.pumpWidget(buildTree());
      await tester.pump();

      morphIcon = BistreUiIcon.check;
      highlighted = true;
      overlayCtrl.show();
      await tester.pumpWidget(buildTree());
      await tester.pump();

      expect(find.text('Overlay ready'), findsOneWidget);
      expect(find.byType(FadeTransition), findsNothing);
      expect(find.byType(ScaleTransition), findsNothing);

      overlayCtrl.hide();
      await tester.pump();
      expect(find.text('Overlay ready'), findsNothing);
    },
  );
}
