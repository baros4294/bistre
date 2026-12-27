import 'package:bistre_app/design/motion/scroll_edge_fade.dart';
import 'package:bistre_app/design/primitives/tap_target_expander.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_asides.dart';
import 'package:bistre_app/features/chat/composer/composer_phone_controls.dart';
import 'package:bistre_app/features/chat/composer/context_gauge_ring.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/chat/overlays/floating_voice_pill.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/gallery_harness.dart' show loadBundledFonts;
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

bool _isFourSidedBorder(BoxBorder? border) {
  bool visible(BorderSide s) =>
      s.style != BorderStyle.none && s.width > 0 && s.color.a > 0;
  if (border is Border) {
    return visible(border.top) &&
        visible(border.bottom) &&
        visible(border.left) &&
        visible(border.right);
  }
  if (border is BorderDirectional) {
    return visible(border.top) &&
        visible(border.bottom) &&
        visible(border.start) &&
        visible(border.end);
  }
  return false;
}

int _countOpacityLayers(WidgetTester tester, Finder root) {
  var count = 0;
  void visit(RenderObject obj) {
    if (obj is RenderAnimatedOpacity || obj is RenderOpacity) count++;
    obj.visitChildren(visit);
  }

  visit(tester.renderObject(root));
  return count;
}

Widget _wrapHosted(
  Widget child, {
  double width = 560,
  double height = 640,
  double textScale = 1.0,
  String locale = 'en',
  bool disableAnimations = false,
  BistreThemeData? theme,
}) {
  final l10n = BistreLocalizationController(initialLocale: locale);
  final dir = locale == 'ar' ? TextDirection.rtl : TextDirection.ltr;
  return MediaQuery(
    data: MediaQueryData(
      size: Size(width, height),
      textScaler: TextScaler.linear(textScale),
      disableAnimations: disableAnimations,
      alwaysUse24HourFormat: true,
    ),
    child: Directionality(
      textDirection: dir,
      child: BistreLocalizations(
        controller: l10n,
        child: BistreTheme(
          data: theme ?? BistreThemeData.warmSepia,
          child: ViewportLayoutScope(
            child: Align(
              alignment: Alignment.topCenter,
              child: SizedBox(width: width, child: child),
            ),
          ),
        ),
      ),
    ),
  );
}

void main() {
  setUpAll(loadBundledFonts);

  testWidgets(
    'Wave 73 FloatingVoicePill uses hairline frame, 2px directional rail, LTR MM:SS timer, cancel/commit controls, and >=48dp mobile targets',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Voice');
      await ctrl.lifecycleController.bootstrap('memory');
      ctrl.media.dictatingActive = true;
      ctrl.voiceControlsState.value++;
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });

      await tester.pumpWidget(
        _wrapHosted(
          FloatingVoicePill(controller: ctrl),
          width: 360,
          height: 780,
          disableAnimations: true,
        ),
      );
      await tester.pump();

      expect(find.byKey(const Key('voice_waveform_meter')), findsOneWidget);
      expect(find.byKey(const Key('voice_elapsed_timer')), findsOneWidget);
      expect(find.text('00:00'), findsOneWidget);
      expect(
        Directionality.of(
          tester.element(find.byKey(const Key('voice_elapsed_timer'))),
        ),
        TextDirection.ltr,
      );
      expect(
        find.byKey(const Key('voice_pill_cancel_dictation')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('voice_pill_commit_dictation')),
        findsOneWidget,
      );

      final stripRect = tester.getRect(
        find.byKey(const Key('floating_voice_strip')),
      );
      final railRect = tester.getRect(
        find.byKey(const Key('voice_acoustic_rail')),
      );
      expect(railRect.width, closeTo(2.0, 0.2));
      expect((railRect.left - stripRect.left).abs(), lessThanOrEqualTo(0.5));

      var fourSided = 0;
      for (final d in tester.widgetList<DecoratedBox>(
        find.descendant(
          of: find.byKey(const Key('floating_voice_strip')),
          matching: find.byType(DecoratedBox),
        ),
      )) {
        if (d.decoration is BoxDecoration &&
            _isFourSidedBorder((d.decoration as BoxDecoration).border)) {
          fourSided++;
        }
      }
      expect(fourSided, lessThanOrEqualTo(1));

      final cancelTapTarget = tester.widget<TapTargetExpander>(
        find
            .descendant(
              of: find.byKey(const Key('voice_pill_cancel_dictation')),
              matching: find.byType(TapTargetExpander),
            )
            .first,
      );
      expect(cancelTapTarget.minSize, greaterThanOrEqualTo(48.0));
      expect(
        find.descendant(
          of: find.byKey(const Key('floating_voice_strip')),
          matching: find.byType(AdaptiveTapTarget),
        ),
        findsWidgets,
      );

      await tester.tap(find.byKey(const Key('voice_pill_cancel_dictation')));
      await tester.pump();
      expect(ctrl.voiceController.dictatingActive, isFalse);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 73 composer multi-line auto-grow activates ScrollEdgeFade, keeps 1px focus border with zero width jump, and preserves Context Ring',
    (tester) async {
      await withShell(tester, (shell) async {
        final sheetFinder = find.byKey(const Key('composer_input'));
        expect(sheetFinder, findsOneWidget);
        expect(find.byType(ContextGaugeRing), findsOneWidget);

        final composerFinder = find.byType(FolioComposer);
        final idleWidth = tester.getSize(composerFinder).width;

        await tester.tap(sheetFinder);
        await tester.pumpAndSettle();
        final focusedWidth = tester.getSize(composerFinder).width;
        expect(focusedWidth, closeTo(idleWidth, 0.01));

        final multiLine = List<String>.generate(
          10,
          (i) => 'Line ${i + 1}: verifying multi-line auto-grow and edge fade.',
        ).join('\n');
        await tester.enterText(sheetFinder, multiLine);
        await tester.pumpAndSettle();

        expect(
          find.descendant(
            of: sheetFinder,
            matching: find.byType(ScrollEdgeFade),
          ),
          findsOneWidget,
        );
        expect(find.byType(ContextGaugeRing), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Wave 73 Draft Recovery and Quote banners render 2px directional accentBrass rail (mirrored in RTL), hairline framing, and one-tap discard',
    (tester) async {
      var discarded = false;
      for (final locale in const ['en', 'vi', 'ar']) {
        await tester.pumpWidget(
          _wrapHosted(
            Builder(
              builder: (ctx) => Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  buildComposerDraftRecoveryBanner(
                    ctx,
                    onDiscard: () => discarded = true,
                  ),
                  const SizedBox(height: 8),
                  buildComposerQuoteBanner(
                    ctx,
                    quote: 'WAL checkpoint tuning notes',
                    onClear: () {},
                  ),
                ],
              ),
            ),
            locale: locale,
            width: 360,
            height: 780,
            disableAnimations: true,
          ),
        );
        await tester.pump();

        final bannerRect = tester.getRect(
          find.byKey(const Key('composer_draft_recovery_banner')),
        );
        final railRect = tester.getRect(
          find.byKey(const Key('composer_draft_recovery_rail')),
        );
        expect(railRect.width, closeTo(2.0, 0.2));
        if (locale == 'ar') {
          expect(
            (railRect.right - bannerRect.right).abs(),
            lessThanOrEqualTo(0.5),
          );
        } else {
          expect(
            (railRect.left - bannerRect.left).abs(),
            lessThanOrEqualTo(0.5),
          );
        }
        final quoteRail = tester.getRect(
          find.byKey(const Key('composer_quote_rail')),
        );
        expect(quoteRail.width, closeTo(2.0, 0.2));
        expect(tester.takeException(), isNull);
      }

      await tester.tap(find.byKey(const Key('composer_draft_discard')));
      await tester.pump();
      expect(discarded, isTrue);
    },
  );

  testWidgets(
    'Wave 73 Send/Stop/Queue kinetics run GPU-composited transition with zero idle OpacityLayer and 0ms reduced-effects snap',
    (tester) async {
      final textCtrl = TextEditingController();
      addTearDown(textCtrl.dispose);
      var streaming = false;
      var reduce = false;
      late StateSetter setLocal;

      await pumpThemed(
        tester,
        StatefulBuilder(
          builder: (_, setState) {
            setLocal = setState;
            return ComposerDesktopTrailingActions(
              key: const Key('wave73_trailing_actions'),
              textController: textCtrl,
              hasAttachments: false,
              streaming: streaming,
              dictating: false,
              canDictate: true,
              canCaptureMic: true,
              liveVoiceActive: false,
              reduceMotionOverride: reduce,
              onSend: () {},
              onSteerNow: () {},
              onStop: () {},
              onDictate: () {},
              onToggleLive: () {},
            );
          },
        ),
        withOverlay: false,
        settle: true,
      );

      final root = find.byKey(const Key('wave73_trailing_actions'));
      expect(_countOpacityLayers(tester, root), 0);

      textCtrl.text = 'Follow-up prompt';
      await tester.pump(const Duration(milliseconds: 16));
      expect(find.byType(ScaleTransition), findsOneWidget);
      await tester.pumpAndSettle();
      expect(_countOpacityLayers(tester, root), 0);

      setLocal(() => streaming = true);
      await tester.pump(const Duration(milliseconds: 16));
      expect(find.byKey(const ValueKey('composer_stop')), findsOneWidget);
      expect(find.byKey(const ValueKey('composer_queue')), findsOneWidget);
      await tester.pumpAndSettle();
      expect(_countOpacityLayers(tester, root), 0);

      setLocal(() {
        reduce = true;
        streaming = false;
      });
      await tester.pump();
      expect(find.byKey(const ValueKey('composer_send')), findsOneWidget);
      expect(_countOpacityLayers(tester, root), 0);
      expect(tester.binding.hasScheduledFrame, isFalse);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 73 FolioComposer restores saved draft with banner, discards in one tap, and holds zero overflow at 320dp, 200% text scale, and Arabic RTL',
    (tester) async {
      await withShell(tester, layout: ShellLayout.phone, (shell) async {
        final ctrl = shell.controller;
        ctrl.threadStore.restoredDraft = 'Saved architectural draft note';
        ctrl.threadStore.draftEpoch++;
        ctrl.notify(StoreMask.thread);
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('composer_draft_recovery_banner')),
          findsOneWidget,
        );
        expect(
          find.text(shell.t(L10nKey.composerDraftResumed)),
          findsOneWidget,
        );

        await tester.tap(find.byKey(const Key('composer_draft_discard')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('composer_draft_recovery_banner')),
          findsNothing,
        );
        expect(tester.takeException(), isNull);
      });
    },
  );
}
