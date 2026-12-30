#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>
#include <dxgi.h>

#include <cstdint>
#include <cwctype>
#include <memory>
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
  if (::GetPropW(hwnd, GetSingleInstanceWindowProp().c_str()) != nullptr) {
    *reinterpret_cast<HWND*>(lparam) = hwnd;
    return FALSE;
  }
  return TRUE;
}

void ActivateExistingBistreWindow() {
  HWND existing = nullptr;
  ::EnumWindows(FindExistingBistreWindowProc,
                reinterpret_cast<LPARAM>(&existing));
  if (existing == nullptr && GetSingleInstanceScopeSuffix().empty()) {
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

// Per-data_dir single-instance mutex name so isolated BISTRE_DATA_DIR runs never collide.
std::wstring ResolveSingleInstanceMutexName() {
  return std::wstring(kSingleInstanceMutexName) +
         GetSingleInstanceScopeSuffix();
}

struct ScopedDxgiModule {
  HMODULE handle = nullptr;
  explicit ScopedDxgiModule(HMODULE h) : handle(h) {}
  ~ScopedDxgiModule() {
    if (handle != nullptr) {
      ::FreeLibrary(handle);
    }
  }
  ScopedDxgiModule(const ScopedDxgiModule&) = delete;
  ScopedDxgiModule& operator=(const ScopedDxgiModule&) = delete;
};

template <typename T>
struct ScopedComPtr {
  T* ptr = nullptr;
  ScopedComPtr() = default;
  ~ScopedComPtr() {
    if (ptr != nullptr) {
      ptr->Release();
    }
  }
  ScopedComPtr(const ScopedComPtr&) = delete;
  ScopedComPtr& operator=(const ScopedComPtr&) = delete;
};

std::wstring NormalizeEnvToken(const std::wstring& value) {
  std::wstring lower;
  lower.reserve(value.size());
  for (wchar_t ch : value) {
    if (!std::iswspace(ch)) {
      lower.push_back(static_cast<wchar_t>(std::towlower(ch)));
    }
  }
  return lower;
}

bool IsEnvTruthy(const std::wstring& value) {
  const std::wstring lower = NormalizeEnvToken(value);
  return lower == L"1" || lower == L"true" || lower == L"on" || lower == L"yes";
}

bool IsEnvFalsy(const std::wstring& value) {
  const std::wstring lower = NormalizeEnvToken(value);
  return lower == L"0" || lower == L"false" || lower == L"off" || lower == L"no";
}

bool IsSoftwareAnglePlatform(const std::wstring& value) {
  const std::wstring lower = NormalizeEnvToken(value);
  return lower == L"warp" || lower == L"swiftshader";
}

bool IsLowMemoryHost() {
  constexpr DWORDLONG kLowMemoryThresholdBytes =
      4ULL * 1024ULL * 1024ULL * 1024ULL;
  MEMORYSTATUSEX status{};
  status.dwLength = sizeof(status);
  if (!::GlobalMemoryStatusEx(&status)) {
    return false;
  }
  return status.ullTotalPhys > 0 &&
         status.ullTotalPhys < kLowMemoryThresholdBytes;
}

// Returns true when DXGI enumerates at least one local non-software hardware GPU adapter.
// Headless Windows runners and VMs without GPU passthrough expose only Microsoft Basic
// Render Driver (D3D11 WARP) or remote adapters, where Impeller's shader bank JIT-compiles
// in-process and allocates CPU-side MSAA render targets in private committed memory.
bool HasHardwareDxgiAdapter() {
  ScopedDxgiModule dxgi(::LoadLibraryExW(
      L"dxgi.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32));
  if (dxgi.handle == nullptr) {
    return false;
  }
  using CreateDXGIFactory1Fn = HRESULT(WINAPI*)(REFIID, void**);
  const auto create_factory = reinterpret_cast<CreateDXGIFactory1Fn>(
      ::GetProcAddress(dxgi.handle, "CreateDXGIFactory1"));
  if (create_factory == nullptr) {
    return false;
  }
  ScopedComPtr<IDXGIFactory1> factory;
  if (FAILED(create_factory(__uuidof(IDXGIFactory1),
                            reinterpret_cast<void**>(&factory.ptr))) ||
      factory.ptr == nullptr) {
    return false;
  }
  for (UINT i = 0; i < 64; ++i) {
    ScopedComPtr<IDXGIAdapter1> adapter;
    const HRESULT hr = factory.ptr->EnumAdapters1(i, &adapter.ptr);
    if (hr == DXGI_ERROR_NOT_FOUND || FAILED(hr) || adapter.ptr == nullptr) {
      break;
    }
    DXGI_ADAPTER_DESC1 desc{};
    if (FAILED(adapter.ptr->GetDesc1(&desc))) {
      continue;
    }
    const bool is_software = (desc.Flags & DXGI_ADAPTER_FLAG_SOFTWARE) != 0;
    const bool is_remote = (desc.Flags & DXGI_ADAPTER_FLAG_REMOTE) != 0;
    const bool is_basic_render =
        (desc.VendorId == 0x1414U && desc.DeviceId == 0x008CU);
    if (!is_software && !is_remote && !is_basic_render) {
      return true;
    }
  }
  return false;
}

void ConfigureWindowsRenderer(flutter::DartProject& project) {
  // Default to Flutter's production Windows backend (`ImpellerSwitch::Default`, Impeller on
  // Flutter 3.47+) when a hardware DXGI GPU is present, and fall back to Skia on software-only
  // WARP hosts (headless CI runners, VMs without GPU passthrough, or explicit software ANGLE).
  // `BISTRE_IMPELLER=on|off` always overrides auto-detection alongside `BISTRE_UI_THREAD`,
  // `BISTRE_GPU_PREF`, and `BISTRE_ANGLE_PLATFORM`.
  const std::wstring angle = ReadEnvVar(L"BISTRE_ANGLE_PLATFORM");
  if (!angle.empty()) {
    ::SetEnvironmentVariableW(L"ANGLE_DEFAULT_PLATFORM", angle.c_str());
  }
  const std::wstring effective_angle =
      !angle.empty() ? angle : ReadEnvVar(L"ANGLE_DEFAULT_PLATFORM");

  const std::wstring impeller = ReadEnvVar(L"BISTRE_IMPELLER");
  if (IsEnvTruthy(impeller)) {
    project.set_impeller_switch(flutter::ImpellerSwitch::Enabled);
  } else if (IsEnvFalsy(impeller) || IsSoftwareAnglePlatform(effective_angle)) {
    project.set_impeller_switch(flutter::ImpellerSwitch::Disabled);
  } else if (HasHardwareDxgiAdapter()) {
    project.set_impeller_switch(flutter::ImpellerSwitch::Default);
  } else {
    project.set_impeller_switch(flutter::ImpellerSwitch::Disabled);
  }

  const std::wstring ui_thread = NormalizeEnvToken(ReadEnvVar(L"BISTRE_UI_THREAD"));
  if (ui_thread == L"separate") {
    project.set_ui_thread_policy(flutter::UIThreadPolicy::RunOnSeparateThread);
  } else if (ui_thread == L"merged") {
    project.set_ui_thread_policy(flutter::UIThreadPolicy::RunOnPlatformThread);
  } else {
    project.set_ui_thread_policy(flutter::UIThreadPolicy::Default);
  }

  const std::wstring gpu = NormalizeEnvToken(ReadEnvVar(L"BISTRE_GPU_PREF"));
  if (gpu == L"high") {
    project.set_gpu_preference(flutter::GpuPreference::HighPerformancePreference);
  } else if (gpu == L"low") {
    project.set_gpu_preference(flutter::GpuPreference::LowPowerPreference);
  } else if (gpu.empty() && IsLowMemoryHost()) {
    // On < 4 GiB laptops, prefer the integrated GPU over waking a discrete GPU.
    project.set_gpu_preference(flutter::GpuPreference::LowPowerPreference);
  } else {
    project.set_gpu_preference(flutter::GpuPreference::NoPreference);
  }
}

bool IsSelfTestMode(const std::vector<std::string>& args) {
  for (const std::string& arg : args) {
    if (arg == "--self-test") {
      return true;
    }
  }
  return IsEnvTruthy(ReadEnvVar(L"BISTRE_SELF_TEST"));
}

std::wstring ReadEnvVarLong(const wchar_t* name) {
  const DWORD needed = ::GetEnvironmentVariableW(name, nullptr, 0);
  if (needed == 0) {
    return L"";
  }
  std::wstring value(needed, L'\0');
  const DWORD written = ::GetEnvironmentVariableW(name, &value[0], needed);
  if (written == 0 || written >= needed) {
    return L"";
  }
  value.resize(written);
  return value;
}

std::wstring TrimWide(std::wstring value) {
  size_t start = 0;
  while (start < value.size() && std::iswspace(value[start])) {
    ++start;
  }
  size_t end = value.size();
  while (end > start && std::iswspace(value[end - 1])) {
    --end;
  }
  return value.substr(start, end - start);
}

#ifdef _DEBUG
bool FileExistsW(const std::wstring& path) {
  const DWORD attrs = ::GetFileAttributesW(path.c_str());
  return attrs != INVALID_FILE_ATTRIBUTES &&
         (attrs & FILE_ATTRIBUTE_DIRECTORY) == 0;
}
#endif

std::wstring ResolveExeDirW() {
  std::wstring buf(MAX_PATH, L'\0');
  for (;;) {
    const DWORD len = ::GetModuleFileNameW(
        nullptr, &buf[0], static_cast<DWORD>(buf.size()));
    if (len == 0) {
      return L"";
    }
    if (len < buf.size()) {
      buf.resize(len);
      break;
    }
    if (buf.size() >= 32768) {
      return L"";
    }
    buf.resize(buf.size() * 2);
  }
  const size_t sep = buf.find_last_of(L"\\/");
  return sep == std::wstring::npos ? L"" : buf.substr(0, sep);
}

#ifdef _DEBUG
std::wstring FindRepoRootW(std::wstring dir) {
  for (int depth = 0; depth < 12 && !dir.empty(); ++depth) {
    if (FileExistsW(dir + L"\\AGENTS.md") &&
        FileExistsW(dir + L"\\Cargo.toml")) {
      return dir;
    }
    const size_t sep = dir.find_last_of(L"\\/");
    if (sep == std::wstring::npos || sep <= 2) {
      break;
    }
    dir.resize(sep);
  }
  return L"";
}
#endif

// Mirrors Dart `resolveBistreDataDir` (`bistre_app_bootstrap.dart`) so native
// prewarm targets the exact same data directory and daemon pipe.
std::string ResolveBistreDataDirNative() {
  const std::wstring env_override = TrimWide(ReadEnvVarLong(L"BISTRE_DATA_DIR"));
  if (!env_override.empty()) {
    return WideToUtf8(env_override);
  }
#ifdef _DEBUG
  const DWORD cwd_len = ::GetCurrentDirectoryW(0, nullptr);
  if (cwd_len > 0) {
    std::wstring cwd(cwd_len, L'\0');
    const DWORD written = ::GetCurrentDirectoryW(cwd_len, &cwd[0]);
    if (written > 0 && written < cwd_len) {
      cwd.resize(written);
      const std::wstring from_cwd = FindRepoRootW(cwd);
      if (!from_cwd.empty()) {
        return WideToUtf8(from_cwd + L"/.bistre-dev");
      }
    }
  }
  const std::wstring exe_dir = ResolveExeDirW();
  if (!exe_dir.empty()) {
    const std::wstring from_exe = FindRepoRootW(exe_dir);
    if (!from_exe.empty()) {
      return WideToUtf8(from_exe + L"/.bistre-dev");
    }
  }
#endif
  const std::wstring local_app_data =
      TrimWide(ReadEnvVarLong(L"LOCALAPPDATA"));
  if (!local_app_data.empty()) {
#ifdef _DEBUG
    return WideToUtf8(local_app_data + L"\\Bistre-Dev");
#else
    return WideToUtf8(local_app_data + L"\\Bistre");
#endif
  }
  wchar_t tmp_buf[MAX_PATH + 1] = {};
  const DWORD tmp_len = ::GetTempPathW(MAX_PATH + 1, tmp_buf);
  std::wstring base =
      tmp_len > 0 ? std::wstring(tmp_buf, tmp_len) : std::wstring(L".");
  while (base.size() > 3 && (base.back() == L'\\' || base.back() == L'/')) {
    base.pop_back();
  }
#ifdef _DEBUG
  return WideToUtf8(base + L"/bistre-dev");
#else
  return WideToUtf8(base + L"/bistre");
#endif
}

DWORD WINAPI PrewarmFfiThreadProc(LPVOID param) {
  std::unique_ptr<std::string> data_dir(static_cast<std::string*>(param));
  if (!data_dir || data_dir->empty()) {
    return 0;
  }

  constexpr size_t kDefaultBootNodeWindowLimit = 24;
  HMODULE handle = nullptr;
  const std::wstring env_lib = TrimWide(ReadEnvVarLong(L"BISTRE_FFI_LIB"));
  if (!env_lib.empty()) {
    handle = ::LoadLibraryW(env_lib.c_str());
  }
  if (handle == nullptr) {
    const std::wstring exe_dir = ResolveExeDirW();
    if (!exe_dir.empty()) {
      const std::wstring primary = exe_dir + L"\\bistre_ffi.dll";
      handle = ::LoadLibraryW(primary.c_str());
      if (handle == nullptr) {
        const std::wstring secondary = exe_dir + L"\\lib\\bistre_ffi.dll";
        handle = ::LoadLibraryW(secondary.c_str());
      }
    }
  }
  if (handle == nullptr) {
    return 0;
  }

  using PrewarmFn = int32_t (*)(const uint8_t*, size_t, size_t);
  const auto prewarm = reinterpret_cast<PrewarmFn>(
      ::GetProcAddress(handle, "bistre_prewarm_boot_snapshot"));
  if (prewarm != nullptr) {
    prewarm(reinterpret_cast<const uint8_t*>(data_dir->data()),
            data_dir->size(), kDefaultBootNodeWindowLimit);
  }
  // Keep `handle` loaded so Dart `DynamicLibrary.open` hits the mapped DLL.
  return 0;
}

void StartNativeFfiPrewarm() {
  std::string data_dir = ResolveBistreDataDirNative();
  if (data_dir.empty()) {
    return;
  }
  auto* owned = new std::string(std::move(data_dir));
  HANDLE thread = ::CreateThread(nullptr, 0, PrewarmFfiThreadProc, owned, 0,
                                 nullptr);
  if (thread != nullptr) {
    ::CloseHandle(thread);
  } else {
    delete owned;
  }
}

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Restrict runtime DLL searches to the application directory and System32.
  ::SetDefaultDllDirectories(LOAD_LIBRARY_SEARCH_DEFAULT_DIRS);

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();
  const bool self_test_mode = IsSelfTestMode(command_line_arguments);

  // Enforce one GUI instance per data_dir before spinning up a Flutter engine.
  ScopedWinHandle instance_mutex(nullptr);
  if (!self_test_mode) {
    const std::wstring mutex_name = ResolveSingleInstanceMutexName();
    HANDLE raw_mutex =
        ::CreateMutexW(nullptr, FALSE, mutex_name.c_str());
    const DWORD mutex_error = ::GetLastError();
    instance_mutex.handle = raw_mutex;
    if ((raw_mutex != nullptr && mutex_error == ERROR_ALREADY_EXISTS) ||
        (raw_mutex == nullptr && mutex_error == ERROR_ACCESS_DENIED)) {
      ActivateExistingBistreWindow();
      return EXIT_SUCCESS;
    }
    StartNativeFfiPrewarm();
  }

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  const std::wstring vsync_fix = NormalizeEnvToken(ReadEnvVar(L"BISTRE_WIN_VSYNC"));
  if (vsync_fix == L"off" || (self_test_mode && vsync_fix.empty())) {
    InstallWinVsyncFix(WinVsyncFixMode::kDisabled);
  } else if (vsync_fix == L"stable") {
    InstallWinVsyncFix(WinVsyncFixMode::kStableRateOnly);
  } else {
    InstallWinVsyncFix(WinVsyncFixMode::kStableRateAndSwapSync);
  }

  flutter::DartProject project(L"data");
  ConfigureWindowsRenderer(project);

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project, self_test_mode);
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
