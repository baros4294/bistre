#include "flutter_window.h"

#include <commctrl.h>
#include <windows.h>

#pragma comment(lib, "comctl32.lib")

#include <cwctype>
#include <optional>
#include <string>
#include <utility>
#include <vector>

#include "flutter/generated_plugin_registrant.h"
#include "host_dispatch.h"
#include "host_drop.h"
#include "host_shell.h"
#include "win_vsync_fix.h"

namespace {

constexpr UINT kSpeechDoneMsg = WM_APP + 0x62;
constexpr UINT_PTR kChildPasteSubclassId = 4201;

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

FlutterWindow::FlutterWindow(const flutter::DartProject& project,
                             bool headless_self_test)
    : project_(project), headless_self_test_(headless_self_test) {}

FlutterWindow::~FlutterWindow() {}

LRESULT CALLBACK FlutterWindow::ChildPasteSubclassProc(
    HWND hwnd,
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
  shutting_down_ = false;
  quitting_ = false;
  trim_pending_ = std::make_shared<std::atomic<bool>>(false);
  host_alive_ = std::make_shared<std::atomic<bool>>(true);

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
  if (!headless_self_test_) {
    if (HWND hwnd = GetHandle(); hwnd != nullptr) {
      SetPropW(hwnd, GetSingleInstanceWindowProp().c_str(),
               reinterpret_cast<HANDLE>(1));
    }
  }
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
            "onFilesDropped",
            std::make_unique<flutter::EncodableValue>(std::move(list)));
      })) {
    file_drop_hwnd_ = view;
  }

  flutter_controller_->engine()->SetNextFrameCallback([this]() {
    if (headless_self_test_) {
      return;
    }
    has_shown_ = true;
    this->ShowWithCmd(pending_maximized_ ? SW_SHOWMAXIMIZED : SW_SHOWNORMAL);
    if (flutter_controller_) {
      // Trigger an explicit present AFTER the HWND becomes visible so Windows 11
      // DWM + ANGLE D3D11 never stalls on a hidden first-frame swapchain.
      flutter_controller_->ForceRedraw();
    }
  });
  return true;
}

void FlutterWindow::OnDestroy() {
  shutting_down_ = true;
  if (host_alive_) host_alive_->store(false, std::memory_order_release);
  if (HWND hwnd = GetHandle(); hwnd != nullptr) {
    RemovePropW(hwnd, GetSingleInstanceWindowProp().c_str());
  }
  if (speech_) {
    speech_->Shutdown();
    speech_.reset();
  }
  ResolvePendingSpeech(0, false, /*any_gen=*/true);
  media_.reset();
  tray_.Cleanup(GetHandle());
  if (paste_subclass_hwnd_ != nullptr) {
    RemoveWindowSubclass(paste_subclass_hwnd_, ChildPasteSubclassProc,
                         kChildPasteSubclassId);
    paste_subclass_hwnd_ = nullptr;
  }
  if (file_drop_hwnd_ != nullptr) {
    RevokeFileDrop(file_drop_hwnd_);
    file_drop_hwnd_ = nullptr;
  }
  host_channel_.reset();
  flutter_controller_.reset();
  Win32Window::OnDestroy();
}

void FlutterWindow::RestoreFromTray() {
  tray_.RestoreWindow(GetHandle(), pending_maximized_, [this]() {
    if (flutter_controller_) flutter_controller_->ForceRedraw();
  });
}

HostMedia* FlutterWindow::EnsureMedia() {
  if (shutting_down_) return nullptr;
  if (!media_) {
    HostMediaCallbacks callbacks;
    callbacks.on_failed = [this](const std::string& detail) {
      if (!host_channel_) return;
      flutter::EncodableMap payload;
      payload[flutter::EncodableValue("message")] =
          flutter::EncodableValue(detail);
      host_channel_->InvokeMethod(
          "onMediaPlaybackFailed",
          std::make_unique<flutter::EncodableValue>(std::move(payload)));
    };
    callbacks.on_progress = [this](int64_t position_ms, int64_t duration_ms,
                                   bool is_playing) {
      if (!host_channel_) return;
      flutter::EncodableMap payload;
      payload[flutter::EncodableValue("positionMs")] =
          flutter::EncodableValue(position_ms);
      payload[flutter::EncodableValue("durationMs")] =
          flutter::EncodableValue(duration_ms);
      payload[flutter::EncodableValue("isPlaying")] =
          flutter::EncodableValue(is_playing);
      host_channel_->InvokeMethod(
          "onMediaPlaybackProgress",
          std::make_unique<flutter::EncodableValue>(std::move(payload)));
    };
    callbacks.on_completed = [this]() {
      if (host_channel_) {
        host_channel_->InvokeMethod("onMediaPlaybackCompleted", nullptr);
      }
    };
    media_ = std::make_unique<HostMedia>(std::move(callbacks));
  }
  return media_.get();
}

HostSpeech* FlutterWindow::EnsureSpeech() {
  if (shutting_down_) return nullptr;
  if (!speech_) {
    speech_ = std::make_unique<HostSpeech>(
        [this](uint32_t gen, bool ok, std::optional<HostError> error) {
          if (error.has_value()) {
            std::lock_guard<std::mutex> lock(speech_result_mutex_);
            pending_speech_error_gen_ = gen;
            pending_speech_error_ = std::move(error);
          }
          if (HWND hwnd = GetHandle(); hwnd != nullptr) {
            PostMessageW(hwnd, kSpeechDoneMsg, static_cast<WPARAM>(gen),
                         static_cast<LPARAM>(ok ? 1 : 0));
          }
        });
  }
  return speech_.get();
}

void FlutterWindow::StartSpeech(
    const std::wstring& text,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  HostSpeech* speech = EnsureSpeech();
  if (speech == nullptr) {
    ReplyHostError(*result,
                   MakeHostError("SPEECH_SHUTDOWN", "Speech synthesis failed",
                                 "Host window is shutting down",
                                 "Retry after the window finishes starting."));
    return;
  }
  ResolvePendingSpeech(0, false, /*any_gen=*/true);
  HostError err;
  const uint32_t gen = speech->Speak(text, &err);
  if (gen == 0) {
    ReplyHostError(
        *result,
        !err.code.empty()
            ? err
            : MakeHostError("SPEECH_START_FAILED", "Speech synthesis failed",
                            "Speech worker rejected the utterance",
                            "Check Windows Speech settings and retry."));
    return;
  }
  std::lock_guard<std::mutex> lock(speech_result_mutex_);
  pending_speech_gen_ = gen;
  pending_speech_result_ = std::move(result);
  pending_speech_error_.reset();
  pending_speech_error_gen_ = 0;
}

void FlutterWindow::ResolvePendingSpeech(uint32_t expected_gen,
                                         bool ok,
                                         bool any_gen) {
  std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> pending;
  std::optional<HostError> error;
  {
    std::lock_guard<std::mutex> lock(speech_result_mutex_);
    if (!pending_speech_result_) return;
    if (!any_gen && pending_speech_gen_ != expected_gen) return;
    pending = std::move(pending_speech_result_);
    if (!any_gen && pending_speech_error_.has_value() &&
        pending_speech_error_gen_ == expected_gen) {
      error = std::move(pending_speech_error_);
    }
    pending_speech_gen_ = 0;
    pending_speech_error_gen_ = 0;
    pending_speech_error_.reset();
  }
  if (!pending) return;
  if (error.has_value()) {
    ReplyHostError(*pending, *error);
    return;
  }
  pending->Success(flutter::EncodableValue(ok));
}

void FlutterWindow::RegisterDesktopHostChannel() {
  host_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "bistre/desktop_host",
          &flutter::StandardMethodCodec::GetInstance());
  host_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) { HandleDesktopHostCall(call, std::move(result)); });
}

void FlutterWindow::HandleDesktopHostCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  DesktopHostContext ctx;
  ctx.hwnd = GetHandle();
  ctx.has_shown = has_shown_;
  ctx.pending_maximized = &pending_maximized_;
  ctx.tray = &tray_;
  ctx.trim_pending = trim_pending_;
  ctx.host_alive = host_alive_;
  ctx.apply_theme = [this](bool is_dark, COLORREF caption, COLORREF text,
                           COLORREF border) {
    ApplyBistreTheme(is_dark, caption, text, border);
  };
  ctx.force_redraw = [this]() {
    if (flutter_controller_) flutter_controller_->ForceRedraw();
  };
  ctx.post_platform_task = [this](std::function<void()> task) -> bool {
    if (flutter_controller_ == nullptr ||
        flutter_controller_->engine() == nullptr) {
      return false;
    }
    flutter_controller_->engine()->PostPlatformThreadTask(std::move(task));
    return true;
  };
  ctx.ensure_media = [this]() { return EnsureMedia(); };
  ctx.peek_media = [this]() { return media_.get(); };
  ctx.ensure_speech = [this]() { return EnsureSpeech(); };
  ctx.peek_speech = [this]() { return speech_.get(); };
  ctx.start_speech =
      [this](const std::wstring& text,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 res) { StartSpeech(text, std::move(res)); };
  ctx.cancel_pending_speech = [this]() {
    ResolvePendingSpeech(0, false, /*any_gen=*/true);
  };
  DispatchDesktopHostCall(ctx, call, std::move(result));
}

void FlutterWindow::EmitWindowBoundsChanged() {
  HWND hwnd = GetHandle();
  if (!host_channel_ || !has_shown_ || hwnd == nullptr) return;
  flutter::EncodableMap map;
  if (!ReadWindowBoundsMap(hwnd, &map)) return;
  host_channel_->InvokeMethod(
      "onWindowBoundsChanged",
      std::make_unique<flutter::EncodableValue>(std::move(map)));
}

LRESULT FlutterWindow::MessageHandler(HWND hwnd,
                                      UINT const message,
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
      if (speech_) speech_->StopSpeaking();
      if (media_) media_->Stop();
      tray_.Cleanup(hwnd);
      DestroyWindow(hwnd);
      PostQuitMessage(0);
    }
    return 0;
  }
  if (activate_instance_msg_ != 0 && message == activate_instance_msg_) {
    if (!shutting_down_) RestoreFromTray();
    return 0;
  }
  if (taskbar_created_msg_ != 0 && message == taskbar_created_msg_) {
    tray_.HandleTaskbarCreated(hwnd, shutting_down_);
    return 0;
  }
  // With the tray on, closing the window keeps Bistre running in the tray (before the
  // engine turns the close into an app exit); Quit in the tray menu closes it.
  if (message == WM_CLOSE && tray_.is_enabled() && tray_.is_icon_added() &&
      !quitting_ && !shutting_down_) {
    EmitWindowBoundsChanged();
    tray_.HideWithPlacement(hwnd);
    return 0;
  }
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) return *result;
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
      if (tray_.HandleCallbackMessage(
              hwnd, lparam, [this]() { RestoreFromTray(); },
              [this, hwnd]() {
                quitting_ = true;
                PostMessageW(hwnd, WM_CLOSE, 0, 0);
              })) {
        return 0;
      }
      break;
    case kSpeechDoneMsg:
      ResolvePendingSpeech(static_cast<uint32_t>(wparam), lparam != 0);
      return 0;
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
