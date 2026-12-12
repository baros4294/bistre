#ifndef RUNNER_WIN_VSYNC_FIX_H_
#define RUNNER_WIN_VSYNC_FIX_H_

// Stabilizes Flutter Windows' vsync clock on Flutter 3.50.x:
// 1. Upstream Flutter (flutter/flutter#97334, #190289) calls
//    `DwmGetCompositionTimingInfo` on every vsync and snaps system uptime from
//    clock zero (`SnapToNextTick(now, 0, interval)`). When DWM's `rateRefresh`
//    oscillates by 100 ns on multi-day uptimes, the frame grid jumps phase
//    randomly by 0..16.7 ms mid-animation, producing phantom ~6 ms frames and
//    ~27-33 ms stalls. Caching a stable `rateRefresh` (refreshed on display
//    mode changes) eliminates the synthetic grid jumps.
// 2. Optionally overrides `DwmIsCompositionEnabled` for `flutter_windows.dll`
//    so `FlutterWindowsView::NeedsVsync()` enables `eglSwapInterval(1)`
//    (DXGI `Present(1, 0)`), synchronizing presents to real DWM vblank.
enum class WinVsyncFixMode {
  kDisabled,
  kStableRateOnly,
  kStableRateAndSwapSync,
};

// Installs the delay-load import shim on `flutter_windows.dll` before the
// Flutter engine starts. Safe no-op if the module or imports are not present.
void InstallWinVsyncFix(WinVsyncFixMode mode);

// Refreshes the cached display refresh rate after `WM_DISPLAYCHANGE`.
void NotifyWinVsyncDisplayChanged();

// Releases timer-resolution requests on clean exit.
void ShutdownWinVsyncFix();

#endif  // RUNNER_WIN_VSYNC_FIX_H_
