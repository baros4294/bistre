#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include <cstdint>
#include <cwctype>
#include <string>
#include <vector>

#include "flutter_window.h"
#include "utils.h"
#include "win_vsync_fix.h"

namespace {

constexpr wchar_t kSingleInstanceMutexName[] =
    L"Local\\Bistre_SingleInstance_Gui_Mutex";
constexpr wchar_t kFlutterWindowClassName[] = L"FLUTTER_RUNNER_WIN32_WINDOW";

struct ScopedWinHandle {
  HANDLE handle = nullptr;
  explicit ScopedWinHandle(HANDLE h) : handle(h) {}
  ~ScopedWinHandle() {
    if (handle != nullptr) {
      ::CloseHandle(handle);
    }
  }
  ScopedWinHandle(const ScopedWinHandle&) = delete;
  ScopedWinHandle& operator=(const ScopedWinHandle&) = delete;
};

BOOL CALLBACK FindExistingBistreWindowProc(HWND hwnd, LPARAM lparam) {
  if (::GetPropW(hwnd, kSingleInstanceWindowProp) != nullptr) {
    *reinterpret_cast<HWND*>(lparam) = hwnd;
    return FALSE;
  }
  return TRUE;
}

void ActivateExistingBistreWindow() {
  HWND existing = nullptr;
  ::EnumWindows(FindExistingBistreWindowProc,
                reinterpret_cast<LPARAM>(&existing));
  if (existing == nullptr) {
    existing = ::FindWindowW(kFlutterWindowClassName, L"Bistre");
  }
  const UINT activate_msg = GetSingleInstanceActivateMessage();
  if (existing != nullptr) {
    DWORD pid = 0;
    ::GetWindowThreadProcessId(existing, &pid);
    if (pid != 0) {
      ::AllowSetForegroundWindow(pid);
    }
    if (activate_msg != 0) {
      DWORD_PTR ignored = 0;
      if (::SendMessageTimeoutW(existing, activate_msg, 0, 0,
                                SMTO_ABORTIFHUNG | SMTO_NORMAL, 2000,
                                &ignored) != 0) {
        return;
      }
    }
    ::ShowWindow(existing, ::IsIconic(existing) ? SW_RESTORE : SW_SHOW);
    ::SetForegroundWindow(existing);
    return;
  }
  if (activate_msg != 0) {
    ::AllowSetForegroundWindow(ASFW_ANY);
    ::PostMessageW(HWND_BROADCAST, activate_msg, 0, 0);
  }
}

std::wstring ReadEnvVar(const wchar_t* name) {
  wchar_t buf[64] = {};
  DWORD len = ::GetEnvironmentVariableW(name, buf, 64);
  if (len == 0 || len >= 64) {
    return L"";
  }
  return std::wstring(buf, len);
}

// Per-data_dir single-instance mutex name (A-159) so isolated BISTRE_DATA_DIR runs never collide.
std::wstring ResolveSingleInstanceMutexName() {
  const DWORD needed = ::GetEnvironmentVariableW(L"BISTRE_DATA_DIR", nullptr, 0);
  if (needed <= 1) {
    return kSingleInstanceMutexName;
  }
  std::vector<wchar_t> raw(needed, L'\0');
  const DWORD written = ::GetEnvironmentVariableW(L"BISTRE_DATA_DIR", raw.data(), needed);
  if (written == 0 || written >= needed) {
    return kSingleInstanceMutexName;
  }
  std::wstring norm(raw.data(), written);
  while (!norm.empty() && std::iswspace(norm.back())) norm.pop_back();
  size_t start = 0;
  while (start < norm.size() && std::iswspace(norm[start])) ++start;
  norm.erase(0, start);
  if (norm.empty()) {
    return kSingleInstanceMutexName;
  }
  for (wchar_t& ch : norm) {
    ch = (ch == L'/') ? L'\\' : static_cast<wchar_t>(std::towlower(ch));
  }
  while (norm.size() > 3 && norm.back() == L'\\') norm.pop_back();
  uint64_t hash = 14695981039346656037ULL;
  for (wchar_t ch : norm) {
    hash ^= static_cast<uint64_t>(ch);
    hash *= 1099511628211ULL;
  }
  constexpr wchar_t kHex[] = L"0123456789abcdef";
  std::wstring suffix(16, L'0');
  for (int i = 15; i >= 0; --i) {
    suffix[static_cast<size_t>(i)] = kHex[hash & 0xFU];
    hash >>= 4U;
  }
  return std::wstring(kSingleInstanceMutexName) + L"_" + suffix;
}

void ConfigureWindowsRenderer(flutter::DartProject& project) {
  // Default to Flutter's production Windows backend (`ImpellerSwitch::Default`, Impeller on
  // Flutter 3.47+): A/B profile runs on Flutter 3.50.1 measured 4-6x lower raster p50/p99
  // than Skia (`BISTRE_IMPELLER=off`, Spec 11 §5). `BISTRE_IMPELLER=on|off` remains for live
  // A/B profiling alongside `BISTRE_UI_THREAD`, `BISTRE_GPU_PREF`, and `BISTRE_ANGLE_PLATFORM`.
  const std::wstring angle = ReadEnvVar(L"BISTRE_ANGLE_PLATFORM");
  if (!angle.empty()) {
    ::SetEnvironmentVariableW(L"ANGLE_DEFAULT_PLATFORM", angle.c_str());
  }

  const std::wstring impeller = ReadEnvVar(L"BISTRE_IMPELLER");
  if (impeller == L"on" || impeller == L"true" || impeller == L"1") {
    project.set_impeller_switch(flutter::ImpellerSwitch::Enabled);
  } else if (impeller == L"off" || impeller == L"false" || impeller == L"0") {
    project.set_impeller_switch(flutter::ImpellerSwitch::Disabled);
  } else {
    project.set_impeller_switch(flutter::ImpellerSwitch::Default);
  }

  const std::wstring ui_thread = ReadEnvVar(L"BISTRE_UI_THREAD");
  if (ui_thread == L"separate") {
    project.set_ui_thread_policy(flutter::UIThreadPolicy::RunOnSeparateThread);
  } else if (ui_thread == L"merged") {
    project.set_ui_thread_policy(flutter::UIThreadPolicy::RunOnPlatformThread);
  } else {
    project.set_ui_thread_policy(flutter::UIThreadPolicy::Default);
  }

  const std::wstring gpu = ReadEnvVar(L"BISTRE_GPU_PREF");
  if (gpu == L"high") {
    project.set_gpu_preference(flutter::GpuPreference::HighPerformancePreference);
  } else if (gpu == L"low") {
    project.set_gpu_preference(flutter::GpuPreference::LowPowerPreference);
  } else {
    project.set_gpu_preference(flutter::GpuPreference::NoPreference);
  }
}

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Restrict runtime DLL searches to the application directory and System32 (A-105).
  ::SetDefaultDllDirectories(LOAD_LIBRARY_SEARCH_DEFAULT_DIRS);

  // Enforce one GUI instance per data_dir before spinning up a Flutter engine (A-159).
  const std::wstring mutex_name = ResolveSingleInstanceMutexName();
  HANDLE raw_mutex =
      ::CreateMutexW(nullptr, FALSE, mutex_name.c_str());
  const DWORD mutex_error = ::GetLastError();
  ScopedWinHandle instance_mutex(raw_mutex);
  if ((raw_mutex != nullptr && mutex_error == ERROR_ALREADY_EXISTS) ||
      (raw_mutex == nullptr && mutex_error == ERROR_ACCESS_DENIED)) {
    ActivateExistingBistreWindow();
    return EXIT_SUCCESS;
  }

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  const std::wstring vsync_fix = ReadEnvVar(L"BISTRE_WIN_VSYNC");
  if (vsync_fix == L"off") {
    InstallWinVsyncFix(WinVsyncFixMode::kDisabled);
  } else if (vsync_fix == L"stable") {
    InstallWinVsyncFix(WinVsyncFixMode::kStableRateOnly);
  } else {
    InstallWinVsyncFix(WinVsyncFixMode::kStableRateAndSwapSync);
  }

  flutter::DartProject project(L"data");
  ConfigureWindowsRenderer(project);

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(48, 40);
  Win32Window::Size size(1320, 820);
  if (!window.Create(L"Bistre", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ShutdownWinVsyncFix();
  ::CoUninitialize();
  return EXIT_SUCCESS;
}
