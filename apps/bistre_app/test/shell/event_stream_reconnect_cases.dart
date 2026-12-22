import 'dart:async';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

void registerEventStreamReconnectTests() {
  testWidgets(
    'exhausted event resubscribes set diag.daemon.disconnected and reconnect restores',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Resilience');
      final controllers = <StreamController<BistreEvent>>[];
      gw.onSync('subscribeEvents', (_) {
        final ctrl = StreamController<BistreEvent>.broadcast();
        controllers.add(ctrl);
        return ctrl.stream;
      });
      await withShell(t, gw: gw, (s) async {
        final ctrl = s.controller;
        await ctrl.selectThread(thread.id);
        await t.pump();
        for (var i = 0; i < SessionStore.kMaxEventResubscribes; i++) {
          await controllers.last.close();
          await t.pump(Duration(milliseconds: (250 << i) + 50));
        }
        await controllers.last.close();
        await t.pump();
        expect(ctrl.session.eventStreamDisconnected, isTrue);
        expect(ctrl.lastDiagnosticKey, 'diag.daemon.disconnected');
        expect(ctrl.lastDiagnosticKey, isNot('diag.runtime.not_initialized'));
        ctrl.session.liveRuns[thread.id] = 'stale-node';
        final subsBefore = controllers.length;
        await ctrl.reconnectEventStream();
        await t.pump();
        expect(gw.callsTo('reconnectEventStream'), hasLength(1));
        expect(controllers.length, greaterThan(subsBefore));
        expect(ctrl.session.eventStreamDisconnected, isFalse);
        expect(ctrl.lastDiagnosticKey, isNull);
        expect(ctrl.isThreadStreaming(thread.id), isFalse);
      });
    },
  );

  testWidgets(
    'event stream error then close uses one retry per drop and marks disconnect',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final controllers = <StreamController<BistreEvent>>[];
      gw.onSync('subscribeEvents', (_) {
        final ctrl = StreamController<BistreEvent>.broadcast();
        controllers.add(ctrl);
        return ctrl.stream;
      });
      await withShell(t, gw: gw, (s) async {
        final ctrl = s.controller;
        for (var i = 0; i < SessionStore.kMaxEventResubscribes; i++) {
          final subsBefore = controllers.length;
          controllers.last.addError(StateError('stream drop $i'));
          await controllers.last.close();
          await t.pump();
          expect(
            ctrl.session.eventResubscribesLeft,
            SessionStore.kMaxEventResubscribes - 1 - i,
          );
          expect(controllers.length, subsBefore);
          await t.pump(Duration(milliseconds: (250 << i) + 50));
          expect(controllers.length, subsBefore + 1);
        }
        final finalSubs = controllers.length;
        controllers.last.addError(
          StateError('diag.daemon.disconnected: final drop'),
        );
        await controllers.last.close();
        await t.pump();
        expect(ctrl.session.eventStreamDisconnected, isTrue);
        expect(ctrl.lastDiagnosticKey, 'diag.daemon.disconnected');
        expect(controllers.length, finalSubs);
      });
    },
  );

  testWidgets(
    'disposing or shutting down mid-backoff cancels pending reconnect timer',
    (t) async {
      mockHostChannel(t, (_) => null);
      final shutdownGw = RecordingStubGateway(seedConnectedOpenAi: true);
      final shutdownCtrls = <StreamController<BistreEvent>>[];
      shutdownGw.onSync('subscribeEvents', (_) {
        final ctrl = StreamController<BistreEvent>.broadcast();
        shutdownCtrls.add(ctrl);
        return ctrl.stream;
      });
      await withShell(t, gw: shutdownGw, (s) async {
        final subsOnShutdown = shutdownCtrls.length;
        shutdownCtrls.last.addError(StateError('shutdown drop'));
        await shutdownCtrls.last.close();
        await t.pump();
        await s.controller.shutdownEngine();
        await t.pump(const Duration(milliseconds: 500));
        expect(shutdownCtrls.length, subsOnShutdown);
      });

      final disposeGw = RecordingStubGateway(seedConnectedOpenAi: true);
      final disposeCtrls = <StreamController<BistreEvent>>[];
      disposeGw.onSync('subscribeEvents', (_) {
        final ctrl = StreamController<BistreEvent>.broadcast();
        disposeCtrls.add(ctrl);
        return ctrl.stream;
      });
      late int subsOnDispose;
      await withShell(t, gw: disposeGw, (s) async {
        subsOnDispose = disposeCtrls.length;
        disposeCtrls.last.addError(StateError('mid-backoff drop'));
        await disposeCtrls.last.close();
        await t.pump();
      });
      expect(disposeCtrls.length, subsOnDispose);
    },
  );
}
