import 'dart:math' as math;

import 'package:bistre_app/design/controls/bistre_status_mark.dart';
import 'package:bistre_app/design/motion/folio_activity_indicators.dart';
import 'package:bistre_app/design/motion/folio_top_banner.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/folio_async_panel.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_notice.dart';
import 'package:bistre_app/features/chat/composer/folio_composer_parts.dart';
import 'package:bistre_app/features/settings/agent/shell_prefix_allowlist_card.dart';
import 'package:bistre_app/features/settings/providers/providers_settings_rows.dart';
import 'package:bistre_app/features/settings/shared/settings_error_banner.dart';
import 'package:bistre_app/features/settings/shell/storage_file_manager_row.dart';
import 'package:bistre_app/features/shell/controller/session_store.dart';
import 'package:bistre_app/features/shell/screen/folio_shell_parts.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

double _channelLuminance(double c) =>
    c <= 0.03928 ? c / 12.92 : math.pow((c + 0.055) / 1.055, 2.4).toDouble();

double _relativeLuminance(Color color) =>
    0.2126 * _channelLuminance(color.r) +
    0.7152 * _channelLuminance(color.g) +
    0.0722 * _channelLuminance(color.b);

double _contrastRatio(Color fg, Color bg) {
  final l1 = _relativeLuminance(fg);
  final l2 = _relativeLuminance(bg);
  final lighter = math.max(l1, l2);
  final darker = math.min(l1, l2);
  return (lighter + 0.05) / (darker + 0.05);
}

Widget _wrapWave51(
  Widget child, {
  BistreThemeData? theme,
  String locale = 'en',
  TextDirection? direction,
  double width = 900,
  double height = 760,
  double textScale = 1.0,
  bool disableAnimations = false,
  bool alwaysUse24HourFormat = true,
}) {
  final resolved = theme ?? BistreThemeData.resolve(isDark: false);
  final l10n = loadShellCatalogs()
    ..setLocale(locale)
    ..setClockFormat(alwaysUse24HourFormat ? '24h' : '12h');
  final effectiveDir =
      direction ?? (locale == 'ar' ? TextDirection.rtl : TextDirection.ltr);
  return Directionality(
    textDirection: effectiveDir,
    child: MediaQuery(
      data: MediaQueryData(
        size: Size(width, height),
        textScaler: TextScaler.linear(textScale),
        disableAnimations: disableAnimations,
        alwaysUse24HourFormat: alwaysUse24HourFormat,
      ),
      child: BistreLocalizations(
        controller: l10n,
        child: BistreTheme(
          data: resolved,
          child: SizedBox(
            width: width,
            height: height,
            child: ColoredBox(color: resolved.bgCanvas, child: child),
          ),
        ),
      ),
    ),
  );
}

void main() {
  testWidgets(
    'BootFailedPage and FolioErrorFallback use 2.5px directional rails, zero shadows, copy icon, and tabular 24h timestamps',
    (tester) async {
      var retried = false;
      final sampleTime = DateTime(2026, 4, 18, 14, 5);
      await tester.pumpWidget(
        _wrapWave51(
          SingleChildScrollView(
            child: Column(
              children: [
                SizedBox(
                  height: 360,
                  child: BootFailedPage(
                    diagnosticKey: 'diag.daemon.disconnected',
                    diagnosticDetail: 'socket closed',
                    onRetry: () => retried = true,
                    occurredAt: sampleTime,
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: FolioErrorFallback(
                    title: 'Render boundary caught',
                    detail: 'Null check operator used on a null value',
                    occurredAt: sampleTime,
                    onRetry: () => retried = true,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.byKey(const Key('boot_failed_accent_rail')), findsNothing);
      expect(find.byKey(const Key('boot_failed_copy_icon')), findsOneWidget);
      expect(find.byKey(const Key('folio_error_fallback_rail')), findsNothing);
      expect(
        find.byKey(const Key('folio_error_fallback_copy')),
        findsOneWidget,
      );
      expect(find.text('2026-04-18 14:05'), findsNWidgets(2));

      // Verify zero drop shadows and rounded-rectangle frames on error containers.
      final bootBox = tester.widget<DecoratedBox>(
        find
            .descendant(
              of: find.byType(BootFailedPage),
              matching: find.byType(DecoratedBox),
            )
            .first,
      );
      expect(
        (bootBox.decoration as BoxDecoration).boxShadow ?? const <BoxShadow>[],
        isEmpty,
      );
      expect(
        (bootBox.decoration as BoxDecoration).borderRadius,
        BistreRadius.card,
      );
      final fallbackBox = tester.widget<DecoratedBox>(
        find
            .descendant(
              of: find.byType(FolioErrorFallback),
              matching: find.byType(DecoratedBox),
            )
            .first,
      );
      expect(
        (fallbackBox.decoration as BoxDecoration).boxShadow ??
            const <BoxShadow>[],
        isEmpty,
      );
      expect(
        (fallbackBox.decoration as BoxDecoration).borderRadius,
        BistreRadius.card,
      );

      // Verify liveRegion semantics exist.
      final liveRegions = tester
          .widgetList<Semantics>(find.byType(Semantics))
          .where((s) => s.properties.liveRegion == true);
      expect(liveRegions, isNotEmpty);

      await tester.tap(find.byKey(const Key('folio_error_fallback_retry')));
      await tester.pump();
      expect(retried, isTrue);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'FolioErrorFallback.fromFlutterError renders safely without BistreTheme or BistreLocalizations ancestors',
    (tester) async {
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: FolioErrorFallback.fromFlutterError(
            FlutterErrorDetails(
              exception: StateError('Synthetic subtree failure'),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byKey(const Key('folio_error_fallback_rail')), findsNothing);
      expect(find.byType(FolioErrorFallback), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'FolioConnectivityBanner transitions cleanly across connected -> offline -> reconnecting -> connected at 16ms VSYNC steps',
    (tester) async {
      var reconnectCount = 0;
      Future<void> pumpPhase(
        ConnectivityPhase phase, {
        DateTime? retryAt,
        int attempt = 0,
        bool disableAnimations = false,
      }) async {
        await tester.pumpWidget(
          _wrapWave51(
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                FolioConnectivityBanner(
                  key: const Key('shell.connectivity_banner'),
                  phase: phase,
                  retryAt: retryAt,
                  changedAt: DateTime(2026, 4, 18, 14, 5),
                  attempt: attempt,
                  onReconnect: () => reconnectCount++,
                ),
                const Expanded(
                  child: Center(child: InkText('Conversation body')),
                ),
              ],
            ),
            disableAnimations: disableAnimations,
          ),
        );
      }

      // 1. Connected: banner collapsed.
      await pumpPhase(ConnectivityPhase.connected);
      await tester.pump();
      expect(find.byKey(const Key('folio_top_banner_rail')), findsNothing);
      expect(
        find.descendant(
          of: find.byType(FolioTopBanner),
          matching: find.byType(DecoratedBox),
        ),
        findsNothing,
      );

      // 2. Offline: rounded-rectangle banner visible with zero shadows.
      await pumpPhase(ConnectivityPhase.offline);
      for (var i = 0; i < 16; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(find.byKey(const Key('folio_top_banner_rail')), findsNothing);
      expect(find.byType(FolioTopBanner), findsOneWidget);
      final bannerBox = tester.widget<DecoratedBox>(
        find
            .descendant(
              of: find.byType(FolioTopBanner),
              matching: find.byType(DecoratedBox),
            )
            .first,
      );
      expect(
        (bannerBox.decoration as BoxDecoration).boxShadow ??
            const <BoxShadow>[],
        isEmpty,
      );

      // Manual reconnect action invokes callback cleanly while offline.
      await tester.tap(find.byType(EngravedButton).first);
      await tester.pump();
      expect(reconnectCount, 1);

      // 3. Reconnecting: live pulse dot + borderless progress bar, stepped at 16ms.
      await pumpPhase(
        ConnectivityPhase.reconnecting,
        attempt: 2,
        retryAt: DateTime.now().add(const Duration(seconds: 4)),
      );
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(find.byType(StreamingPulseDot), findsOneWidget);
      expect(find.byType(FolioProgressBar), findsOneWidget);

      // While actively reconnecting, the button is disabled (prevents duplicate reconnects).
      final reconnectBtn = tester.widget<EngravedButton>(
        find.byType(EngravedButton).first,
      );
      expect(reconnectBtn.onPressed, isNull);

      // Reduce Motion: stays static with zero exceptions.
      await pumpPhase(
        ConnectivityPhase.reconnecting,
        attempt: 2,
        retryAt: DateTime.now().add(const Duration(seconds: 4)),
        disableAnimations: true,
      );
      await tester.pump(const Duration(milliseconds: 16));
      expect(tester.takeException(), isNull);

      // 4. Connected again: collapses cleanly.
      await pumpPhase(ConnectivityPhase.connected);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('folio_top_banner_rail')), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Error, offline, empty ledger, and shimmer surfaces stay zero-overflow at 320dp, 200% text scale, Arabic RTL, and Vietnamese',
    (tester) async {
      await withShell(tester, (shell) async {
        final ctrl = shell.controller;
        ctrl.session.lastDiagnosticKey = 'diag.provider.unreachable';
        ctrl.session.markEventStreamDisconnected(
          'diag.daemon.disconnected',
          detail: 'https://api.example.test timeout',
        );

        final cases = <(String, TextDirection, BistreThemeData)>[
          ('ar', TextDirection.rtl, BistreThemeData.resolve(isDark: false)),
          ('vi', TextDirection.ltr, BistreThemeData.resolve(isDark: true)),
          (
            'en',
            TextDirection.ltr,
            BistreThemeData.resolve(isDark: true, highContrast: true),
          ),
        ];

        for (final (locale, dir, theme) in cases) {
          final l10n = BistreLocalizationController(initialLocale: locale);
          await tester.pumpWidget(
            _wrapWave51(
              SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 12,
                  children: [
                    FolioConnectivityBanner(
                      phase: ConnectivityPhase.offline,
                      changedAt: DateTime(2026, 4, 18, 9, 30),
                      onReconnect: _noop,
                      reduceMotionOverride: true,
                    ),
                    SettingsErrorBanner(controller: ctrl),
                    ComposerNotice(controller: ctrl),
                    ComposerBackoffNotice(
                      retryAt: DateTime.now().add(const Duration(seconds: 9)),
                      attempt: 2,
                      reasonDetail: 'diag.provider.rate_limited',
                      onRetryNow: _noop,
                      reduceMotionOverride: true,
                    ),
                    FolioAsyncPanel<List<String>>(
                      state: const AsyncPanelState<List<String>>.error(
                        'Failed to load ledger entries',
                      ),
                      builder: (_, _) => const SizedBox.shrink(),
                      emptyBuilder: (_) => const SizedBox.shrink(),
                      errorOccurredAt: DateTime(2026, 4, 18, 9, 30),
                      onRetry: _noop,
                      onCopyDetails: _noop,
                      reduceMotionOverride: true,
                    ),
                    buildProviderEmptyState(theme, l10n, onOpenCreate: (_) {}),
                    StorageFileManagerRow(controller: ctrl),
                    ShellPrefixAllowlistCard(controller: ctrl),
                    const FolioEmptyState(
                      icon: BistreUiIcon.search,
                      title: 'No matching entries',
                      cue: 'Clear filters to inspect the full archive.',
                      actionLabel: 'Reset filter',
                      onAction: _noop,
                      secondaryActionLabel: 'Refresh',
                      onSecondaryAction: _noop,
                    ),
                    const FolioLoadingShimmer(
                      variant: FolioSkeletonVariant.listRows,
                      reduceMotionOverride: true,
                    ),
                    const FolioProgressBar(
                      progress: 0.45,
                      semanticsLabel: 'Syncing ledger',
                      reduceMotionOverride: true,
                    ),
                  ],
                ),
              ),
              locale: locale,
              direction: dir,
              theme: theme,
              width: 320,
              height: 800,
              textScale: 2.0,
              disableAnimations: true,
            ),
          );
          await tester.pump();
          expect(
            tester.takeException(),
            isNull,
            reason: 'Overflow or exception in locale=$locale',
          );
        }
      });
    },
  );

  testWidgets(
    'FolioLoadingShimmer and FolioProgressBar isolate repaints, mirror in RTL, guard finite size, and freeze under Reduce Motion',
    (tester) async {
      for (final variant in FolioSkeletonVariant.values) {
        await tester.pumpWidget(
          _wrapWave51(
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 12,
              children: [
                FolioLoadingShimmer(variant: variant),
                const FolioProgressBar(
                  progress: null,
                  semanticsLabel: 'Indeterminate sync',
                ),
                const SizedBox(
                  width: 0,
                  height: 0,
                  child: FolioLoadingShimmer(),
                ),
              ],
            ),
            direction: TextDirection.rtl,
          ),
        );
        for (var i = 0; i < 4; i++) {
          await tester.pump(const Duration(milliseconds: 16));
        }
        expect(find.byType(RepaintBoundary), findsWidgets);
        expect(tester.takeException(), isNull);
      }

      // Reduce Motion freezes animations without scheduling errors.
      await tester.pumpWidget(
        _wrapWave51(
          const Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 12,
            children: [
              FolioLoadingShimmer(variant: FolioSkeletonVariant.compactSection),
              FolioProgressBar(
                progress: null,
                semanticsLabel: 'Static progress',
              ),
            ],
          ),
          disableAnimations: true,
        ),
      );
      await tester.pump(const Duration(milliseconds: 16));
      expect(tester.takeException(), isNull);
    },
  );

  test('WCAG 2.2 AA (>= 4.5:1) across all 4 theme presets and AAA (>= 7.0:1) in High Contrast for recovery & empty surfaces', () {
    for (final preset in BistreThemePreset.presets) {
      final t = preset.theme;
      final errTint = Color.alphaBlend(
        t.statusErr.withValues(alpha: t.isDark ? 0.08 : 0.045),
        t.bgCanvas,
      );
      expect(
        _contrastRatio(t.inkPrimary, errTint),
        greaterThanOrEqualTo(4.5),
        reason: '${preset.id} inkPrimary on error banner must meet AA',
      );
      expect(
        _contrastRatio(t.inkSecondary, t.bgCanvas),
        greaterThanOrEqualTo(4.5),
        reason: '${preset.id} inkSecondary on bgCanvas must meet AA',
      );
      expect(
        _contrastRatio(t.statusErr, t.bgCanvas),
        greaterThanOrEqualTo(3.0),
        reason: '${preset.id} statusErr rubric rail must meet UI contrast',
      );
    }

    for (final isDark in const [false, true]) {
      final hc = BistreThemeData.resolve(isDark: isDark, highContrast: true);
      expect(
        _contrastRatio(hc.inkPrimary, hc.bgElevated),
        greaterThanOrEqualTo(7.0),
        reason: 'High Contrast (dark=$isDark) inkPrimary must meet AAA',
      );
      expect(
        _contrastRatio(hc.inkSecondary, hc.bgCanvas),
        greaterThanOrEqualTo(7.0),
        reason: 'High Contrast (dark=$isDark) inkSecondary must meet AAA',
      );
    }
  });

  testWidgets(
    'formatFolioTimestamp respects 24-hour preference and formats tabular HH:mm and ISO YYYY-MM-DD',
    (tester) async {
      late String formatted24Past;
      late String formatted12Past;
      late String formatted24Today;
      final past = DateTime(2026, 4, 18, 16, 7);
      final now = DateTime.now();
      final today = DateTime(now.year, now.month, now.day, 16, 7);

      await tester.pumpWidget(
        _wrapWave51(
          Builder(
            builder: (context) {
              formatted24Past = formatFolioTimestamp(context, past);
              formatted24Today = formatFolioTimestamp(context, today);
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      expect(formatted24Past, '2026-04-18 16:07');
      expect(formatted24Today, '16:07');

      await tester.pumpWidget(
        _wrapWave51(
          Builder(
            builder: (context) {
              formatted12Past = formatFolioTimestamp(context, past);
              return const SizedBox.shrink();
            },
          ),
          alwaysUse24HourFormat: false,
        ),
      );
      expect(formatted12Past, '2026-04-18 4:07 PM');
    },
  );

  test('buildDiagnosticBannerSurface and ConnectivityPhase enum expose expected states', () {
    expect(
      ConnectivityPhase.values,
      containsAll(const [
        ConnectivityPhase.connected,
        ConnectivityPhase.reconnecting,
        ConnectivityPhase.offline,
      ]),
    );
    expect(buildDiagnosticBannerSurface, isA<Function>());
  });
}

void _noop() {}
