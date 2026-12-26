import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/overlays/popover_placement.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_popover_anchor.dart';
import 'package:bistre_app/features/chat/composer/composer_tools_control.dart';
import 'package:bistre_app/features/shell/chrome/chat_header_actions.dart';
import 'package:bistre_app/features/shell/chrome/model_picker_popover.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/chat_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

Rect _composerSheetRect(WidgetTester t) {
  final scope = t.widget<ComposerPopoverAnchorScope>(
    find.byType(ComposerPopoverAnchorScope),
  );
  final ctx = scope.sheetKey.currentContext!;
  final box = ctx.findRenderObject()! as RenderBox;
  return box.localToGlobal(Offset.zero) & box.size;
}

Rect _popoverSurfaceRect(WidgetTester t) {
  final surface = find.descendant(
    of: find.byType(BistreAnchoredPopover),
    matching: find.byType(FolioSurface),
  );
  return t.getRect(surface.first);
}

RecordingStubGateway _seededGateway() {
  final gw = RecordingStubGateway(seedConnectedOpenAi: true);
  const tid = 'thread-anchor-1';
  gw.threads.add(
    const EngineThread(
      id: tid,
      workspaceId: 'ws-default',
      title: 'Composer Popover Anchor Test',
      mode: 'act',
      createdAtMs: 1,
      updatedAtMs: 2,
    ),
  );
  gw.nodes.addAll([
    const EngineNode(
      id: 'n1',
      threadId: tid,
      role: 'user',
      content: 'How should we anchor composer popovers?',
      createdAtMs: 1,
    ),
    const EngineNode(
      id: 'n2',
      threadId: tid,
      parentId: 'n1',
      role: 'assistant',
      content: 'Anchor vertically to the composer sheet top edge.',
      createdAtMs: 2,
    ),
  ]);
  gw.promptTemplates.add(
    const EnginePromptTemplate(
      id: 'p1',
      title: 'Audit checklist',
      body: 'Check every invariant.',
      tags: ['rust'],
      createdAtMs: 1,
    ),
  );
  for (var i = 1; i <= 8; i++) {
    gw.providers.add(
      EngineProvider(
        id: 'prov-$i',
        name: 'Provider $i',
        dialect: 'openai',
        baseUrl: 'https://example.invalid/v1',
        defaultModel: 'test-model-$i',
        keyHint: 'sk-test',
        hasApiKey: true,
        isEnabled: true,
        isBuiltin: false,
        useServerStateCache: false,
        createdAtMs: 1,
        updatedAtMs: 1,
      ),
    );
  }
  return gw;
}

void main() {
  testWidgets(
    'Prompts and Tools popovers sit >= 8px above composer sheet with zero input/model overlap on desktop LTR and RTL',
    (t) async {
      for (final locale in ['en', 'ar']) {
        await openChatShell(
          t,
          _seededGateway(),
          (s) async {
            final editable = find.descendant(
              of: find.byKey(const Key('composer_input')),
              matching: find.byType(EditableText),
            );
            await t.enterText(editable, 'Line 1\nLine 2\nLine 3\nLine 4');
            await t.pumpAndSettle();

            final sheetRect = _composerSheetRect(t);
            final inputRect = t.getRect(
              find.byKey(const Key('composer_input')),
            );
            final modelRect = t.getRect(
              find.byKey(const Key('composer_model_switcher')),
            );

            // Prompts popover clears sheet, input, and model switcher.
            await t.tap(find.byKey(const Key('composer_prompts_button')));
            await t.pumpAndSettle();
            final promptsRect = _popoverSurfaceRect(t);
            expect(
              promptsRect.bottom,
              lessThanOrEqualTo(sheetRect.top - 8.0 + 0.5),
            );
            expect(promptsRect.overlaps(inputRect), isFalse);
            expect(promptsRect.overlaps(modelRect), isFalse);

            await t.sendKeyEvent(LogicalKeyboardKey.escape);
            await t.pumpAndSettle();

            // Tools popover clears sheet, input, and model switcher.
            await t.tap(find.byType(ComposerToolsControl));
            await t.pumpAndSettle();
            final toolsRect = _popoverSurfaceRect(t);
            expect(
              toolsRect.bottom,
              lessThanOrEqualTo(sheetRect.top - 8.0 + 0.5),
            );
            expect(toolsRect.overlaps(inputRect), isFalse);
            expect(toolsRect.overlaps(modelRect), isFalse);
          },
          layout: ShellLayout.desktop,
          locale: locale,
        );
      }
    },
  );

  testWidgets(
    'phone tray Tools and ModelPicker popovers open >= 8px above composer sheet without covering input',
    (t) async {
      await openChatShell(t, _seededGateway(), (s) async {
        await t.tap(find.bySemanticsLabel(s.t(L10nKey.composerToolsShow)));
        await t.pumpAndSettle();

        final sheetRect = _composerSheetRect(t);
        final inputRect = t.getRect(find.byKey(const Key('composer_input')));

        await t.tap(find.byType(ComposerToolsControl));
        await t.pumpAndSettle();
        final toolsRect = _popoverSurfaceRect(t);
        expect(toolsRect.bottom, lessThanOrEqualTo(sheetRect.top - 8.0 + 0.5));
        expect(toolsRect.overlaps(inputRect), isFalse);

        await t.sendKeyEvent(LogicalKeyboardKey.escape);
        await t.pumpAndSettle();

        await t.tap(find.byKey(const Key('composer_model_switcher')));
        await t.pumpAndSettle();
        final pickerRect = _popoverSurfaceRect(t);
        expect(pickerRect.bottom, lessThanOrEqualTo(sheetRect.top - 8.0 + 0.5));
        expect(pickerRect.overlaps(inputRect), isFalse);
      });
    },
  );

  testWidgets(
    'ModelPickerPopover at 200% text scale clamps below app header on desktop and phone while scrollable',
    (t) async {
      for (final layout in [ShellLayout.desktop, ShellLayout.phone]) {
        await openChatShell(
          t,
          _seededGateway(),
          (s) async {
            if (layout == ShellLayout.phone) {
              await t.tap(
                find.bySemanticsLabel(s.t(L10nKey.composerToolsShow)),
              );
              await t.pumpAndSettle();
            }

            final headerBottom = t
                .getRect(find.byType(ChatHeaderActions))
                .bottom;
            final sheetTop = _composerSheetRect(t).top;

            await t.tap(find.byKey(const Key('composer_model_switcher')));
            await t.pumpAndSettle();

            expect(find.byType(ModelPickerPopover), findsOneWidget);
            final pickerRect = _popoverSurfaceRect(t);
            expect(pickerRect.top, greaterThanOrEqualTo(headerBottom));
            expect(pickerRect.bottom, lessThanOrEqualTo(sheetTop - 8.0 + 0.5));

            final scrollFinder = find.descendant(
              of: find.byType(ModelPickerPopover),
              matching: find.byType(Scrollable),
            );
            expect(scrollFinder, findsAtLeastNWidgets(1));
          },
          layout: layout,
          scale: 2.0,
        );
      }
    },
  );

  testWidgets(
    'ComposerPromptsControl renders InkTextRole.kbdKey pills inside composer_prompts_nav_hint with localized semantics',
    (t) async {
      await withShell(t, (s) async {
        await t.tap(find.byKey(const Key('composer_prompts_button')));
        await t.pumpAndSettle();

        final hintFinder = find.byKey(const Key('composer_prompts_nav_hint'));
        expect(hintFinder, findsOneWidget);

        final kbdTexts = find.descendant(
          of: hintFinder,
          matching: find.byWidgetPredicate(
            (w) => w is InkText && w.role == InkTextRole.kbdKey,
          ),
        );
        expect(kbdTexts, findsNWidgets(4));

        final labels = t
            .widgetList<InkText>(kbdTexts)
            .map((w) => w.data)
            .toList();
        expect(labels, ['↑', '↓', 'Enter', 'Esc']);
        expect(
          t.getSemantics(hintFinder).label,
          s.t(L10nKey.composerPromptsNavHint),
        );
      }, gw: _seededGateway());
    },
  );

  testWidgets(
    'BistreAnchoredPopover preserves below-anchor fallback when trigger sits near top of viewport',
    (t) async {
      final link = LayerLink();
      final ctrl = FolioOverlayController();
      final sheetKey = GlobalKey();
      final triggerKey = GlobalKey();

      await t.pumpWidget(
        BistreTheme(
          data: BistreThemeData.warmSepia,
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: MediaQuery(
              data: const MediaQueryData(size: Size(800, 600)),
              child: Overlay(
                initialEntries: [
                  OverlayEntry(
                    builder: (_) => Align(
                      alignment: Alignment.topCenter,
                      child: Padding(
                        padding: const EdgeInsets.only(top: 64),
                        child: ComposerPopoverAnchorScope(
                          sheetKey: sheetKey,
                          child: SizedBox(
                            key: sheetKey,
                            width: 400,
                            height: 100,
                            child: Align(
                              alignment: Alignment.bottomLeft,
                              child: Builder(
                                builder: (triggerCtx) => anchoredPopoverTrigger(
                                  targetKey: triggerKey,
                                  controller: ctrl,
                                  link: link,
                                  overlayBuilder: (_) => BistreAnchoredPopover(
                                    anchorContext: triggerCtx,
                                    verticalAnchorContext:
                                        ComposerPopoverAnchorScope.maybeOf(
                                          triggerCtx,
                                        ),
                                    link: link,
                                    onDismiss: ctrl.hide,
                                    preferredWidth: 280,
                                    preferredMaxHeight: 260,
                                    child: const SizedBox(height: 120),
                                  ),
                                  builder: (_, _) =>
                                      const SizedBox(width: 40, height: 30),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      ctrl.show();
      await t.pumpAndSettle();

      final triggerRect = t.getRect(find.byKey(triggerKey));
      final popoverRect = _popoverSurfaceRect(t);
      expect(
        popoverRect.top,
        greaterThanOrEqualTo(triggerRect.bottom + 8.0 - 0.5),
      );
    },
  );
}
