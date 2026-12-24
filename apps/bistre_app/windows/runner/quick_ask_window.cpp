#include "quick_ask_window.h"

#include <dwmapi.h>
#include <shellapi.h>
#include <windows.h>

#include <algorithm>
#include <optional>
#include <string>
#include <vector>

#include "computer_use.h"
#include "flutter/generated_plugin_registrant.h"
#include "host_audio_channel.h"
#include "host_dialogs.h"
#include "host_drop.h"
#include "utils.h"

namespace {

constexpr int kQuickAskMinWidth = 360;
constexpr int kQuickAskMinHeight = 320;
constexpr int kQuickAskDefaultWidth = 460;
constexpr int kQuickAskDefaultHeight = 540;

COLORREF QuickAskRgbToColorRef(int64_t rgb) {
  BYTE r = static_cast<BYTE>((rgb >> 16) & 0xFF);
  BYTE g = static_cast<BYTE>((rgb >> 8) & 0xFF);
  BYTE b = static_cast<BYTE>(rgb & 0xFF);
  return RGB(r, g, b);
}

std::string QuickAskStringArg(const flutter::EncodableMap& args,
                              const char* key,
                              const std::string& fallback = "") {
  auto it = args.find(flutter::EncodableValue(key));
  if (it != args.end()) {
    if (const auto* s = std::get_if<std::string>(&it->second)) return *s;
  }
  return fallback;
}

int64_t QuickAskIntArg(const flutter::EncodableMap& args, const char* key,
                       int64_t fallback = 0) {
  auto it = args.find(flutter::EncodableValue(key));
  if (it != args.end()) {
    if (const auto* v32 = std::get_if<int32_t>(&it->second)) return *v32;
    if (const auto* v64 = std::get_if<int64_t>(&it->second)) return *v64;
  }
  return fallback;
}

bool QuickAskBoolArg(const flutter::EncodableMap& args, const char* key,
                     bool fallback = false) {
  auto it = args.find(flutter::EncodableValue(key));
  if (it != args.end()) {
    if (const auto* b = std::get_if<bool>(&it->second)) return *b;
  }
  return fallback;
}

flutter::DartProject MakeQuickAskProject(const flutter::DartProject& base) {
  flutter::DartProject project = base;
  std::vector<std::string> args = project.dart_entrypoint_arguments();
  if (std::find(args.begin(), args.end(), "--quick-ask") == args.end()) {
    args.emplace_back("--quick-ask");
  }
  project.set_dart_entrypoint_arguments(std::move(args));
  return project;
}

struct ScopedAutoHideSuppress {
  explicit ScopedAutoHideSuppress(int& depth) : depth_(depth) { ++depth_; }
  ~ScopedAutoHideSuppress() { --depth_; }
  int& depth_;
};

}  // namespace

QuickAskWindow::QuickAskWindow(
    const flutter::DartProject& base_project,
    std::function<void(const std::string& thread_id)> on_open_in_main,
    std::function<bool(const flutter::EncodableMap& payload)> on_send_to_main,
    std::function<HostAudioChannel*()> ensure_audio_channel)
    : project_(MakeQuickAskProject(base_project)),
      on_open_in_main_(std::move(on_open_in_main)),
      on_send_to_main_(std::move(on_send_to_main)),
      ensure_audio_channel_(std::move(ensure_audio_channel)) {}

QuickAskWindow::~QuickAskWindow() {}

void QuickAskWindow::PrepareShutdown() {
  shutting_down_ = true;
}

bool QuickAskWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }
  HWND hwnd = GetHandle();
  if (hwnd != nullptr) {
    LONG_PTR ex = GetWindowLongPtrW(hwnd, GWL_EXSTYLE);
    SetWindowLongPtrW(hwnd, GWL_EXSTYLE,
                      (ex | WS_EX_TOPMOST | WS_EX_TOOLWINDOW) & ~WS_EX_APPWINDOW);
    SetWindowPos(hwnd, HWND_TOPMOST, 0, 0, 0, 0,
                 SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_FRAMECHANGED);
  }

  RECT frame = GetClientArea();
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  RegisterHostChannel();
  const HWND view = flutter_controller_->view()->GetNativeWindow();
  SetChildContent(view);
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
    first_frame_ready_ = true;
    if (pending_show_) {
      pending_show_ = false;
      ShowOverlay();
    }
  });
  flutter_controller_->ForceRedraw();
  return true;
}

void QuickAskWindow::OnDestroy() {
  shutting_down_ = true;
  if (audio_channel_ != nullptr) {
    audio_channel_->DetachChannel(host_channel_.get());
  }
  if (file_drop_hwnd_ != nullptr) {
    RevokeFileDrop(file_drop_hwnd_);
    file_drop_hwnd_ = nullptr;
  }
  host_channel_.reset();
  flutter_controller_.reset();
  Win32Window::OnDestroy();
}

void QuickAskWindow::ShowOverlay() {
  HWND hwnd = GetHandle();
  if (hwnd == nullptr || shutting_down_) return;
  if (!first_frame_ready_) {
    pending_show_ = true;
    return;
  }
  SetWindowPos(hwnd, HWND_TOPMOST, 0, 0, 0, 0,
               SWP_NOMOVE | SWP_NOSIZE | SWP_SHOWWINDOW);
  ShowWindow(hwnd, SW_SHOWNORMAL);
  SetForegroundWindow(hwnd);
  BringWindowToTop(hwnd);
  if (flutter_controller_) {
    flutter_controller_->ForceRedraw();
    HWND view = flutter_controller_->view()->GetNativeWindow();
    if (view != nullptr) SetFocus(view);
  }
  if (host_channel_) {
    host_channel_->InvokeMethod("onQuickAskShown", nullptr);
  }
}

void QuickAskWindow::HideOverlay() {
  HWND hwnd = GetHandle();
  if (hwnd == nullptr) return;
  pending_show_ = false;
  ShowWindow(hwnd, SW_HIDE);
}

void QuickAskWindow::SetPinned(bool pinned) {
  pinned_ = pinned;
}

void QuickAskWindow::RegisterHostChannel() {
  host_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "bistre/desktop_host",
          &flutter::StandardMethodCodec::GetInstance());
  host_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        HandleHostCall(call, std::move(result));
      });
}

void QuickAskWindow::EmitBoundsChanged() {
  HWND hwnd = GetHandle();
  if (hwnd == nullptr || !host_channel_ || !IsWindowVisible(hwnd)) return;
  RECT rect{};
  if (!GetWindowRect(hwnd, &rect)) return;
  const int w = rect.right - rect.left;
  const int h = rect.bottom - rect.top;
  if (w < kQuickAskMinWidth || h < kQuickAskMinHeight) return;
  flutter::EncodableMap map;
  map[flutter::EncodableValue("x")] =
      flutter::EncodableValue(static_cast<int32_t>(rect.left));
  map[flutter::EncodableValue("y")] =
      flutter::EncodableValue(static_cast<int32_t>(rect.top));
  map[flutter::EncodableValue("width")] =
      flutter::EncodableValue(static_cast<int32_t>(w));
  map[flutter::EncodableValue("height")] =
      flutter::EncodableValue(static_cast<int32_t>(h));
  host_channel_->InvokeMethod(
      "onQuickAskBoundsChanged",
      std::make_unique<flutter::EncodableValue>(std::move(map)));
}

void QuickAskWindow::HandleHostCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  const std::string& method = call.method_name();
  const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());

  if (method == "hideQuickAskWindow") {
    HideOverlay();
    result->Success(flutter::EncodableValue(true));
    return;
  }
  if (method == "setQuickAskPinned" && args != nullptr) {
    SetPinned(QuickAskBoolArg(*args, "pinned", false));
    result->Success(flutter::EncodableValue(true));
    return;
  }
  if (method == "openInMainWindow") {
    const std::string thread_id =
        args != nullptr ? QuickAskStringArg(*args, "threadId") : "";
    HideOverlay();
    if (on_open_in_main_) {
      on_open_in_main_(thread_id);
    }
    result->Success(flutter::EncodableValue(true));
    return;
  }
  if (method == "sendToActiveMainChat" && args != nullptr) {
    const bool sent = on_send_to_main_ && on_send_to_main_(*args);
    result->Success(flutter::EncodableValue(sent));
    return;
  }
  if (method == "setWindowTheme" && args != nullptr) {
    bool is_dark = QuickAskBoolArg(*args, "isDark", false);
    COLORREF caption =
        QuickAskRgbToColorRef(QuickAskIntArg(*args, "captionRgb", 0xF6EFE2));
    COLORREF text =
        QuickAskRgbToColorRef(QuickAskIntArg(*args, "textRgb", 0x24160E));
    COLORREF border =
        QuickAskRgbToColorRef(QuickAskIntArg(*args, "borderRgb", 0xD8C8B2));
    ApplyBistreTheme(is_dark, caption, text, border);
    result->Success(flutter::EncodableValue(true));
    return;
  }
  if (method == "setWindowTitle" && args != nullptr) {
    std::wstring title = Utf8ToWide(QuickAskStringArg(*args, "title"));
    if (GetHandle() != nullptr && !title.empty()) {
      SetWindowTextW(GetHandle(), title.c_str());
    }
    result->Success(flutter::EncodableValue(true));
    return;
  }
  if (method == "pickLocalFile" && args != nullptr) {
    ScopedAutoHideSuppress suppress(suppress_auto_hide_depth_);
    auto chosen = ShowOpenFileDialog(
        GetHandle(), Utf8ToWide(QuickAskStringArg(*args, "title")),
        Utf8ToWide(QuickAskStringArg(*args, "filterLabel")),
        Utf8ToWide(QuickAskStringArg(*args, "filterSpec")));
    if (GetHandle() != nullptr && IsWindowVisible(GetHandle()) &&
        !shutting_down_) {
      SetForegroundWindow(GetHandle());
    }
    if (chosen.has_value()) {
      result->Success(flutter::EncodableValue(*chosen));
    } else {
      result->Success();
    }
    return;
  }
  if (method == "captureQuickAskScreenshot") {
    ScopedAutoHideSuppress suppress(suppress_auto_hide_depth_);
    HWND hwnd = GetHandle();
    const bool was_visible = hwnd != nullptr && IsWindowVisible(hwnd) != FALSE;
    if (was_visible) {
      ShowWindow(hwnd, SW_HIDE);
      DwmFlush();
      DwmFlush();
    }
    const ScreenCaptureResult captured = CapturePrimaryScreenPngBase64();
    if (was_visible && !shutting_down_) {
      ShowOverlay();
    }
    if (captured.ok && !captured.image_base64.empty()) {
      result->Success(flutter::EncodableValue(captured.image_base64));
    } else {
      result->Success();
    }
    return;
  }
  if (method == "clipboardAttachments") {
    flutter::EncodableList files;
    for (auto& path : ClipboardFilePaths(GetHandle())) {
      files.emplace_back(std::move(path));
    }
    flutter::EncodableMap out;
    out[flutter::EncodableValue("png")] = flutter::EncodableValue(
        files.empty() ? ClipboardImagePngBase64(GetHandle()) : std::string());
    out[flutter::EncodableValue("files")] =
        flutter::EncodableValue(std::move(files));
    result->Success(flutter::EncodableValue(std::move(out)));
    return;
  }
  if (method == "setQuickAskBounds" && args != nullptr) {
    HWND hwnd = GetHandle();
    if (hwnd != nullptr) {
      int w = static_cast<int>(
          QuickAskIntArg(*args, "width", kQuickAskDefaultWidth));
      int h = static_cast<int>(
          QuickAskIntArg(*args, "height", kQuickAskDefaultHeight));
      w = (std::max)(w, kQuickAskMinWidth);
      h = (std::max)(h, kQuickAskMinHeight);
      const bool has_x = args->find(flutter::EncodableValue("x")) != args->end();
      const bool has_y = args->find(flutter::EncodableValue("y")) != args->end();
      int x = has_x ? static_cast<int>(QuickAskIntArg(*args, "x", 120)) : 120;
      int y = has_y ? static_cast<int>(QuickAskIntArg(*args, "y", 100)) : 100;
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
          if (!has_x || !has_y) {
            x = mi.rcWork.left + (work_w - w) / 2;
            y = mi.rcWork.top + (work_h - h) / 4;
          }
          if (x < mi.rcWork.left) x = mi.rcWork.left;
          if (y < mi.rcWork.top) y = mi.rcWork.top;
          if (x + w > mi.rcWork.right) x = mi.rcWork.right - w;
          if (y + h > mi.rcWork.bottom) y = mi.rcWork.bottom - h;
        }
      }
      SetWindowPos(hwnd, HWND_TOPMOST, x, y, w, h,
                   SWP_NOACTIVATE | SWP_FRAMECHANGED);
    }
    result->Success(flutter::EncodableValue(true));
    return;
  }
  if (method == "openWebLink" && args != nullptr) {
    std::wstring url = Utf8ToWide(QuickAskStringArg(*args, "url"));
    const bool web =
        url.rfind(L"https://", 0) == 0 || url.rfind(L"http://", 0) == 0;
    const bool opened =
        web && url.find_first_of(L" \t\r\n\"") == std::wstring::npos &&
        reinterpret_cast<INT_PTR>(ShellExecuteW(
            GetHandle(), L"open", url.c_str(), nullptr, nullptr,
            SW_SHOWNORMAL)) > 32;
    result->Success(flutter::EncodableValue(opened));
    return;
  }

  if (HostAudioChannel::HandlesMethod(method)) {
    if (audio_channel_ == nullptr && !shutting_down_ &&
        ensure_audio_channel_) {
      if (method == "stopMicCapture" || method == "stopAudioPlayback") {
        result->Success(flutter::EncodableValue(true));
        return;
      }
      audio_channel_ = ensure_audio_channel_();
    }
    if (audio_channel_ != nullptr &&
        audio_channel_->TryHandleMethodCall(host_channel_.get(), call, result)) {
      return;
    }
  }

  result->NotImplemented();
}

LRESULT QuickAskWindow::MessageHandler(HWND hwnd, UINT const message,
                                       WPARAM const wparam,
                                       LPARAM const lparam) noexcept {
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_GETMINMAXINFO: {
      auto* mmi = reinterpret_cast<MINMAXINFO*>(lparam);
      if (mmi != nullptr) {
        mmi->ptMinTrackSize.x = kQuickAskMinWidth;
        mmi->ptMinTrackSize.y = kQuickAskMinHeight;
      }
      return 0;
    }
    case WM_CLOSE:
      if (!shutting_down_) {
        HideOverlay();
        return 0;
      }
      break;
    case WM_ACTIVATE:
      if (LOWORD(wparam) == WA_INACTIVE && !pinned_ && !shutting_down_ &&
          suppress_auto_hide_depth_ == 0) {
        HideOverlay();
      }
      break;
    case WM_EXITSIZEMOVE:
      EmitBoundsChanged();
      break;
    case WM_FONTCHANGE:
      if (flutter_controller_) {
        flutter_controller_->engine()->ReloadSystemFonts();
      }
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
