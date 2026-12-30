import 'dart:async';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_status_mark.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_notice.dart';
import 'package:bistre_app/features/chat/composer/composer_slash_commands.dart';
import 'package:bistre_app/features/settings/agent/add_memory_dialog.dart';
import 'package:bistre_app/features/settings/shared/schema_settings_controls.dart';
import 'package:bistre_app/features/settings/shared/settings_error_banner.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_bulk_bar.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/gallery_harness.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

void main() {
  setUpAll(loadBundledFonts);

  testWidgets(
    'SettingsErrorBanner and ComposerNotice hide raw diag.* eyebrows while copying diag.key',
    (tester) async {
      final copied = mockClipboard(tester);
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      await withShell(tester, gw: gw, (s) async {
        final ctrl = s.controller;
        configureTestView(tester, const Size(1280, 720));

        // 1. ComposerNotice with non-HTTP error hides diagnostic_banner_code and never shows diag.*
        gw.emit(const DiagnosticRaisedEvent(key: 'diag.storage.io_error'));
        await tester.pumpAndSettle();
        final notice = find.byType(ComposerNotice);
        expect(notice, findsOneWidget);
        expect(find.byKey(const Key('diagnostic_banner_code')), findsNothing);
        final noticeTexts = tester
            .widgetList<InkText>(
              find.descendant(of: notice, matching: find.byType(InkText)),
            )
            .map((w) => w.data)
            .join(' ');
        expect(noticeTexts, isNot(contains('diag.')));
        final copyNoticeBtn = find.byKey(
          const Key('composer_notice.copy_details'),
        );
        await tester.tap(copyNoticeBtn, warnIfMissed: false);
        await tester.pumpAndSettle();
        expect(copied.last, contains('diagnostic=diag.storage.io_error'));

        // 2. SettingsErrorBanner hides raw diag.key but renders HTTP status when available
        ctrl.openSettings(SettingsTab.providers);
        await tester.pumpAndSettle();
        ctrl.session.setSettingsDiagnostic(
          'diag.storage.io_error',
          reason: 'Storage I/O error',
        );
        await tester.pumpAndSettle();
        final banner = find.byType(SettingsErrorBanner);
        expect(banner, findsOneWidget);
        expect(
          find.descendant(
            of: banner,
            matching: find.byKey(const Key('diagnostic_banner_code')),
          ),
          findsNothing,
        );
        final bannerTexts = tester
            .widgetList<InkText>(
              find.descendant(of: banner, matching: find.byType(InkText)),
            )
            .map((w) => w.data)
            .join(' ');
        expect(bannerTexts, isNot(contains('diag.')));
        await tester.tap(find.byKey(const Key('settings.error_banner.copy')));
        await tester.pumpAndSettle();
        expect(copied.last, contains('diagnostic=diag.storage.io_error'));

        ctrl.session.setSettingsDiagnostic(
          'diag.provider.request_failed',
          detail: 'http_status=500',
        );
        await tester.pumpAndSettle();
        final httpCode = find.descendant(
          of: banner,
          matching: find.byKey(const Key('diagnostic_banner_code')),
        );
        expect(httpCode, findsOneWidget);
        expect(tester.widget<InkText>(httpCode).data, 'HTTP 500');
      });
    },
  );

  testWidgets(
    'buildDiagnosticBannerSurface suppresses raw diag.* code strings directly',
    (tester) async {
      final l10n = loadShellCatalogs();
      await pumpThemed(
        tester,
        buildDiagnosticBannerSurface(
          BistreThemeData.warmSepia,
          l10n,
          dotColor: BistreThemeData.warmSepia.statusErr,
          message: 'Something went wrong.',
          diagnosticCode: 'diag.internal.error',
          reduceMotionOverride: true,
          animate: false,
        ),
        withOverlay: false,
      );
      expect(find.byKey(const Key('diagnostic_banner_code')), findsNothing);
      expect(find.textContaining('diag.'), findsNothing);
    },
  );

  testWidgets(
    'AddMemoryDialog validates empty input, blocks double submits, and preserves text on failure',
    (tester) async {
      final gw = RecordingStubGateway();
      await withShell(tester, gw: gw, (s) async {
        final ctrl = s.controller;
        var closed = false;
        const placeholder = 'Fact or preference placeholder';
        await pumpThemed(
          tester,
          AddMemoryDialog(
            controller: ctrl,
            scope: 'global',
            scopeId: 'default',
            placeholder: placeholder,
            onClose: () => closed = true,
          ),
        );
        await tester.pumpAndSettle();

        // Empty submit uses dedicated localized validation key instead of placeholder.
        await tester.tap(find.byKey(const Key('memory_add_submit_btn')));
        await tester.pumpAndSettle();
        expect(closed, isFalse);
        expect(find.text(s.t(L10nKey.memoryContentRequired)), findsOneWidget);

        // Pending save blocks duplicate submits; failure keeps dialog open and preserves input.
        final pending = Completer<EngineMemoryEntry>();
        gw.on<EngineMemoryEntry>('upsertMemoryEntry', (_) => pending.future);
        final input = find.descendant(
          of: find.byKey(const Key('memory_modal_input')),
          matching: find.byType(EditableText),
        );
        await tester.enterText(input, 'Keep answers concise');
        await tester.pump();
        await tester.tap(find.byKey(const Key('memory_add_submit_btn')));
        await tester.pump();
        await tester.tap(find.byKey(const Key('memory_add_submit_btn')));
        await tester.pump();
        expect(gw.callsTo('upsertMemoryEntry'), hasLength(1));

        pending.completeError(StateError('diag.storage.io_error'));
        await tester.pumpAndSettle();
        expect(closed, isFalse);
        expect(find.byKey(const Key('memory_error_banner')), findsOneWidget);
        expect(
          tester.widget<EditableText>(input).controller.text,
          'Keep answers concise',
        );
      });
    },
  );

  testWidgets(
    'SchemaSliderRow commits focused numeric edit on deactivate without setState errors',
    (tester) async {
      final gw = RecordingStubGateway();
      await withShell(tester, gw: gw, (s) async {
        final ctrl = s.controller;
        var showSlider = true;
        StateSetter? setHostState;
        const row = EngineSettingRowSpec(
          id: 'base_font_size_px',
          anchorKey: 'appearance.font_size',
          tab: 'general',
          sectionId: 'appearance',
          labelKey: 'settings.appearance.font_size',
          platform: EngineSettingPlatform.all,
          control: EngineSliderControlSpec(
            value: 15,
            defaultValue: 15,
            min: 12,
            max: 24,
            step: 1,
          ),
        );
        await pumpThemed(
          tester,
          StatefulBuilder(
            builder: (_, setState) {
              setHostState = setState;
              return showSlider
                  ? SchemaSliderRow(
                      controller: ctrl,
                      row: row,
                      control: row.control as EngineSliderControlSpec,
                      label: 'Font size',
                    )
                  : const SizedBox.shrink();
            },
          ),
        );
        await tester.pumpAndSettle();

        final editable = find.byType(EditableText);
        await tester.tap(editable);
        await tester.pump();
        await tester.enterText(editable, '19');
        await tester.pump();

        // Simulate switching settings tab while numeric field is still focused.
        setHostState!(() => showSlider = false);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(gw.callsTo('applySettingMutation'), isNotEmpty);
        final mutation =
            gw.callsTo('applySettingMutation').last.positional.first
                as EngineSettingMutation;
        expect(mutation.id, 'base_font_size_px');
        expect(mutation.toWireMap()['value'], const <String, Object?>{
          'kind': 'int',
          'value': 19,
        });
      });
    },
  );

  testWidgets(
    'SidebarBulkActionBar renders count before label in en and after label in vi and ar',
    (tester) async {
      Future<void> verifyLocale(
        String locale,
        String expectedLabel, {
        required bool countBeforeLabelInVisualX,
      }) async {
        await pumpFresh(
          tester,
          Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 268,
              child: SidebarBulkActionBar(
                visible: true,
                selectedCount: 3,
                allPinned: false,
                allArchived: false,
                confirmingDelete: false,
                reduceMotionOverride: true,
                onTogglePin: () {},
                onToggleArchive: () {},
                onRequestDelete: () {},
                onCancelDelete: () {},
                onClear: () {},
              ),
            ),
          ),
          locale: locale,
          size: const Size(320, 680),
          settle: true,
        );
        final countFinder = find.byKey(
          const ValueKey<String>('sidebar_bulk_count_value'),
        );
        final labelFinder = find.text(expectedLabel);
        expect(countFinder, findsOneWidget);
        expect(labelFinder, findsOneWidget);
        expect(
          tester.widget<InkText>(countFinder).textDirection,
          TextDirection.ltr,
        );
        final countRect = tester.getRect(countFinder);
        final labelRect = tester.getRect(labelFinder);
        if (countBeforeLabelInVisualX) {
          expect(countRect.right, lessThanOrEqualTo(labelRect.left));
        } else {
          expect(labelRect.right, lessThanOrEqualTo(countRect.left));
        }
      }

      // en (LTR): "3 selected" -> count left of label
      await verifyLocale('en', 'selected', countBeforeLabelInVisualX: true);
      // vi (LTR): "Đã chọn 3" -> label left of count
      await verifyLocale('vi', 'Đã chọn', countBeforeLabelInVisualX: false);
      // ar (RTL): "تم تحديد 3" -> label right of count (count visually left = after label in RTL)
      await verifyLocale('ar', 'تم تحديد', countBeforeLabelInVisualX: true);
    },
  );

  testWidgets(
    'Bare /rewind, /fork, and /continue show localized notices on empty thread and while streaming',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      await withShell(tester, gw: gw, (s) async {
        final ctrl = s.controller;
        final textCtrl = TextEditingController();
        addTearDown(textCtrl.dispose);

        Future<bool> runCmd(String cmd) {
          textCtrl.text = cmd;
          return runComposerArgumentCommand(
            text: cmd,
            ctrl: ctrl,
            textController: textCtrl,
            l10n: s.l10n,
            clearSentText: (_) => textCtrl.clear(),
            isMounted: () => true,
          );
        }

        // Empty thread preconditions
        expect(await runCmd('/rewind'), isTrue);
        expect(textCtrl.text, '/rewind');
        expect(ctrl.toastKey, L10nKey.rewindEmptyTurns);
        await tester.pump();
        expect(find.text(s.t(L10nKey.rewindEmptyTurns)), findsOneWidget);

        expect(await runCmd('/fork'), isTrue);
        expect(textCtrl.text, '/fork');
        expect(ctrl.toastKey, L10nKey.composerSlashForkEmpty);
        await tester.pump();
        expect(find.text(s.t(L10nKey.composerSlashForkEmpty)), findsOneWidget);

        expect(await runCmd('/continue'), isTrue);
        expect(textCtrl.text, '/continue');
        expect(ctrl.toastKey, L10nKey.composerSlashContinueEmpty);
        await tester.pump();
        expect(
          find.text(s.t(L10nKey.composerSlashContinueEmpty)),
          findsOneWidget,
        );

        // Active streaming preconditions
        final tid = ctrl.activeThread!.id;
        gw.emit(RunStartedEvent(threadId: tid, nodeId: 'stream-node'));
        await tester.pump();
        expect(ctrl.isStreaming, isTrue);

        for (final cmd in const <String>['/rewind', '/fork', '/continue']) {
          expect(await runCmd(cmd), isTrue);
          expect(textCtrl.text, cmd);
          expect(ctrl.toastKey, L10nKey.composerSlashBusyStreaming);
        }
        await tester.pump();
        expect(
          find.text(s.t(L10nKey.composerSlashBusyStreaming)),
          findsAtLeastNWidgets(1),
        );
      });
    },
  );
}
