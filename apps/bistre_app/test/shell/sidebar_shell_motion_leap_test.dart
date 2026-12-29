import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/motion/scroll_edge_fade.dart';
import 'package:bistre_app/design/motion/sidebar_drawer_host.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/shell/chrome/chat_header_actions.dart';
import 'package:bistre_app/features/shell/chrome/inline_find_bar.dart';
import 'package:bistre_app/features/shell/chrome/inline_title_editor.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/test_helpers.dart';

Widget _reducedMotionWrap(Widget child, {bool disableAnimations = true}) {
  return Builder(
    builder: (context) => MediaQuery(
      data: MediaQuery.of(context)
          .copyWith(disableAnimations: disableAnimations),
      child: child,
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'FolioTopBanner aligns icon, text, action, and dismiss within 1.5dp and handles 200% RTL',
    (tester) async {
      var dismissed = false;
      var acted = false;
      await pumpFresh(
        tester,
        Align(
          alignment: Alignment.topCenter,
          child: FolioTopBanner(
            visible: true,
            icon: BistreUiIcon.download,
            accentColor: BistreThemeData.warmSepia.accentBrass,
            message: 'Update v1.2.3 is ready to install',
            actionLabel: 'Update',
            onAction: () => acted = true,
            dismissLabel: 'Dismiss',
            onDismiss: () => dismissed = true,
          ),
        ),
      );

      final iconRect = tester.getRect(find.byType(BistreIcon).first);
      final actionRect = tester.getRect(find.text('Update'));
      final dismissRect = tester.getRect(find.byType(BistreIconButton).first);

      expect(
        (iconRect.center.dy - actionRect.center.dy).abs(),
        lessThanOrEqualTo(1.5),
      );
      expect(
        (actionRect.center.dy - dismissRect.center.dy).abs(),
        lessThanOrEqualTo(1.5),
      );
      expect(dismissRect.height, closeTo(24.0, 0.5));

      await tester.tap(find.text('Update'));
      await tester.tap(find.byType(BistreIconButton).first);
      expect(acted, isTrue);
      expect(dismissed, isTrue);

      await pumpFresh(
        tester,
        Directionality(
          textDirection: TextDirection.rtl,
          child: Align(
            alignment: Alignment.topCenter,
            child: FolioTopBanner(
              visible: true,
              icon: BistreUiIcon.download,
              accentColor: BistreThemeData.warmDark.accentBrass,
              message: 'Update v1.2.3 is ready to install with faster startup',
              actionLabel: 'Update',
              onAction: () {},
              dismissLabel: 'Dismiss',
              onDismiss: () {},
            ),
          ),
        ),
        size: const Size(360, 640),
        textScale: 2.0,
        theme: BistreThemeData.warmDark,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'InlineFindBar aligns controls within 1.5dp, uses 28dp targets, and snaps in 0ms under reduced motion',
    (tester) async {
      await withShell(tester, (s) async {
        final textCtrl = TextEditingController(text: 'sqlite');
        final focus = FocusNode();
        addTearDown(textCtrl.dispose);
        addTearDown(focus.dispose);

        var visible = false;
        late StateSetter setHostState;
        await pumpFresh(
          tester,
          _reducedMotionWrap(
            StatefulBuilder(
              builder: (context, setState) {
                setHostState = setState;
                return Align(
                  alignment: Alignment.topCenter,
                  child: InlineFindBarHost(
                    visible: visible,
                    reduceMotionOverride: false,
                    controller: s.controller,
                    textController: textCtrl,
                    focusNode: focus,
                    onClose: () {},
                    onOpenGlobalSearch: () {},
                  ),
                );
              },
            ),
          ),
        );

        expect(find.byType(InlineFindBar), findsNothing);
        setHostState(() => visible = true);
        await tester.pump();
        expect(find.byType(InlineFindBar), findsOneWidget);

        final buttons = find.descendant(
          of: find.byType(InlineFindBar),
          matching: find.byType(BistreIconButton),
        );
        expect(buttons, findsAtLeastNWidgets(3));
        final firstRect = tester.getRect(buttons.at(0));
        final count = tester.widgetList(buttons).length;
        for (var i = 0; i < count; i++) {
          final r = tester.getRect(buttons.at(i));
          expect(r.height, closeTo(28.0, 0.5));
          expect(
            (r.center.dy - firstRect.center.dy).abs(),
            lessThanOrEqualTo(1.5),
          );
        }

        setHostState(() => visible = false);
        await tester.pump();
        expect(find.byType(InlineFindBar), findsNothing);
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'InlineTitleEditor avoids IntrinsicWidth and renders without overflow at 200% RTL',
    (tester) async {
      String? committed;
      await pumpFresh(
        tester,
        Directionality(
          textDirection: TextDirection.rtl,
          child: Align(
            alignment: Alignment.topCenter,
            child: SizedBox(
              width: 320,
              child: Row(
                children: [
                  InlineTitleEditor(
                    title: 'Refactor SQLite WAL actor',
                    placeholder: 'Untitled',
                    onRename: (String v) => committed = v,
                    displayBuilder: (context, startEditing, focusNode) =>
                        Flexible(
                          child: GestureDetector(
                            onTap: startEditing,
                            child: const Text(
                              'Refactor SQLite WAL actor',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ),
                  ),
                ],
              ),
            ),
          ),
        ),
        size: const Size(360, 640),
        textScale: 2.0,
        theme: BistreThemeData.warmDark,
      );

      await tester.tap(find.text('Refactor SQLite WAL actor'));
      await tester.pump();
      expect(find.byType(IntrinsicWidth), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.enterText(find.byType(EditableText), 'Updated Title');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(committed, 'Updated Title');
    },
  );

  testWidgets('FolioBannerMotion blocks pointer hits during exit animation', (
    tester,
  ) async {
    var visible = true;
    var tapped = false;
    late StateSetter setHostState;
    await pumpFresh(
      tester,
      StatefulBuilder(
        builder: (context, setState) {
          setHostState = setState;
          return Align(
            alignment: Alignment.topCenter,
            child: FolioBannerMotion(
              visible: visible,
              child: GestureDetector(
                onTap: () => tapped = true,
                child: const SizedBox(
                  key: Key('banner_hit_target'),
                  width: 200,
                  height: 36,
                ),
              ),
            ),
          );
        },
      ),
    );

    await tester.pumpAndSettle();
    setHostState(() => visible = false);
    await tester.pump(const Duration(milliseconds: 30));

    final ignore = tester.widget<IgnorePointer>(
      find
          .ancestor(
            of: find.byKey(const Key('banner_hit_target')),
            matching: find.byType(IgnorePointer),
          )
          .first,
    );
    expect(ignore.ignoring, isTrue);
    expect(tapped, isFalse);
    await tester.pumpAndSettle();
  });

  testWidgets(
    'ScrollEdgeFade snaps in 0ms under reduced motion and unmounts FadeTransition when settled',
    (tester) async {
      final scrollCtrl = ScrollController();
      addTearDown(scrollCtrl.dispose);

      await pumpFresh(
        tester,
        _reducedMotionWrap(
          SizedBox(
            width: 300,
            height: 200,
            child: ScrollEdgeFade(
              controller: scrollCtrl,
              fadeColor: BistreThemeData.warmSepia.bgCanvas,
              child: ListView.builder(
                controller: scrollCtrl,
                itemCount: 30,
                itemBuilder: (_, i) => SizedBox(height: 40, child: Text('$i')),
              ),
            ),
          ),
        ),
      );

      // Initially scrolled to top: trailing fade settled at 1.0, leading at 0.0.
      expect(find.byType(FadeTransition), findsNothing);

      // Jump to middle: both edges settled at 1.0 in 0ms with zero FadeTransition layer.
      scrollCtrl.jumpTo(120);
      await tester.pump();
      await tester.pump();
      expect(find.byType(FadeTransition), findsNothing);
      final fadeBoxes = find.descendant(
        of: find.byType(ScrollEdgeFade),
        matching: find.byType(DecoratedBox),
      );
      expect(fadeBoxes, findsNWidgets(2));

      // Jump back to top: leading edge unmounts immediately in 0ms.
      scrollCtrl.jumpTo(0);
      await tester.pump();
      await tester.pump();
      expect(fadeBoxes, findsOneWidget);
    },
  );

  testWidgets('SidebarDock snaps in 0ms under reduced motion', (tester) async {
    var open = false;
    late StateSetter setHostState;
    await pumpFresh(
      tester,
      _reducedMotionWrap(
        StatefulBuilder(
          builder: (context, setState) {
            setHostState = setState;
            return SidebarDock(
              open: open,
              minDockedContentWidth: 400,
              sidebar: const SizedBox(key: Key('dock_panel'), width: 240),
              child: const SizedBox.expand(),
            );
          },
        ),
      ),
      size: const Size(500, 600),
    );

    expect(find.byKey(const Key('dock_panel')), findsNothing);
    setHostState(() => open = true);
    await tester.pump();
    expect(find.byKey(const Key('dock_panel')), findsOneWidget);
    setHostState(() => open = false);
    await tester.pump();
    expect(find.byKey(const Key('dock_panel')), findsNothing);
  });

  testWidgets(
    'Shell desktop header keeps sidebar toggle and search action aligned within 1.5dp with zero IntrinsicWidth',
    (tester) async {
      await withShell(tester, (s) async {
        final toggleRect = tester.getRect(
          find.bySemanticsLabel(s.t(L10nKey.sidebarToggle)),
        );
        final moreRect = tester.getRect(
          find
              .descendant(
                of: find.byType(ChatHeaderActions),
                matching: find.byType(BistreIconButton),
              )
              .first,
        );
        expect(
          (toggleRect.center.dy - moreRect.center.dy).abs(),
          lessThanOrEqualTo(1.5),
        );
        expect(find.byType(IntrinsicWidth), findsNothing);
      });
    },
  );
}
