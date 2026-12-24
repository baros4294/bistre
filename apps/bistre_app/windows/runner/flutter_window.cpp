#include "flutter_window.h"

#include <commctrl.h>
#include <shellapi.h>
#include <windows.h>

#pragma comment(lib, "comctl32.lib")

#include <algorithm>
#include <cstring>
#include <cwctype>
#include <optional>
#include <string>
#include <vector>

#include "computer_use.h"
#include "flutter/generated_plugin_registrant.h"
#include "host_clipboard.h"
#include "host_dialogs.h"
#include "host_drop.h"
#include "host_hotkey.h"
#include "host_media.h"
#include "host_speech.h"
#include "resource.h"
#include "utils.h"
#include "win_vsync_fix.h"

namespace {

constexpr UINT kTrayCallbackMsg = WM_APP + 42;
constexpr UINT kMicChunkMsg = WM_APP + 43;
constexpr UINT kSpeechEventMsg = WM_APP + 44;
constexpr UINT kDictationDoneMsg = WM_APP + 45;
constexpr UINT kAudioPlayDoneMsg = WM_APP + 46;
constexpr UINT kTrayMenuOpen = 1;
constexpr UINT kTrayMenuQuit = 2;
constexpr UINT kTrayMenuQuickAsk = 3;

constexpr UINT kTrayIconId = 1001;
constexpr UINT_PTR kChildPasteSubclassId = 4201;
constexpr DWORD kMaxExtendedPathChars = 32768;

std::wstring GetCurrentExecutablePath() {
  std::vector<wchar_t> buf(260);
  while (buf.size() <= kMaxExtendedPathChars) {
    const DWORD cap = static_cast<DWORD>(buf.size());
    const DWORD len = GetModuleFileNameW(nullptr, buf.data(), cap);
    if (len == 0) {
      return L"";
    }
    if (len < cap) {
      return std::wstring(buf.data(), len);
    }
    if (buf.size() >= kMaxExtendedPathChars) {
      return L"";
    }
    const size_t next_size = (std::min)(
        buf.size() * 2, static_cast<size_t>(kMaxExtendedPathChars));
    buf.resize(next_size);
  }
  return L"";
}

bool SetWindowsAutoStartEntry(bool enable) {
  constexpr const wchar_t kAutoStartRegKey[] =
      L"Software\\Microsoft\\Windows\\CurrentVersion\\Run";
  constexpr const wchar_t kAutoStartValueName[] = L"Bistre";
  HKEY hkey = nullptr;
  if (RegOpenKeyExW(HKEY_CURRENT_USER, kAutoStartRegKey, 0, KEY_SET_VALUE,
                    &hkey) != ERROR_SUCCESS) {
    return false;
  }
  bool ok = false;
  if (enable) {
    const std::wstring exe_path = GetCurrentExecutablePath();
    if (!exe_path.empty()) {
      const std::wstring quoted = std::wstring(L"\"") + exe_path + L"\"";
      ok = RegSetValueExW(
               hkey, kAutoStartValueName, 0, REG_SZ,
               reinterpret_cast<const BYTE*>(quoted.c_str()),
               static_cast<DWORD>((quoted.size() + 1) * sizeof(wchar_t))) ==
           ERROR_SUCCESS;
    }
  } else {
    const LSTATUS st = RegDeleteValueW(hkey, kAutoStartValueName);
    ok = (st == ERROR_SUCCESS || st == ERROR_FILE_NOT_FOUND);
  }
  RegCloseKey(hkey);
  return ok;
}

COLORREF RgbIntToColorRef(int64_t rgb) {
  BYTE r = static_cast<BYTE>((rgb >> 16) & 0xFF);
  BYTE g = static_cast<BYTE>((rgb >> 8) & 0xFF);
  BYTE b = static_cast<BYTE>(rgb & 0xFF);
  return RGB(r, g, b);
}

std::string GetStringArg(const flutter::EncodableMap& args, const char* key,
                         const std::string& fallback = "") {
  auto it = args.find(flutter::EncodableValue(key));
  if (it != args.end()) {
    if (const auto* s = std::get_if<std::string>(&it->second)) return *s;
  }
  return fallback;
}

int64_t GetIntArg(const flutter::EncodableMap& args, const char* key, int64_t fallback = 0) {
  auto it = args.find(flutter::EncodableValue(key));
  if (it != args.end()) {
    if (const auto* v32 = std::get_if<int32_t>(&it->second)) return *v32;
    if (const auto* v64 = std::get_if<int64_t>(&it->second)) return *v64;
  }
  return fallback;
}

bool GetBoolArg(const flutter::EncodableMap& args, const char* key, bool fallback = false) {
  auto it = args.find(flutter::EncodableValue(key));
  if (it != args.end()) {
    if (const auto* b = std::get_if<bool>(&it->second)) return *b;
  }
  return fallback;
}

}  // namespace

const std::wstring& GetSingleInstanceScopeSuffix() noexcept {
  static const std::wstring suffix = []() -> std::wstring {
    const DWORD needed =
        ::GetEnvironmentVariableW(L"BISTRE_DATA_DIR", nullptr, 0);
    if (needed <= 1) return L"";
    std::vector<wchar_t> raw(needed, L'\0');
    const DWORD written =
        ::GetEnvironmentVariableW(L"BISTRE_DATA_DIR", raw.data(), needed);
    if (written == 0 || written >= needed) return L"";
    std::wstring norm(raw.data(), written);
    while (!norm.empty() && std::iswspace(norm.back())) norm.pop_back();
    size_t start = 0;
    while (start < norm.size() && std::iswspace(norm[start])) ++start;
    norm.erase(0, start);
    if (norm.empty()) return L"";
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
    std::wstring hex(16, L'0');
    for (int i = 15; i >= 0; --i) {
      hex[static_cast<size_t>(i)] = kHex[hash & 0xFU];
      hash >>= 4U;
    }
    return L"_" + hex;
  }();
  return suffix;
}

const std::wstring& GetSingleInstanceWindowProp() noexcept {
  static const std::wstring prop =
      L"Bistre_SingleInstance_Window" + GetSingleInstanceScopeSuffix();
  return prop;
}

UINT GetSingleInstanceActivateMessage() noexcept {
  static const UINT msg = RegisterWindowMessageW(
      (L"Bistre_ActivateExistingWindow" + GetSingleInstanceScopeSuffix())
          .c_str());
  return msg;
}

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

LRESULT CALLBACK FlutterWindow::ChildPasteSubclassProc(HWND hwnd,
                                                       UINT message,
                                                       WPARAM wparam,
                                                       LPARAM lparam,
                                                       UINT_PTR /*subclass_id*/,
                                                       DWORD_PTR ref_data) noexcept {
  auto* self = reinterpret_cast<FlutterWindow*>(ref_data);
  if (self != nullptr && self->host_channel_) {
    if (message == WM_PASTE) {
      self->host_channel_->InvokeMethod("onHostPaste", nullptr);
      return 0;
    }
    const UINT scan_code = static_cast<UINT>((lparam >> 16) & 0xFF);
    if (message == WM_KEYDOWN && wparam == 'V' && scan_code == 0 &&
        (GetKeyState(VK_CONTROL) & 0x8000) != 0 &&
        (GetKeyState(VK_MENU) & 0x8000) == 0) {
      self->swallow_synth_v_keyup_ = true;
      self->host_channel_->InvokeMethod("onHostPaste", nullptr);
      return 0;
    }
    if (message == WM_KEYUP && wparam == 'V' && scan_code == 0 &&
        self->swallow_synth_v_keyup_) {
      self->swallow_synth_v_keyup_ = false;
      return 0;
    }
  }
  return DefSubclassProc(hwnd, message, wparam, lparam);
}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  RegisterDesktopHostChannel();
  taskbar_created_msg_ = RegisterWindowMessageW(L"TaskbarCreated");
  activate_instance_msg_ = GetSingleInstanceActivateMessage();
  if (HWND hwnd = GetHandle(); hwnd != nullptr) {
    SetPropW(hwnd, GetSingleInstanceWindowProp().c_str(),
             reinterpret_cast<HANDLE>(1));
  }
  speech_ = std::make_unique<HostSpeech>(GetHandle(), kSpeechEventMsg,
                                         kDictationDoneMsg);
  audio_ = std::make_unique<HostAudio>(
      GetHandle(), kAudioPlayDoneMsg,
      [this](std::vector<uint8_t> chunk) {
        if (chunk.empty()) return;
        {
          std::lock_guard<std::mutex> lock(mic_mutex_);
          if (mic_queue_.size() < 16) {
            mic_queue_.push_back(std::move(chunk));
          }
        }
        HWND hwnd = GetHandle();
        if (hwnd != nullptr) {
          PostMessageW(hwnd, kMicChunkMsg, 0, 0);
        }
      });
  // A file that started but cannot be decoded tells the app, which opens it elsewhere.
  media_ = std::make_unique<HostMedia>([this]() {
    if (host_channel_) host_channel_->InvokeMethod("onMediaPlaybackFailed", nullptr);
  });
  SetChildContent(flutter_controller_->view()->GetNativeWindow());
  // Files dragged onto the window reach the composer as attachments.
  const HWND view = flutter_controller_->view()->GetNativeWindow();
  if (SetWindowSubclass(view, ChildPasteSubclassProc, kChildPasteSubclassId,
                        reinterpret_cast<DWORD_PTR>(this))) {
    paste_subclass_hwnd_ = view;
  }
  if (RegisterFileDrop(view, [this](std::vector<std::string> paths) {
        if (!host_channel_) return;
        flutter::EncodableList list;
        for (auto& path : paths) list.emplace_back(std::move(path));
        host_channel_->InvokeMethod(
            "onFilesDropped", std::make_unique<flutter::EncodableValue>(std::move(list)));
      })) {
    file_drop_hwnd_ = view;
  }

  flutter_controller_->engine()->SetNextFrameCallback([this]() {
    has_shown_ = true;
    this->ShowWithCmd(pending_maximized_ ? SW_SHOWMAXIMIZED : SW_SHOWNORMAL);
    if (flutter_controller_) {
      // Trigger an explicit present AFTER the HWND becomes visible so Windows 11
      // DWM + ANGLE D3D11 never stalls on a hidden first-frame swapchain.
      flutter_controller_->ForceRedraw();
    }
  });
  flutter_controller_->ForceRedraw();
  return true;
}

void FlutterWindow::OnDestroy() {
  shutting_down_ = true;
  if (HWND hwnd = GetHandle(); hwnd != nullptr) {
    RemovePropW(hwnd, GetSingleInstanceWindowProp().c_str());
  }
  StopMicCapture();
  StopPlayback();
  StopSpeaking();
  StopDictation();
  audio_.reset();
  speech_.reset();
  media_.reset();
  SetQuickEntryHotkey(GetHandle(), "");
  if (quick_ask_window_) {
    quick_ask_window_->PrepareShutdown();
    quick_ask_window_->Destroy();
    quick_ask_window_.reset();
  }
  EnsureTrayIcon(false);
  if (paste_subclass_hwnd_ != nullptr) {
    RemoveWindowSubclass(paste_subclass_hwnd_, ChildPasteSubclassProc, kChildPasteSubclassId);
    paste_subclass_hwnd_ = nullptr;
  }
  if (file_drop_hwnd_ != nullptr) {
    RevokeFileDrop(file_drop_hwnd_);
    file_drop_hwnd_ = nullptr;
  }
  host_channel_.reset();
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }
  Win32Window::OnDestroy();
}

void FlutterWindow::EnsureTrayIcon(bool enable) {
  HWND hwnd = GetHandle();
  if (hwnd == nullptr) return;
  if (enable) tray_for_balloon_only_ = false;
  if (enable && !tray_icon_added_) {
    NOTIFYICONDATAW nid{};
    nid.cbSize = sizeof(nid);
    nid.hWnd = hwnd;
    nid.uID = kTrayIconId;
    nid.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
    nid.uCallbackMessage = kTrayCallbackMsg;
    nid.hIcon = LoadIcon(GetModuleHandle(nullptr), MAKEINTRESOURCE(IDI_APP_ICON));
    wcsncpy_s(nid.szTip, L"Bistre", _TRUNCATE);
    if (Shell_NotifyIconW(NIM_ADD, &nid)) tray_icon_added_ = true;
  } else if (!enable && tray_icon_added_) {
    NOTIFYICONDATAW nid{};
    nid.cbSize = sizeof(nid);
    nid.hWnd = hwnd;
    nid.uID = kTrayIconId;
    Shell_NotifyIconW(NIM_DELETE, &nid);
    tray_icon_added_ = false;
  }
}

void FlutterWindow::ShowTrayBalloon(const std::wstring& title,
                                    const std::wstring& body,
                                    bool play_sound,
                                    bool critical) {
  HWND hwnd = GetHandle();
  if (hwnd == nullptr) return;
  const bool was_added = tray_icon_added_;
  EnsureTrayIcon(true);
  if (!tray_icon_added_) return;
  NOTIFYICONDATAW nid{};
  nid.cbSize = sizeof(nid);
  nid.hWnd = hwnd;
  nid.uID = kTrayIconId;
  nid.uFlags = NIF_INFO;
  nid.dwInfoFlags = play_sound ? NIIF_INFO : (NIIF_INFO | NIIF_NOSOUND);
  wcsncpy_s(nid.szInfoTitle, title.c_str(), _TRUNCATE);
  wcsncpy_s(nid.szInfo, body.c_str(), _TRUNCATE);
  Shell_NotifyIconW(NIM_MODIFY, &nid);
  // With the tray off, the icon stays only while the balloon shows.
  if (!was_added && !tray_enabled_) tray_for_balloon_only_ = true;
  if (critical) {
    FLASHWINFO fwi{};
    fwi.cbSize = sizeof(fwi);
    fwi.hwnd = hwnd;
    fwi.dwFlags = FLASHW_TRAY | FLASHW_TIMERNOFG;
    fwi.uCount = 0;
    fwi.dwTimeout = 0;
    FlashWindowEx(&fwi);
  }
}

bool FlutterWindow::QueueWav(
    const std::vector<uint8_t>& wav,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> wait_result) {
  auto fail = [&]() {
    if (wait_result) {
      wait_result->Success(flutter::EncodableValue(false));
      wait_result.reset();
    }
    return false;
  };
  if (!audio_ || shutting_down_ || wav.empty()) {
    return fail();
  }
  uint32_t completion_id = 0;
  if (wait_result) {
    completion_id = ++next_play_completion_id_;
    if (completion_id == 0) {
      completion_id = ++next_play_completion_id_;
    }
    pending_play_results_[completion_id] = std::move(wait_result);
  }
  if (!audio_->QueueWav(wav, completion_id)) {
    if (completion_id != 0) {
      auto it = pending_play_results_.find(completion_id);
      if (it != pending_play_results_.end()) {
        auto cb = std::move(it->second);
        pending_play_results_.erase(it);
        if (cb) cb->Success(flutter::EncodableValue(false));
      }
    }
    return false;
  }
  return true;
}

void FlutterWindow::FinishPlayChunk(WPARAM completion_id, bool ok) {
  const uint32_t id = static_cast<uint32_t>(completion_id);
  auto it = pending_play_results_.find(id);
  if (it == pending_play_results_.end()) {
    return;
  }
  auto cb = std::move(it->second);
  pending_play_results_.erase(it);
  if (cb) {
    cb->Success(flutter::EncodableValue(ok));
  }
}

void FlutterWindow::SpeakText(
    const std::wstring& text,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  StopSpeaking();
  if (text.empty()) {
    result->Success(flutter::EncodableValue(true));
    return;
  }
  if (!speech_ || shutting_down_) {
    result->Success(flutter::EncodableValue(false));
    return;
  }
  const uint32_t gen = speech_->Speak(text);
  if (gen == 0) {
    result->Success(flutter::EncodableValue(false));
    return;
  }
  active_speech_generation_ = gen;
  pending_speech_ = std::move(result);
}

void FlutterWindow::StopSpeaking() {
  active_speech_generation_ = 0;
  if (speech_) {
    speech_->StopSpeaking();
  }
  if (pending_speech_) {
    pending_speech_->Success(flutter::EncodableValue(true));
    pending_speech_.reset();
  }
}

void FlutterWindow::FinishSpeaking(WPARAM generation, bool ok) {
  if (static_cast<uint32_t>(generation) != active_speech_generation_ ||
      !pending_speech_) {
    return;
  }
  active_speech_generation_ = 0;
  pending_speech_->Success(flutter::EncodableValue(ok));
  pending_speech_.reset();
}

void FlutterWindow::ShowTrayMenu() {
  HWND hwnd = GetHandle();
  HMENU menu = CreatePopupMenu();
  if (menu == nullptr) {
    return;
  }
  if (!tray_quick_ask_label_.empty()) {
    AppendMenuW(menu, MF_STRING, kTrayMenuQuickAsk,
                tray_quick_ask_label_.c_str());
  }
  AppendMenuW(menu, MF_STRING, kTrayMenuOpen, tray_open_label_.c_str());
  if (!tray_quit_label_.empty()) {
    AppendMenuW(menu, MF_STRING, kTrayMenuQuit, tray_quit_label_.c_str());
  }
  POINT at{};
  GetCursorPos(&at);
  // The menu closes when the user clicks elsewhere only if the window is foreground.
  SetForegroundWindow(hwnd);
  const UINT chosen = static_cast<UINT>(TrackPopupMenu(
      menu, TPM_RETURNCMD | TPM_NONOTIFY | TPM_RIGHTBUTTON, at.x, at.y, 0, hwnd, nullptr));
  DestroyMenu(menu);
  if (chosen == kTrayMenuQuickAsk) {
    ShowQuickAskWindow();
  } else if (chosen == kTrayMenuOpen) {
    RestoreFromTray();
  } else if (chosen == kTrayMenuQuit) {
    quitting_ = true;
    PostMessageW(hwnd, WM_CLOSE, 0, 0);
  }
}

void FlutterWindow::ShowQuickAskWindow() {
  if (shutting_down_) return;
  if (!quick_ask_window_) {
    quick_ask_window_ = std::make_unique<QuickAskWindow>(
        project_,
        [this](const std::string& thread_id) { OpenFromQuickAsk(thread_id); });
    Win32Window::Point origin(120, 100);
    Win32Window::Size size(460, 540);
    if (!quick_ask_window_->Create(L"Quick Ask - Bistre", origin, size)) {
      quick_ask_window_.reset();
      return;
    }
    quick_ask_window_->SetQuitOnClose(false);
  }
  quick_ask_window_->ShowOverlay();
}

void FlutterWindow::OpenFromQuickAsk(const std::string& thread_id) {
  RestoreFromTray();
  if (host_channel_) {
    flutter::EncodableMap payload;
    payload[flutter::EncodableValue("threadId")] =
        flutter::EncodableValue(thread_id);
    host_channel_->InvokeMethod(
        "onOpenThreadFromQuickAsk",
        std::make_unique<flutter::EncodableValue>(std::move(payload)));
  }
}

void FlutterWindow::RestoreFromTray() {
  HWND hwnd = GetHandle();
  if (hwnd == nullptr) return;
  if (!IsWindowVisible(hwnd)) {
    if (has_tray_placement_) {
      WINDOWPLACEMENT wp = tray_placement_;
      wp.length = sizeof(WINDOWPLACEMENT);
      wp.showCmd = tray_hidden_maximized_ ? SW_SHOWMAXIMIZED : SW_SHOWNORMAL;
      SetWindowPlacement(hwnd, &wp);
      ShowWindow(hwnd, static_cast<int>(wp.showCmd));
    } else {
      const int cmd = (pending_maximized_ || IsZoomed(hwnd))
                          ? SW_SHOWMAXIMIZED
                          : (IsIconic(hwnd) ? SW_RESTORE : SW_SHOW);
      ShowWindow(hwnd, cmd);
    }
  } else if (IsIconic(hwnd)) {
    ShowWindow(hwnd, SW_RESTORE);
  } else {
    ShowWindow(hwnd, SW_SHOW);
  }
  SetForegroundWindow(hwnd);
  BringWindowToTop(hwnd);
  UpdateWindow(hwnd);
  if (flutter_controller_) flutter_controller_->ForceRedraw();
}

void FlutterWindow::StartDictation(
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  if (!speech_ || shutting_down_) {
    result->Success(flutter::EncodableValue(
        "__bistre_status:mic_unavailable:speech_uninitialized"));
    return;
  }
  if (pending_dictation_) {
    result->Success(flutter::EncodableValue(
        "__bistre_status:mic_unavailable:dictation_already_pending"));
    return;
  }
  if (speech_->IsDictationBusy()) {
    // Allow a previous SAPI teardown to finish briefly before falling back.
    speech_->StopDictationAndWait(300);
    if (speech_->IsDictationBusy()) {
      result->Success(flutter::EncodableValue(
          "__bistre_status:mic_unavailable:dictation_busy"));
      return;
    }
  }
  uint32_t gen = 0;
  const auto status = speech_->StartDictation(&gen);
  if (status != bistre_audio::DictationStartStatus::kStarted) {
    result->Success(flutter::EncodableValue(
        status == bistre_audio::DictationStartStatus::kBusy
            ? "__bistre_status:mic_unavailable:dictation_busy"
            : "__bistre_status:mic_unavailable:speech_shutdown"));
    return;
  }
  dictation_generation_ = gen;
  pending_dictation_ = std::move(result);
}

constexpr UINT_PTR kDictationFlushTimerId = 0x5B17;
constexpr UINT kDictationFlushTimeoutMs = 750;

void FlutterWindow::StopDictation() {
  if (speech_) {
    speech_->StopDictation();
  }
  if (!pending_dictation_) {
    dictation_generation_ = 0;
    return;
  }
  HWND hwnd = GetHandle();
  if (hwnd != nullptr && !shutting_down_) {
    SetTimer(hwnd, kDictationFlushTimerId, kDictationFlushTimeoutMs, nullptr);
    return;
  }
  CancelDictation();
}

void FlutterWindow::CancelDictation() {
  HWND hwnd = GetHandle();
  if (hwnd != nullptr) {
    KillTimer(hwnd, kDictationFlushTimerId);
  }
  dictation_generation_ = 0;
  if (speech_) {
    speech_->StopDictation();
  }
  if (pending_dictation_) {
    pending_dictation_->Success(
        flutter::EncodableValue("__bistre_status:cancelled"));
    pending_dictation_.reset();
  }
}

void FlutterWindow::FinishDictation(WPARAM generation, std::wstring* text) {
  std::unique_ptr<std::wstring> heard(text);
  if (static_cast<uint32_t>(generation) != dictation_generation_ ||
      !pending_dictation_) {
    return;
  }
  HWND hwnd = GetHandle();
  if (hwnd != nullptr) {
    KillTimer(hwnd, kDictationFlushTimerId);
  }
  dictation_generation_ = 0;
  if (heard && !heard->empty()) {
    pending_dictation_->Success(flutter::EncodableValue(WideToUtf8(*heard)));
  } else {
    pending_dictation_->Success(
        flutter::EncodableValue("__bistre_status:no_speech"));
  }
  pending_dictation_.reset();
}

void FlutterWindow::StopPlayback() {
  if (audio_) {
    audio_->StopPlayback();
  }
  auto pending = std::move(pending_play_results_);
  pending_play_results_.clear();
  for (auto& entry : pending) {
    if (entry.second) {
      entry.second->Success(flutter::EncodableValue(true));
    }
  }
}

void FlutterWindow::RegisterDesktopHostChannel() {
  host_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "bistre/desktop_host",
          &flutter::StandardMethodCodec::GetInstance());
  host_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        HandleDesktopHostCall(call, std::move(result));
      });
}

void FlutterWindow::HandleDesktopHostCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  const std::string& method = call.method_name();
  const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());

  if (method == "setWindowTheme" && args != nullptr) {
    bool is_dark = GetBoolArg(*args, "isDark", false);
    // Mirrors BistreThemeData.parchmentDay
    COLORREF caption = RgbIntToColorRef(GetIntArg(*args, "captionRgb", 0xF6EFE2));
    COLORREF text = RgbIntToColorRef(GetIntArg(*args, "textRgb", 0x24160E));
    COLORREF border = RgbIntToColorRef(GetIntArg(*args, "borderRgb", 0xD8C8B2));
    ApplyBistreTheme(is_dark, caption, text, border);
    result->Success(flutter::EncodableValue(true));
    return;
  }

  if (method == "pickLocalFile" && args != nullptr) {
    auto chosen = ShowOpenFileDialog(
        GetHandle(), Utf8ToWide(GetStringArg(*args, "title")),
        Utf8ToWide(GetStringArg(*args, "filterLabel")),
        Utf8ToWide(GetStringArg(*args, "filterSpec")));
    if (chosen.has_value()) {
      result->Success(flutter::EncodableValue(*chosen));
    } else {
      result->Success();
    }
    return;
  }

  if (method == "pickLocalFolder" && args != nullptr) {
    auto chosen = ShowPickFolderDialog(
        GetHandle(), Utf8ToWide(GetStringArg(*args, "title")));
    if (chosen.has_value()) {
      result->Success(flutter::EncodableValue(*chosen));
    } else {
      result->Success();
    }
    return;
  }

  if (method == "saveLocalFile" && args != nullptr) {
    auto chosen = ShowSaveFileDialog(
        GetHandle(), Utf8ToWide(GetStringArg(*args, "title")),
        Utf8ToWide(GetStringArg(*args, "defaultName")),
        Utf8ToWide(GetStringArg(*args, "filterLabel")),
        Utf8ToWide(GetStringArg(*args, "filterSpec")));
    if (chosen.has_value()) {
      result->Success(flutter::EncodableValue(*chosen));
    } else {
      result->Success();
    }
    return;
  }

  if (method == "openFolder" && args != nullptr) {
    std::wstring path = Utf8ToWide(GetStringArg(*args, "path"));
    // Only existing local directories: never executables, shortcuts, or UNC network shares
    // (probing a share sends SMB credentials and can leak the user's NTLM hash).
    const bool is_unc = path.size() > 1 && (path[0] == L'\\' || path[0] == L'/') &&
                        (path[1] == L'\\' || path[1] == L'/');
    const DWORD attrs =
        is_unc ? INVALID_FILE_ATTRIBUTES : GetFileAttributesW(path.c_str());
    if (!path.empty() && attrs != INVALID_FILE_ATTRIBUTES &&
        (attrs & FILE_ATTRIBUTE_DIRECTORY) != 0) {
      ShellExecuteW(GetHandle(), L"explore", path.c_str(), nullptr, nullptr,
                    SW_SHOWNORMAL);
    }
    result->Success(flutter::EncodableValue(true));
    return;
  }

  if (method == "clipboardAttachments") {
    // Copied files win over a picture: Explorer puts both on the clipboard for an image file.
    flutter::EncodableList files;
    for (auto& path : ClipboardFilePaths(GetHandle())) files.emplace_back(std::move(path));
    flutter::EncodableMap out;
    out[flutter::EncodableValue("png")] = flutter::EncodableValue(
        files.empty() ? ClipboardImagePngBase64(GetHandle()) : std::string());
    out[flutter::EncodableValue("files")] = flutter::EncodableValue(std::move(files));
    result->Success(flutter::EncodableValue(std::move(out)));
    return;
  }

  if (method == "copyPicture" && args != nullptr) {
    result->Success(flutter::EncodableValue(CopyPictureToClipboard(GetHandle(), *args)));
    return;
  }

  if (method == "openFile" && args != nullptr) {
    std::wstring path = Utf8ToWide(GetStringArg(*args, "path"));
    // An existing local file only, never a folder, UNC network share, or executable/script/shortcut.
    const bool is_unc = path.size() > 1 && (path[0] == L'\\' || path[0] == L'/') &&
                        (path[1] == L'\\' || path[1] == L'/');
    const bool blocked = is_unc || IsBlockedOpenExtension(path);
    const DWORD attrs =
        blocked ? INVALID_FILE_ATTRIBUTES : GetFileAttributesW(path.c_str());
    const bool opened =
        !path.empty() && attrs != INVALID_FILE_ATTRIBUTES &&
        (attrs & FILE_ATTRIBUTE_DIRECTORY) == 0 &&
        reinterpret_cast<INT_PTR>(ShellExecuteW(GetHandle(), L"open", path.c_str(), nullptr,
                                                nullptr, SW_SHOWNORMAL)) > 32;
    result->Success(flutter::EncodableValue(opened));
    return;
  }

  if (method == "openWebLink" && args != nullptr) {
    std::wstring url = Utf8ToWide(GetStringArg(*args, "url"));
    // Only http(s): any other scheme would run a local file or another app's protocol handler.
    // Dart sends the normalized URL (lowercase scheme, no spaces or quotes).
    const bool web = url.rfind(L"https://", 0) == 0 || url.rfind(L"http://", 0) == 0;
    const bool opened =
        web && url.find_first_of(L" \t\r\n\"") == std::wstring::npos &&
        reinterpret_cast<INT_PTR>(ShellExecuteW(GetHandle(), L"open", url.c_str(), nullptr,
                                                nullptr, SW_SHOWNORMAL)) > 32;
    result->Success(flutter::EncodableValue(opened));
    return;
  }

  if (method == "setWindowTitle" && args != nullptr) {
    std::wstring title = Utf8ToWide(GetStringArg(*args, "title"));
    if (GetHandle() && !title.empty()) {
      SetWindowTextW(GetHandle(), title.c_str());
    }
    result->Success(flutter::EncodableValue(true));
    return;
  }

  if (method == "getTotalMemoryBytes") {
    MEMORYSTATUSEX status{};
    status.dwLength = sizeof(status);
    const int64_t total =
        GlobalMemoryStatusEx(&status) ? static_cast<int64_t>(status.ullTotalPhys) : 0;
    result->Success(flutter::EncodableValue(total));
    return;
  }

  if (method == "getWindowBounds") {
    WINDOWPLACEMENT wp{};
    wp.length = sizeof(WINDOWPLACEMENT);
    if (GetHandle() && GetWindowPlacement(GetHandle(), &wp)) {
      const RECT& r = wp.rcNormalPosition;
      flutter::EncodableMap map;
      map[flutter::EncodableValue("x")] = flutter::EncodableValue(static_cast<int32_t>(r.left));
      map[flutter::EncodableValue("y")] = flutter::EncodableValue(static_cast<int32_t>(r.top));
      map[flutter::EncodableValue("width")] =
          flutter::EncodableValue(static_cast<int32_t>(r.right - r.left));
      map[flutter::EncodableValue("height")] =
          flutter::EncodableValue(static_cast<int32_t>(r.bottom - r.top));
      map[flutter::EncodableValue("maximized")] =
          flutter::EncodableValue(wp.showCmd == SW_SHOWMAXIMIZED);
      result->Success(flutter::EncodableValue(map));
      return;
    }
    result->Success();
    return;
  }

  if (method == "setWindowBounds" && args != nullptr) {
    HWND hwnd = GetHandle();
    if (hwnd != nullptr) {
      int x = static_cast<int>(GetIntArg(*args, "x", 48));
      int y = static_cast<int>(GetIntArg(*args, "y", 40));
      int w = static_cast<int>(GetIntArg(*args, "width", 1320));
      int h = static_cast<int>(GetIntArg(*args, "height", 820));
      bool maximized = GetBoolArg(*args, "maximized", false);
      pending_maximized_ = maximized;
      tray_hidden_maximized_ = maximized;
      if (w >= 420 && h >= 480) {
        tray_placement_.length = sizeof(WINDOWPLACEMENT);
        tray_placement_.rcNormalPosition = {x, y, x + w, y + h};
        tray_placement_.showCmd = maximized ? SW_SHOWMAXIMIZED : SW_SHOWNORMAL;
        has_tray_placement_ = true;
      }

      WINDOWPLACEMENT cur{};
      cur.length = sizeof(WINDOWPLACEMENT);
      const bool have_cur = GetWindowPlacement(hwnd, &cur) != FALSE;
      const bool cur_max = have_cur && cur.showCmd == SW_SHOWMAXIMIZED;
      const bool same_rect =
          have_cur && cur.rcNormalPosition.left == x &&
          cur.rcNormalPosition.top == y &&
          (cur.rcNormalPosition.right - cur.rcNormalPosition.left) == w &&
          (cur.rcNormalPosition.bottom - cur.rcNormalPosition.top) == h;

      bool changed = false;
      if (!same_rect && w >= 420 && h >= 480) {
        RECT candidate = {x, y, x + w, y + h};
        HMONITOR mon = MonitorFromRect(&candidate, MONITOR_DEFAULTTONEAREST);
        if (mon != nullptr) {
          MONITORINFO mi{};
          mi.cbSize = sizeof(mi);
          if (GetMonitorInfoW(mon, &mi) != FALSE) {
            const int work_w = mi.rcWork.right - mi.rcWork.left;
            const int work_h = mi.rcWork.bottom - mi.rcWork.top;
            if (w > work_w) w = work_w;
            if (h > work_h) h = work_h;
            if (x < mi.rcWork.left) x = mi.rcWork.left;
            if (y < mi.rcWork.top) y = mi.rcWork.top;
            if (x + w > mi.rcWork.right) x = mi.rcWork.right - w;
            if (y + h > mi.rcWork.bottom) y = mi.rcWork.bottom - h;
          }
          SetWindowPos(hwnd, nullptr, x, y, w, h,
                       SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED);
          changed = true;
        }
      }
      if (has_shown_ && (changed || cur_max != maximized)) {
        ShowWindow(hwnd, maximized ? SW_SHOWMAXIMIZED : SW_SHOWNORMAL);
        UpdateWindow(hwnd);
        if (flutter_controller_) {
          flutter_controller_->ForceRedraw();
        }
      }
    }
    result->Success(flutter::EncodableValue(true));
    return;
  }

  if (method == "isWindowFocused") {
    HWND hwnd = GetHandle();
    const bool focused = hwnd != nullptr && GetForegroundWindow() == hwnd;
    result->Success(flutter::EncodableValue(focused));
    return;
  }

  if (method == "showNotification" && args != nullptr) {
    const bool critical = GetStringArg(*args, "urgency") == "critical";
    last_notification_thread_id_ = GetStringArg(*args, "threadId");
    ShowTrayBalloon(Utf8ToWide(GetStringArg(*args, "title", "Bistre")),
                    Utf8ToWide(GetStringArg(*args, "body")),
                    GetBoolArg(*args, "playSound", false),
                    critical);
    result->Success(flutter::EncodableValue(true));
    return;
  }

  if (method == "setAutoStart" && args != nullptr) {
    const bool enabled = GetBoolArg(*args, "enabled", false);
    result->Success(flutter::EncodableValue(SetWindowsAutoStartEntry(enabled)));
    return;
  }

  if (method == "setQuickEntryHotkey" && args != nullptr) {
    result->Success(flutter::EncodableValue(
        SetQuickEntryHotkey(GetHandle(), GetStringArg(*args, "combo"))));
    return;
  }
  if (method == "setTrayEnabled" && args != nullptr) {
    tray_enabled_ = GetBoolArg(*args, "enabled", false);
    EnsureTrayIcon(tray_enabled_);
    result->Success(flutter::EncodableValue(true));
    return;
  }

  if (method == "playWavBytes" && args != nullptr) {
    const bool wait_for_completion =
        GetBoolArg(*args, "waitForCompletion", false);
    auto it = args->find(flutter::EncodableValue("bytes"));
    if (it != args->end()) {
      if (const auto* bytes = std::get_if<std::vector<uint8_t>>(&it->second)) {
        if (wait_for_completion) {
          QueueWav(*bytes, std::move(result));
          return;
        }
        result->Success(flutter::EncodableValue(QueueWav(*bytes, nullptr)));
        return;
      }
    }
    result->Success(flutter::EncodableValue(false));
    return;
  }

  if (method == "setTrayLabels" && args != nullptr) {
    const std::string quick_ask = GetStringArg(*args, "quickAsk");
    if (!quick_ask.empty()) {
      tray_quick_ask_label_ = Utf8ToWide(quick_ask);
    }
    tray_open_label_ = Utf8ToWide(GetStringArg(*args, "open"));
    tray_quit_label_ = Utf8ToWide(GetStringArg(*args, "quit"));
    result->Success(flutter::EncodableValue(true));
    return;
  }

  if (method == "showQuickAskWindow") {
    ShowQuickAskWindow();
    result->Success(flutter::EncodableValue(true));
    return;
  }

  if (method == "dictateVoiceOnce") {
    StartDictation(std::move(result));
    return;
  }

  if (method == "stopVoiceDictation") {
    StopDictation();
    result->Success(flutter::EncodableValue(true));
    return;
  }

  if (method == "speakTextAloud" && args != nullptr) {
    SpeakText(Utf8ToWide(GetStringArg(*args, "text")), std::move(result));
    return;
  }

  if (method == "playMediaFile" && args != nullptr) {
    const bool started =
        media_ != nullptr &&
        media_->Play(GetHandle(), Utf8ToWide(GetStringArg(*args, "path")),
                     Utf8ToWide(GetStringArg(*args, "title")), GetBoolArg(*args, "video", false));
    result->Success(flutter::EncodableValue(started));
    return;
  }

  if (method == "stopAudioPlayback") {
    if (media_ != nullptr) media_->Stop();
    StopPlayback();
    StopSpeaking();
    result->Success(flutter::EncodableValue(true));
    return;
  }

  if (method == "startMicCapture") {
    result->Success(flutter::EncodableValue(StartMicCapture()));
    return;
  }

  if (method == "computerUse" && args != nullptr) {
    result->Success(flutter::EncodableValue(ExecuteWindowsComputerUse(*args)));
    return;
  }

  if (method == "stopMicCapture") {
    StopMicCapture();
    result->Success(flutter::EncodableValue(true));
    return;
  }

  if (method == "getLastAudioError") {
    result->Success(
        flutter::EncodableValue(audio_ ? audio_->LastError() : std::string()));
    return;
  }

  result->NotImplemented();
}

bool FlutterWindow::StartMicCapture() {
  StopMicCapture();
  if (speech_) {
    // Ensure any stopping SAPI dictation releases SPCAT_AUDIOIN before capture opens.
    speech_->StopDictationAndWait(250);
  }
  if (!audio_ || shutting_down_) {
    return false;
  }
  return audio_->StartMicCapture();
}

void FlutterWindow::StopMicCapture() {
  if (audio_) {
    audio_->StopMicCapture();
  }
  std::lock_guard<std::mutex> lock(mic_mutex_);
  mic_queue_.clear();
}

void FlutterWindow::DrainMicChunks() {
  if (!host_channel_) {
    return;
  }
  std::vector<std::vector<uint8_t>> batch;
  {
    std::lock_guard<std::mutex> lock(mic_mutex_);
    batch.swap(mic_queue_);
  }
  for (const auto& pcm : batch) {
    if (pcm.empty()) continue;
    host_channel_->InvokeMethod(
        "onMicPcmChunk",
        std::make_unique<flutter::EncodableValue>(
            Base64EncodeBytes(pcm.data(), pcm.size())));
  }
}

void FlutterWindow::EmitWindowBoundsChanged() {
  HWND hwnd = GetHandle();
  if (!host_channel_ || !has_shown_ || hwnd == nullptr) return;
  WINDOWPLACEMENT wp{};
  wp.length = sizeof(WINDOWPLACEMENT);
  if (!GetWindowPlacement(hwnd, &wp)) return;
  const RECT& r = wp.rcNormalPosition;
  flutter::EncodableMap map;
  map[flutter::EncodableValue("x")] = flutter::EncodableValue(static_cast<int32_t>(r.left));
  map[flutter::EncodableValue("y")] = flutter::EncodableValue(static_cast<int32_t>(r.top));
  map[flutter::EncodableValue("width")] =
      flutter::EncodableValue(static_cast<int32_t>(r.right - r.left));
  map[flutter::EncodableValue("height")] =
      flutter::EncodableValue(static_cast<int32_t>(r.bottom - r.top));
  map[flutter::EncodableValue("maximized")] =
      flutter::EncodableValue(wp.showCmd == SW_SHOWMAXIMIZED);
  host_channel_->InvokeMethod(
      "onWindowBoundsChanged", std::make_unique<flutter::EncodableValue>(map));
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // Allow Windows Restart Manager, Inno Setup upgrades, and OS shutdown to close Bistre
  // cleanly without hanging or hiding back into the system tray.
  if (message == WM_QUERYENDSESSION) {
    return TRUE;
  }
  if (message == WM_ENDSESSION) {
    if (wparam != 0) {
      shutting_down_ = true;
      quitting_ = true;
      StopMicCapture();
      StopPlayback();
      StopSpeaking();
      CancelDictation();
      if (media_ != nullptr) {
        media_->Stop();
      }
      EnsureTrayIcon(false);
      DestroyWindow(hwnd);
      PostQuitMessage(0);
    }
    return 0;
  }
  if (activate_instance_msg_ != 0 && message == activate_instance_msg_) {
    if (!shutting_down_) {
      RestoreFromTray();
    }
    return 0;
  }
  if (taskbar_created_msg_ != 0 && message == taskbar_created_msg_) {
    // Explorer restarted and cleared prior tray entries; re-add when tray mode is active.
    tray_icon_added_ = false;
    if (tray_enabled_ && !shutting_down_) {
      EnsureTrayIcon(true);
    } else {
      tray_for_balloon_only_ = false;
    }
    return 0;
  }
  // With the tray on, closing the window keeps Bistre running in the tray (before the
  // engine turns the close into an app exit); Quit in the tray menu closes it.
  if (message == WM_CLOSE && tray_enabled_ && tray_icon_added_ && !quitting_ &&
      !shutting_down_) {
    WINDOWPLACEMENT wp{};
    wp.length = sizeof(WINDOWPLACEMENT);
    if (GetWindowPlacement(hwnd, &wp)) {
      tray_placement_ = wp;
      tray_hidden_maximized_ = (wp.showCmd == SW_SHOWMAXIMIZED) || (IsZoomed(hwnd) != FALSE);
      has_tray_placement_ = true;
    }
    EmitWindowBoundsChanged();
    ShowWindow(hwnd, SW_HIDE);
    return 0;
  }
  // Handle Bistre-owned audio, speech, and dictation timer messages before
  // Flutter's top-level window proc so plugins or embedder hooks cannot intercept them.
  if (message == kMicChunkMsg) {
    DrainMicChunks();
    return 0;
  }
  if (message == kAudioPlayDoneMsg) {
    FinishPlayChunk(wparam, lparam != 0);
    return 0;
  }
  if (message == kDictationDoneMsg) {
    FinishDictation(wparam, reinterpret_cast<std::wstring*>(lparam));
    return 0;
  }
  if (message == kSpeechEventMsg) {
    FinishSpeaking(wparam, lparam != 0);
    return 0;
  }
  if (message == WM_TIMER && wparam == kDictationFlushTimerId) {
    CancelDictation();
    return 0;
  }
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      if (flutter_controller_ && flutter_controller_->engine()) {
        flutter_controller_->engine()->ReloadSystemFonts();
      }
      break;
    case WM_EXITSIZEMOVE:
      EmitWindowBoundsChanged();
      break;
    case WM_SIZE:
      if (wparam == SIZE_MAXIMIZED || wparam == SIZE_RESTORED) {
        EmitWindowBoundsChanged();
      }
      break;
    case WM_CLOSE:
      EmitWindowBoundsChanged();
      break;
    case kTrayCallbackMsg:
      if ((lparam == NIN_BALLOONTIMEOUT || lparam == NIN_BALLOONHIDE ||
           lparam == NIN_BALLOONUSERCLICK) &&
          tray_for_balloon_only_ && !tray_enabled_) {
        EnsureTrayIcon(false);
        tray_for_balloon_only_ = false;
      }
      if (lparam == NIN_BALLOONTIMEOUT || lparam == NIN_BALLOONHIDE) {
        last_notification_thread_id_.clear();
        return 0;
      }
      if (lparam == NIN_BALLOONUSERCLICK) {
        const std::string thread_id = std::move(last_notification_thread_id_);
        last_notification_thread_id_.clear();
        if (!thread_id.empty()) {
          OpenFromQuickAsk(thread_id);
        } else {
          RestoreFromTray();
        }
        return 0;
      }
      if (lparam == WM_RBUTTONUP && tray_enabled_) {
        ShowTrayMenu();
        return 0;
      }
      if (lparam == WM_LBUTTONUP || lparam == WM_LBUTTONDBLCLK ||
          lparam == WM_RBUTTONUP) {
        RestoreFromTray();
        return 0;
      }
      break;
    case WM_HOTKEY:
      if (wparam == kQuickEntryHotkeyId) {
        ShowQuickAskWindow();
        return 0;
      }
      break;
    case WM_DISPLAYCHANGE:
      NotifyWinVsyncDisplayChanged();
      break;
    case WM_SETTINGCHANGE:
      if (lparam != 0 &&
          wcscmp(reinterpret_cast<const wchar_t*>(lparam),
                 L"ImmersiveColorSet") == 0 &&
          host_channel_) {
        host_channel_->InvokeMethod("onSystemThemeChanged", nullptr);
      }
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
