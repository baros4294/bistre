import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'the Android service follows active work and opt-in keep-ready mode',
    () {
      // One of two runs finished: the service stays for the other (it used to stop).
      expect(
        androidServicePlan(liveRuns: 1, waitingForApproval: 0, keepAwake: true),
        const AndroidServicePlan(run: true, activeCount: 1, holdLocks: true),
      );
      // Starting runs and active background tasks promote the service eagerly.
      expect(
        androidServicePlan(
          liveRuns: 0,
          waitingForApproval: 0,
          keepAwake: true,
          startingRuns: 1,
        ),
        const AndroidServicePlan(run: true, activeCount: 1, holdLocks: true),
      );
      expect(
        androidServicePlan(
          liveRuns: 0,
          waitingForApproval: 0,
          keepAwake: true,
          activeBackgroundTasks: 1,
        ),
        const AndroidServicePlan(run: true, activeCount: 1, holdLocks: true),
      );
      // Every live run waits for the user: keep the service, release the wake locks.
      expect(
        androidServicePlan(liveRuns: 2, waitingForApproval: 2, keepAwake: true),
        const AndroidServicePlan(run: true, activeCount: 2, holdLocks: false),
      );
      // Opt-in quiet keep-ready keeps FGS attached with zero wake locks when idle.
      expect(
        androidServicePlan(
          liveRuns: 0,
          waitingForApproval: 0,
          keepAwake: true,
          keepReadyInBackground: true,
        ),
        const AndroidServicePlan(
          run: true,
          activeCount: 0,
          holdLocks: false,
          keepReady: true,
        ),
      );
      // Active run takes priority over idle keep-ready mode and acquires wake locks.
      expect(
        androidServicePlan(
          liveRuns: 1,
          waitingForApproval: 0,
          keepAwake: true,
          keepReadyInBackground: true,
        ),
        const AndroidServicePlan(run: true, activeCount: 1, holdLocks: true),
      );
      // Nothing runs and keep-ready is off: stop.
      expect(
        androidServicePlan(
          liveRuns: 0,
          waitingForApproval: 0,
          keepAwake: true,
        ).run,
        isFalse,
      );
      // The user turned "Keep awake while running" off with keep-ready off.
      expect(
        androidServicePlan(
          liveRuns: 3,
          waitingForApproval: 0,
          keepAwake: false,
        ).run,
        isFalse,
      );
    },
  );
}
