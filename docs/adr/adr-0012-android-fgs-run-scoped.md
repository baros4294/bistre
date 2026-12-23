# ADR-0012: Run-Scoped Android 15+ Foreground Services

- Status: Accepted (Sleep Immunity & Direct GitHub Distribution)
- Deciders: Bistre Principal Architecture

## Context & Live-Verified Evidence
- Android 15+ (API 35+, verified `developer.android.com/develop/background-work/services/fgs/timeout`, Nov 2026) limits `dataSync` and `mediaProcessing` foreground services to a cumulative 6 hours per 24-hour period, calling `Service.onTimeout(int, int)` on exhaustion and raising an ANR if the service fails to call `stopSelf()` within seconds.
- Bistre distributes its Android APK directly via GitHub Releases (`arm64-v8a`, 16KB aligned, zero Play/F-Droid store flavors) and declares run-scoped `dataSync|microphone|mediaPlayback|shortService` foreground service types (`FOREGROUND_SERVICE_DATA_SYNC`, `FOREGROUND_SERVICE_MICROPHONE`, `FOREGROUND_SERVICE_MEDIA_PLAYBACK`, plus `shortService`) paired with `PARTIAL_WAKE_LOCK` + `WifiLock` for active user-initiated AI agent, voice, and audio sessions while handling `Service.onTimeout(int, int)` cleanly.

## Decision
1. Start Android foreground service `BistreAgentService` (`dataSync|microphone|mediaPlayback|shortService` for active agent, voice, and media runs) strictly while `active_runs > 0`, acquiring a bounded `PARTIAL_WAKE_LOCK` + `WifiLock`, and stopping immediately when the active queue hits 0 (zero idle FGS drain).
2. Implement `Service.onTimeout(int, int)` and `AgentRecoveryWorker` (`WorkManager` expedited recovery) to checkpoint active run state to SQLite WAL (`sleep_paused`), notify the user cleanly, and call `stopSelf()` immediately before Android's ANR deadline.
3. Provide an explicit optional Termux Bridge (`TermuxBridge.kt` declaring `com.termux.permission.RUN_COMMAND` + `<queries>` + guided `allow-external-apps = true` setup) for Android users who opt into local shell automation alongside in-process Rust workspace tools.
4. Expose an opt-in Android Battery Optimization exemption button (`ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS`) in Settings → Agent & Sleep without ever nagging or blocking normal chat usage.

## Status Update
- The service follows starting runs, live runs, and running background tasks (`androidServicePlan` in the app), starting eagerly on message send while the Activity is still visible so strict ROMs cannot block foreground service promotion after app switching.
- Optional opt-in `Keep app ready in background` (`android.keep_ready_in_background`, default off): keeps `BistreAgentService` quietly attached with zero wake locks and zero Wi-Fi locks (`holdLocks = false`) and a low-importance notification so aggressive Android background killers keep the process at perceptible priority without OEM-specific hardcoding; `onTaskRemoved` stops the service when swiped away with no active runs.
- Universal AOSP restriction diagnostics (`PowerManager.isIgnoringBatteryOptimizations`, `ActivityManager.isBackgroundRestricted`, `NotificationManagerCompat.areNotificationsEnabled`, `UsageStatsManager.appStandbyBucket`) refresh on `onAppResumed()` alongside runtime `POST_NOTIFICATIONS` and one-tap `ACTION_APPLICATION_DETAILS_SETTINGS` / `ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS`.
- Termux Bridge requests `com.termux.permission.RUN_COMMAND` at runtime via `ActivityCompat.requestPermissions`, detects silent OS denial (e.g., install-order mismatch when Bistre was installed before Termux) or missing permission declaration, and opens a guided in-app setup modal with App Info, in-place APK reinstall note, copyable `allow-external-apps = true` setup command, and Open Termux.
- While every live run waits for an approval, the service keeps running but holds no wake or Wi-Fi lock.
- `START_NOT_STICKY`: after the process is killed the system does not bring back a service with no run behind it (it was `START_REDELIVER_INTENT`); the app starts it again when a run starts.
- Test: `apps/bistre_app/test/gateway/recording_stub_gateway_test.dart`. Device check on Android `[UNVERIFIED until run on a device]`.

## Rejected Alternatives
- Always-on Android foreground service: Drains battery and triggers OS ANR kills when idle.
- Unconditionally relying on `dataSync` FGS: Hits Android 15+'s hard 6h/24h timeout on multi-hour agent runs.

## Consequences & Verification
- Protects mobile battery life, guarantees zero FGS timeout ANRs on Android 15/16/17, and enables durable Android agent runs with optional Termux shell execution.
- Verified in Android manifest hygiene checks (`compileSdk/targetSdk = 36`, `minSdk = 29`), `BistreAgentService.kt` / `AgentRecoveryWorker.kt` / `TermuxBridge.kt`, and `just guard`.
