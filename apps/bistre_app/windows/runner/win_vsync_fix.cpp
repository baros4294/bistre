#include "win_vsync_fix.h"

#include <windows.h>
#include <dwmapi.h>
#include <delayimp.h>
#include <timeapi.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstddef>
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
HMODULE g_dwm_module = nullptr;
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

struct ScopedVirtualProtect {
  void* addr = nullptr;
  size_t size = 0;
  DWORD old_protect = 0;
  bool active = false;

  ScopedVirtualProtect(void* target, size_t len, DWORD new_protect)
      : addr(target), size(len) {
    if (addr != nullptr && size > 0) {
      active = ::VirtualProtect(addr, size, new_protect, &old_protect) != FALSE;
    }
  }
  ~ScopedVirtualProtect() {
    if (active) {
      DWORD unused = 0;
      ::VirtualProtect(addr, size, old_protect, &unused);
    }
  }
  ScopedVirtualProtect(const ScopedVirtualProtect&) = delete;
  ScopedVirtualProtect& operator=(const ScopedVirtualProtect&) = delete;
};

struct ScopedModule {
  HMODULE handle = nullptr;
  explicit ScopedModule(HMODULE h) : handle(h) {}
  ~ScopedModule() {
    if (handle != nullptr) {
      ::FreeLibrary(handle);
    }
  }
  HMODULE release() {
    HMODULE h = handle;
    handle = nullptr;
    return h;
  }
  ScopedModule(const ScopedModule&) = delete;
  ScopedModule& operator=(const ScopedModule&) = delete;
};

bool RvaInSections(const IMAGE_SECTION_HEADER* sections,
                   size_t num_sections,
                   size_t image_size,
                   size_t rva,
                   size_t len) {
  if (rva == 0 || rva > image_size || len > image_size - rva) {
    return false;
  }
  for (size_t i = 0; i < num_sections; ++i) {
    const size_t sec_va = static_cast<size_t>(sections[i].VirtualAddress);
    if (sec_va >= image_size) {
      continue;
    }
    const size_t raw_span = static_cast<size_t>(
        (std::max)(sections[i].Misc.VirtualSize, sections[i].SizeOfRawData));
    const size_t sec_span = (std::min)(raw_span, image_size - sec_va);
    if (rva >= sec_va && rva - sec_va <= sec_span &&
        len <= sec_span - (rva - sec_va)) {
      return true;
    }
  }
  return false;
}

bool RvaCStringValid(const uint8_t* base,
                     const IMAGE_SECTION_HEADER* sections,
                     size_t num_sections,
                     size_t image_size,
                     size_t rva,
                     size_t max_len) {
  if (rva == 0 || rva >= image_size) {
    return false;
  }
  for (size_t i = 0; i < num_sections; ++i) {
    const size_t sec_va = static_cast<size_t>(sections[i].VirtualAddress);
    if (sec_va >= image_size) {
      continue;
    }
    const size_t raw_span = static_cast<size_t>(
        (std::max)(sections[i].Misc.VirtualSize, sections[i].SizeOfRawData));
    const size_t sec_span = (std::min)(raw_span, image_size - sec_va);
    if (rva >= sec_va && rva - sec_va < sec_span) {
      const size_t avail = (std::min)(max_len, sec_span - (rva - sec_va));
      return std::memchr(base + rva, '\0', avail) != nullptr;
    }
  }
  return false;
}

bool PatchDelayImportSlot(HMODULE module,
                          const char* target_dll,
                          const char* target_fn,
                          void* replacement) {
  if (module == nullptr || target_dll == nullptr || target_fn == nullptr ||
      replacement == nullptr) {
    return false;
  }
  auto* base = reinterpret_cast<uint8_t*>(module);
  const auto* dos = reinterpret_cast<const IMAGE_DOS_HEADER*>(base);
  if (dos->e_magic != IMAGE_DOS_SIGNATURE) {
    return false;
  }
  constexpr LONG kMaxLfanew = 0x100000;
  if (dos->e_lfanew < static_cast<LONG>(sizeof(IMAGE_DOS_HEADER)) ||
      dos->e_lfanew > kMaxLfanew) {
    return false;
  }
  const size_t lfanew = static_cast<size_t>(dos->e_lfanew);
  const auto* nt = reinterpret_cast<const IMAGE_NT_HEADERS*>(base + lfanew);
  if (nt->Signature != IMAGE_NT_SIGNATURE ||
      nt->OptionalHeader.Magic != IMAGE_NT_OPTIONAL_HDR_MAGIC ||
      nt->FileHeader.SizeOfOptionalHeader < sizeof(IMAGE_OPTIONAL_HEADER)) {
    return false;
  }
  const size_t image_size = static_cast<size_t>(nt->OptionalHeader.SizeOfImage);
  if (image_size < lfanew + sizeof(IMAGE_NT_HEADERS) ||
      nt->OptionalHeader.NumberOfRvaAndSizes <=
          IMAGE_DIRECTORY_ENTRY_DELAY_IMPORT) {
    return false;
  }

  const size_t sec_offset = lfanew +
                            offsetof(IMAGE_NT_HEADERS, OptionalHeader) +
                            static_cast<size_t>(nt->FileHeader.SizeOfOptionalHeader);
  const size_t num_sections = static_cast<size_t>(nt->FileHeader.NumberOfSections);
  if (num_sections == 0 || num_sections > 128 || sec_offset > image_size ||
      num_sections > (image_size - sec_offset) / sizeof(IMAGE_SECTION_HEADER)) {
    return false;
  }
  const auto* sections =
      reinterpret_cast<const IMAGE_SECTION_HEADER*>(base + sec_offset);

  const IMAGE_DATA_DIRECTORY& dir =
      nt->OptionalHeader.DataDirectory[IMAGE_DIRECTORY_ENTRY_DELAY_IMPORT];
  if (dir.VirtualAddress == 0 || dir.Size < sizeof(ImgDelayDescr) ||
      !RvaInSections(sections, num_sections, image_size, dir.VirtualAddress,
                     dir.Size)) {
    return false;
  }

  const size_t max_descs = static_cast<size_t>(dir.Size) / sizeof(ImgDelayDescr);
  const auto* descs =
      reinterpret_cast<const ImgDelayDescr*>(base + dir.VirtualAddress);
  for (size_t i = 0; i < max_descs && descs[i].rvaDLLName != 0; ++i) {
    const ImgDelayDescr& desc = descs[i];
    if ((desc.grAttrs & dlattrRva) == 0 || desc.rvaINT == 0 ||
        desc.rvaIAT == 0) {
      continue;
    }
    if (!RvaCStringValid(base, sections, num_sections, image_size,
                         desc.rvaDLLName, 260)) {
      continue;
    }
    const char* dll_name = reinterpret_cast<const char*>(base + desc.rvaDLLName);
    if (_stricmp(dll_name, target_dll) != 0) {
      continue;
    }
    constexpr size_t kMaxThunks = 4096;
    for (size_t idx = 0; idx < kMaxThunks; ++idx) {
      const size_t stride = idx * sizeof(IMAGE_THUNK_DATA);
      if (stride > image_size ||
          !RvaInSections(sections, num_sections, image_size,
                         static_cast<size_t>(desc.rvaINT) + stride,
                         sizeof(IMAGE_THUNK_DATA)) ||
          !RvaInSections(sections, num_sections, image_size,
                         static_cast<size_t>(desc.rvaIAT) + stride,
                         sizeof(IMAGE_THUNK_DATA))) {
        break;
      }
      const auto* name_thunk = reinterpret_cast<const IMAGE_THUNK_DATA*>(
          base + desc.rvaINT + stride);
      auto* iat_thunk =
          reinterpret_cast<IMAGE_THUNK_DATA*>(base + desc.rvaIAT + stride);
      if (name_thunk->u1.AddressOfData == 0) {
        break;
      }
      if (IMAGE_SNAP_BY_ORDINAL(name_thunk->u1.Ordinal)) {
        continue;
      }
      const uint64_t name_rva64 =
          static_cast<uint64_t>(name_thunk->u1.AddressOfData);
      if (name_rva64 == 0 || name_rva64 >= image_size) {
        continue;
      }
      const size_t name_rva = static_cast<size_t>(name_rva64);
      if (!RvaInSections(sections, num_sections, image_size, name_rva,
                         sizeof(IMAGE_IMPORT_BY_NAME)) ||
          !RvaCStringValid(base, sections, num_sections, image_size,
                           name_rva + offsetof(IMAGE_IMPORT_BY_NAME, Name),
                           256)) {
        continue;
      }
      const auto* import_by_name =
          reinterpret_cast<const IMAGE_IMPORT_BY_NAME*>(base + name_rva);
      if (std::strcmp(import_by_name->Name, target_fn) != 0) {
        continue;
      }
      ScopedVirtualProtect protect(&iat_thunk->u1.Function,
                                   sizeof(iat_thunk->u1.Function),
                                   PAGE_READWRITE);
      if (!protect.active) {
        return false;
      }
      iat_thunk->u1.Function = reinterpret_cast<ULONG_PTR>(replacement);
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
  ScopedModule dwm(
      ::LoadLibraryExW(L"dwmapi.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32));
  if (dwm.handle == nullptr) {
    return;
  }
  g_real_dwm_timing = reinterpret_cast<DwmGetCompositionTimingInfoFn>(
      ::GetProcAddress(dwm.handle, "DwmGetCompositionTimingInfo"));
  g_real_dwm_enabled = reinterpret_cast<DwmIsCompositionEnabledFn>(
      ::GetProcAddress(dwm.handle, "DwmIsCompositionEnabled"));

  HMODULE flutter_dll = ::GetModuleHandleW(L"flutter_windows.dll");
  if (flutter_dll == nullptr) {
    return;
  }
  bool patched = false;
  if (g_real_dwm_timing != nullptr) {
    patched = PatchDelayImportSlot(
                  flutter_dll, "dwmapi.dll", "DwmGetCompositionTimingInfo",
                  reinterpret_cast<void*>(&StableDwmGetCompositionTimingInfo)) ||
              patched;
  }
  if (mode == WinVsyncFixMode::kStableRateAndSwapSync &&
      g_real_dwm_enabled != nullptr) {
    g_force_swap_sync.store(true, std::memory_order_relaxed);
    patched = PatchDelayImportSlot(
                  flutter_dll, "dwmapi.dll", "DwmIsCompositionEnabled",
                  reinterpret_cast<void*>(&SyncDwmIsCompositionEnabled)) ||
              patched;
  }
  if (patched) {
    if (g_dwm_module != nullptr) {
      ::FreeLibrary(g_dwm_module);
    }
    g_dwm_module = dwm.release();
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
  if (g_dwm_module != nullptr) {
    ::FreeLibrary(g_dwm_module);
    g_dwm_module = nullptr;
  }
}
