import 'package:bistre_app/design/layout/bistre_safe_area.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/settings/shell/settings_workspace.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/gallery_harness.dart';

class _StateMarker extends StatefulWidget {
  const _StateMarker({required this.onInit});

  final VoidCallback onInit;

  @override
  State<_StateMarker> createState() => _StateMarkerState();
}

class _StateMarkerState extends State<_StateMarker> {
  @override
  void initState() {
    super.initState();
    widget.onInit();
  }

  @override
  Widget build(BuildContext context) => const SizedBox.expand();
}

void main() {
  testWidgets(
    'BistreSafeArea preserves descendant state when keyboard insets toggle from zero',
    (tester) async {
      var initCount = 0;
      Future<void> pumpWithInsets(double keyboardBottom, TextDirection dir) {
        return tester.pumpWidget(
          Directionality(
            textDirection: dir,
            child: MediaQuery(
              data: MediaQueryData(
                size: const Size(412, 902),
                padding: const EdgeInsets.only(top: 32),
                viewInsets: EdgeInsets.only(bottom: keyboardBottom),
              ),
              child: BistreSafeArea(
                top: false,
                includeKeyboard: true,
                child: _StateMarker(onInit: () => initCount++),
              ),
            ),
          ),
        );
      }

      await pumpWithInsets(0, TextDirection.ltr);
      expect(initCount, 1);
      for (final dir in const <TextDirection>[
        TextDirection.ltr,
        TextDirection.rtl,
      ]) {
        await pumpWithInsets(0, dir);
        expect(initCount, 1);
        await pumpWithInsets(320, dir);
        expect(
          initCount,
          1,
          reason: 'opening keyboard must not remount BistreSafeArea child',
        );
        await pumpWithInsets(0, dir);
        expect(
          initCount,
          1,
          reason: 'closing keyboard must not remount BistreSafeArea child',
        );
      }
    },
  );

  testWidgets(
    'mobile Settings Providers keeps focus and scroll offset when Android 15 keyboard opens with zero bottom padding',
    (tester) async {
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPadding);
      addTearDown(tester.view.resetViewInsets);
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(412, 902);
      tester.view.padding = const FakeViewPadding(top: 32);
      tester.view.viewInsets = FakeViewPadding.zero;

      final l10n = loadDiskCatalogs();
      final controller = FolioController(
        gateway: GalleryGateway(connected: true),
        defaultThreadTitle: 'New chat',
      );
      addTearDown(controller.dispose);
      await controller.bootstrap('/tmp/bistre_test');

      final theme = BistreThemeData.resolve(isDark: false);
      await tester.pumpWidget(
        BistreLocalizations(
          controller: l10n,
          child: BistreTheme(
            data: theme,
            child: Directionality(
              textDirection: TextDirection.ltr,
              child: MediaQuery.fromView(
                view: tester.view,
                child: Overlay(
                  initialEntries: <OverlayEntry>[
                    OverlayEntry(
                      builder: (_) => SettingsWorkspace(controller: controller),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Open the Providers page from the mobile Settings root list, then open the first provider.
      await tester.tap(find.text(l10n.t(L10nKey.settingsTabProviders)));
      await tester.pumpAndSettle();
      await tester.tap(find.text(controller.providers.first.name).first);
      await tester.pumpAndSettle();

      // Scroll down so the API key input sits well below scroll offset 0.
      final listView = find.byType(ListView).first;
      final scrollableState = tester.state<ScrollableState>(
        find.descendant(of: listView, matching: find.byType(Scrollable)).first,
      );
      scrollableState.position.jumpTo(260);
      await tester.pumpAndSettle();
      expect(scrollableState.position.pixels, greaterThan(200));

      // Focus the API key input.
      final apiKeyInput = find.byKey(const Key('provider_api_key_input'));
      await tester.tap(apiKeyInput);
      await tester.pump();
      final editableFinder = find.descendant(
        of: apiKeyInput,
        matching: find.byType(EditableText),
      );
      final editableBefore = tester.widget<EditableText>(editableFinder);
      expect(editableBefore.focusNode.hasFocus, isTrue);

      // Simulate Android 15 IME opening (viewInsets.bottom transitions 0 -> 340).
      tester.view.viewInsets = const FakeViewPadding(bottom: 340);
      await tester.pumpAndSettle();

      final editableAfterOpen = tester.widget<EditableText>(editableFinder);
      expect(
        identical(editableAfterOpen.focusNode, editableBefore.focusNode),
        isTrue,
        reason: 'ProvidersSettingsView must not remount when keyboard opens',
      );
      expect(
        editableAfterOpen.focusNode.hasFocus,
        isTrue,
        reason: 'API key input must keep focus when keyboard opens',
      );
      final scrollableAfterOpen = tester.state<ScrollableState>(
        find.descendant(of: listView, matching: find.byType(Scrollable)).first,
      );
      expect(
        scrollableAfterOpen.position.pixels,
        greaterThan(100),
        reason: 'scroll offset must not snap back to top when keyboard opens',
      );

      // Verify typing works while the keyboard is open, and persists on close.
      await tester.enterText(apiKeyInput, 'sk-test-android15');
      await tester.pump();
      tester.view.viewInsets = FakeViewPadding.zero;
      await tester.pumpAndSettle();

      final editableAfterClose = tester.widget<EditableText>(editableFinder);
      expect(editableAfterClose.controller.text, 'sk-test-android15');
      expect(editableAfterClose.focusNode.hasFocus, isTrue);

      // Scroll further down to the model ID field near the bottom of the screen
      // and verify opening the keyboard keeps it focused and visible above the keyboard.
      scrollableAfterOpen.position.jumpTo(520);
      await tester.pumpAndSettle();
      final modelInput = find.byWidgetPredicate(
        (w) =>
            w is EditableText &&
            w.controller.text ==
                (controller.activeProvider?.defaultModel ?? ''),
      );
      expect(modelInput, findsOneWidget);
      await tester.tap(modelInput);
      await tester.pump();
      tester.view.viewInsets = const FakeViewPadding(bottom: 340);
      await tester.pumpAndSettle();
      final modelEditable = tester.widget<EditableText>(modelInput);
      expect(modelEditable.focusNode.hasFocus, isTrue);
      final modelRect = tester.getRect(modelInput);
      expect(
        modelRect.bottom,
        lessThanOrEqualTo(902 - 340),
        reason: 'focused field near bottom must remain visible above keyboard',
      );
    },
  );
}
