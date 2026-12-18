import 'dart:async';

import 'package:flutter/foundation.dart' show ChangeNotifier;

import '../../../bridge/bistre_engine.dart';
import '../../chat/timeline/tool_timeline_view.dart';
import 'folio_controller_models.dart';
import 'live_turn_notifier.dart';

/// Standalone store for engine boot lifecycle, active runs, live streaming,
/// backoff/retry diagnostics, power guard, and crash reporting.
class SessionStore extends ChangeNotifier {
  SessionStore({
    String? pendingCrashReport,
    required bool Function() shouldPace,
  }) : pendingCrashReport = pendingCrashReport,
       liveTurn = LiveTurnNotifier()..shouldPace = shouldPace;

  static const int kMaxEventResubscribes = 3;
  static const int kAgentRunsPageLimit = 30;

  BootState bootState = BootState.loading;
  String? bootDataDir;
  EngineHealth? health;
  bool lowMemoryMode = false;
  bool disposed = false;
  bool engineShutDown = false;
  int eventResubscribesLeft = kMaxEventResubscribes;
  StreamSubscription<BistreEvent>? eventSub;

  String? pendingCrashReport;
  String? lastDiagnosticKey;
  String? lastDiagnosticReason;
  DateTime? backoffRetryAt;
  int? backoffAttempt;
  String? retryReasonDetail;

  final Map<String, String> liveRuns = <String, String>{};
  final Set<String> startingRuns = <String>{};
  final Map<String, LiveTurn> backgroundTurns = <String, LiveTurn>{};
  final Set<String> unreadDone = <String>{};
  final Map<String, List<ToolActivityEntry>> toolActivitiesByThread =
      <String, List<ToolActivityEntry>>{};
  final Set<String> dismissedInterruptions = <String>{};

  List<EngineAgentRun> agentRuns = const <EngineAgentRun>[];
  List<EngineSteeringMessage> pendingSteering = const <EngineSteeringMessage>[];
  EnginePowerGuardStatus powerStatus = const EnginePowerGuardStatus();

  final FolioChatActionState chatState = FolioChatActionState();
  final LiveTurnNotifier liveTurn;

  void notify() {
    if (!disposed) notifyListeners();
  }

  @override
  void dispose() {
    disposed = true;
    liveTurn.dispose();
    unawaited(eventSub?.cancel());
    super.dispose();
  }
}
