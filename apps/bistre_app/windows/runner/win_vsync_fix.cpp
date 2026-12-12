#include "win_vsync_fix.h"

#include <windows.h>
#include <dwmapi.h>
#include <delayimp.h>
#include <timeapi.h>

#include <atomic>
#include <cmath>
#include <cstring>
#include <mutex>

#ifndef PROCESS_POWER_THROTTLING_IGNORE_TIMER_RESOLUTION
#define PROCESS_POWER_THROTTLING_IGNORE_TIMER_RESOLUTION 0x4
#endif

namespace {

using DwmGetCompositionTimingInfoFn = HRESULT(WINAPI*)(HWND, DWM_TIMING_INFO*);
using DwmIsCompositionEnabledFn = HRESULT(WINAPI*)(BOOL*);

DwmGetCompositionTimingInfoFn g_real_dwm_timing = nullptr;
DwmIsCompositionEnabledFn g_real_dwm_enabled = nullptr;
std::atomic<bool> g_force_swap_sync{false};
std::atomic<bool> g_timer_period_active{false};

std::mutex g_rate_mutex;
bool g_has_cached_rate = false;
UNSIGNED_RATIO g_cached_rate = {60, 1};
double g_cached_hz = 60.0;

double RatioToHz(const UNSIGNED_RATIO& ratio) {
  if (ratio.uiDenominator == 0 || ratio.uiNumerator == 0) {
    return 0.0;
  }
  return static_cast<double>(ratio.uiNumerator) /
         static_cast<double>(ratio.uiDenominator);
}

// Queries a clean initial refresh rate from DWM (falling back to the primary
// display's active mode). Kept fixed until `WM_DISPLAYCHANGE` or a genuine
// refresh-rate change (> 0.5 Hz) so `SnapToNextTick` never shifts phase on
// 100 ns DWM `rateRefresh` jitter.
UNSIGNED_RATIO MeasureStableRate(const DWM_TIMING_INFO& live_info) {
  const double live_hz = RatioToHz(live_info.rateRefresh);
  if (live_hz >= 23.0 && live_hz <= 480.0) {
    if (g_force_swap_sync.load(std::memory_order_relaxed)) {
      // Pad the interval by +50 ppm (~0.8 us at 60 Hz) so Flutter's synthetic
      // `SnapToNextTick` timer never outruns hardware `Present(1, 0)` and
      // fills the 2-buffer swapchain queue (which causes 33.3 ms backpressure
      // stalls and adds +1 frame of input lag).
      constexpr uint64_t kNum = 10000000ULL;
      const double denom =
          (static_cast<double>(kNum) / live_hz) * 1.00005;
      const uint32_t padded_denom = static_cast<uint32_t>(denom + 0.5);
      if (padded_denom > 0) {
        return UNSIGNED_RATIO{static_cast<uint32_t>(kNum), padded_denom};
      }
    }
    return live_info.rateRefresh;
  }
  DEVMODEW mode{};
  mode.dmSize = sizeof(mode);
  if (::EnumDisplaySettingsW(nullptr, ENUM_CURRENT_SETTINGS, &mode) &&
      mode.dmDisplayFrequency >= 24 && mode.dmDisplayFrequency <= 480) {
    return UNSIGNED_RATIO{mode.dmDisplayFrequency, 1};
  }
  return UNSIGNED_RATIO{60, 1};
}

HRESULT WINAPI StableDwmGetCompositionTimingInfo(HWND hwnd,
                                                 DWM_TIMING_INFO* info) {
  if (g_real_dwm_timing == nullptr) {
    return E_FAIL;
  }
  const HRESULT hr = g_real_dwm_timing(hwnd, info);
  if (hr != S_OK || info == nullptr) {
    return hr;
  }

  std::lock_guard<std::mutex> lock(g_rate_mutex);
  const double live_hz = RatioToHz(info->rateRefresh);
  // Refresh the cached rate only on first call, explicit display change, or a
  // genuine mode switch (> 0.5 Hz delta, e.g. 60 Hz <-> 120 Hz). Sub-0.01 Hz
  // DWM clock jitter is filtered out so Flutter's frame grid stays phase-locked.
  if (!g_has_cached_rate ||
      (live_hz >= 23.0 && live_hz <= 480.0 &&
       std::fabs(live_hz - g_cached_hz) > 0.5)) {
    g_cached_rate = MeasureStableRate(*info);
    g_cached_hz = RatioToHz(g_cached_rate);
    g_has_cached_rate = true;
  }
  info->rateRefresh = g_cached_rate;
  return hr;
}

HRESULT WINAPI SyncDwmIsCompositionEnabled(BOOL* enabled) {
  if (g_force_swap_sync.load(std::memory_order_relaxed)) {
    if (enabled != nullptr) {
      *enabled = FALSE;
    }
    return S_OK;
  }
  if (g_real_dwm_enabled == nullptr) {
    return E_FAIL;
  }
  return g_real_dwm_enabled(enabled);
}

bool PatchDelayImportSlot(HMODULE module,
                          const char* target_dll,
                          const char* target_fn,
                          void* replacement) {
  if (module == nullptr || replacement == nullptr) {
    return false;
  }
  auto* base = reinterpret_cast<uint8_t*>(module);
  auto* dos = reinterpret_cast<IMAGE_DOS_HEADER*>(base);
  if (dos->e_magic != IMAGE_DOS_SIGNATURE) {
    return false;
  }
  auto* nt = reinterpret_cast<IMAGE_NT_HEADERS*>(base + dos->e_lfanew);
  if (nt->Signature != IMAGE_NT_SIGNATURE) {
    return false;
  }
  const IMAGE_DATA_DIRECTORY& dir =
      nt->OptionalHeader.DataDirectory[IMAGE_DIRECTORY_ENTRY_DELAY_IMPORT];
  if (dir.VirtualAddress == 0 || dir.Size < sizeof(ImgDelayDescr)) {
    return false;
  }

  auto* desc = reinterpret_cast<ImgDelayDescr*>(base + dir.VirtualAddress);
  for (; desc->rvaDLLName != 0; ++desc) {
    if ((desc->grAttrs & dlattrRva) == 0) {
      continue;
    }
    const char* dll_name = reinterpret_cast<const char*>(base + desc->rvaDLLName);
    if (_stricmp(dll_name, target_dll) != 0) {
      continue;
    }
    auto* name_thunk =
        reinterpret_cast<IMAGE_THUNK_DATA*>(base + desc->rvaINT);
    auto* iat_thunk =
        reinterpret_cast<IMAGE_THUNK_DATA*>(base + desc->rvaIAT);
    for (; name_thunk->u1.AddressOfData != 0; ++name_thunk, ++iat_thunk) {
      if (IMAGE_SNAP_BY_ORDINAL(name_thunk->u1.Ordinal)) {
        continue;
      }
      auto* import_by_name = reinterpret_cast<IMAGE_IMPORT_BY_NAME*>(
          base + name_thunk->u1.AddressOfData);
      if (std::strcmp(import_by_name->Name, target_fn) != 0) {
        continue;
      }
      DWORD old_protect = 0;
      if (!::VirtualProtect(&iat_thunk->u1.Function,
                            sizeof(iat_thunk->u1.Function), PAGE_READWRITE,
                            &old_protect)) {
        return false;
      }
      iat_thunk->u1.Function = reinterpret_cast<ULONGLONG>(replacement);
      DWORD unused = 0;
      ::VirtualProtect(&iat_thunk->u1.Function, sizeof(iat_thunk->u1.Function),
                       old_protect, &unused);
      return true;
    }
  }
  return false;
}

// Keeps Windows 11 from throttling `timeBeginPeriod(1)` back down to 15.625 ms,
// which beats against a 60 Hz (16.667 ms) display and causes periodic 33.3 ms
// frame drops in Flutter's `TimerThread` (`cv_.wait_until`).
void EnableHighPrecisionTimers() {
  PROCESS_POWER_THROTTLING_STATE throttling{};
  throttling.Version = PROCESS_POWER_THROTTLING_CURRENT_VERSION;
  throttling.ControlMask = PROCESS_POWER_THROTTLING_IGNORE_TIMER_RESOLUTION;
  throttling.StateMask = 0;
  ::SetProcessInformation(::GetCurrentProcess(), ProcessPowerThrottling,
                          &throttling, sizeof(throttling));
  if (::timeBeginPeriod(1) == TIMERR_NOERROR) {
    g_timer_period_active.store(true, std::memory_order_relaxed);
  }
}

}  // namespace

void InstallWinVsyncFix(WinVsyncFixMode mode) {
  if (mode == WinVsyncFixMode::kDisabled) {
    return;
  }
  EnableHighPrecisionTimers();
  HMODULE dwm = ::LoadLibraryW(L"dwmapi.dll");
  if (dwm == nullptr) {
    return;
  }
  g_real_dwm_timing = reinterpret_cast<DwmGetCompositionTimingInfoFn>(
      ::GetProcAddress(dwm, "DwmGetCompositionTimingInfo"));
  g_real_dwm_enabled = reinterpret_cast<DwmIsCompositionEnabledFn>(
      ::GetProcAddress(dwm, "DwmIsCompositionEnabled"));

  HMODULE flutter_dll = ::GetModuleHandleW(L"flutter_windows.dll");
  if (flutter_dll == nullptr) {
    return;
  }
  if (g_real_dwm_timing != nullptr) {
    PatchDelayImportSlot(
        flutter_dll, "dwmapi.dll", "DwmGetCompositionTimingInfo",
        reinterpret_cast<void*>(&StableDwmGetCompositionTimingInfo));
  }
  if (mode == WinVsyncFixMode::kStableRateAndSwapSync &&
      g_real_dwm_enabled != nullptr) {
    g_force_swap_sync.store(true, std::memory_order_relaxed);
    PatchDelayImportSlot(
        flutter_dll, "dwmapi.dll", "DwmIsCompositionEnabled",
        reinterpret_cast<void*>(&SyncDwmIsCompositionEnabled));
  }
}

void NotifyWinVsyncDisplayChanged() {
  std::lock_guard<std::mutex> lock(g_rate_mutex);
  g_has_cached_rate = false;
}

void ShutdownWinVsyncFix() {
  if (g_timer_period_active.exchange(false, std::memory_order_relaxed)) {
    ::timeEndPeriod(1);
  }
}
