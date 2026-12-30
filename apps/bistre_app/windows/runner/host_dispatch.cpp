#include "host_dispatch.h"

#include <malloc.h>
#include <shellapi.h>

#include <string>
#include <utility>

#include "computer_use.h"
#include "host_clipboard.h"
#include "host_dialogs.h"
#include "host_drop.h"
#include "host_media.h"
#include "host_shell.h"
#include "host_speech.h"
#include "host_tray.h"
#include "utils.h"

namespace {

COLORREF RgbIntToColorRef(int64_t rgb) {
  const BYTE r = static_cast<BYTE>((rgb >> 16) & 0xFF);
  const BYTE g = static_cast<BYTE>((rgb >> 8) & 0xFF);
  const BYTE b = static_cast<BYTE>(rgb & 0xFF);
  return RGB(r, g, b);
}

void ReplyFileDialog(
    const FileDialogResult& res,
    flutter::MethodResult<flutter::EncodableValue>& result) {
  if (res.error.has_value()) {
    ReplyHostError(result, *res.error);
    return;
  }
  if (res.path.has_value()) {
    result.Success(flutter::EncodableValue(*res.path));
    return;
  }
  result.Success();
}

void ReplyBoolOrError(
    bool ok,
    const HostError& err,
    flutter::MethodResult<flutter::EncodableValue>& result) {
  if (!ok) {
    ReplyHostError(result, err);
    return;
  }
  result.Success(flutter::EncodableValue(true));
}

void TrimOsHeaps() {
  _heapmin();
  HeapCompact(GetProcessHeap(), 0);
  SetProcessWorkingSetSize(GetCurrentProcess(), static_cast<SIZE_T>(-1),
                           static_cast<SIZE_T>(-1));
}

}  // namespace

void DispatchDesktopHostCall(
    DesktopHostContext& ctx,
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  const std::string& method = call.method_name();
  const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());

  if (method == "setWindowTheme" && args != nullptr) {
    const bool is_dark = GetBoolArg(*args, "isDark", false);
    const COLORREF caption =
        RgbIntToColorRef(GetIntArg(*args, "captionRgb", 0xF6EFE2));
    const COLORREF text =
        RgbIntToColorRef(GetIntArg(*args, "textRgb", 0x24160E));
    const COLORREF border =
        RgbIntToColorRef(GetIntArg(*args, "borderRgb", 0xD8C8B2));
    if (ctx.apply_theme) ctx.apply_theme(is_dark, caption, text, border);
    result->Success(flutter::EncodableValue(true));
    return;
  }
  if (method == "pickLocalFile" && args != nullptr) {
    ReplyFileDialog(
        ShowOpenFileDialog(ctx.hwnd, Utf8ToWide(GetStringArg(*args, "title")),
                           Utf8ToWide(GetStringArg(*args, "filterLabel")),
                           Utf8ToWide(GetStringArg(*args, "filterSpec"))),
        *result);
    return;
  }
  if (method == "pickLocalFolder" && args != nullptr) {
    ReplyFileDialog(
        ShowPickFolderDialog(ctx.hwnd,
                             Utf8ToWide(GetStringArg(*args, "title"))),
        *result);
    return;
  }
  if (method == "saveLocalFile" && args != nullptr) {
    ReplyFileDialog(
        ShowSaveFileDialog(ctx.hwnd, Utf8ToWide(GetStringArg(*args, "title")),
                           Utf8ToWide(GetStringArg(*args, "defaultName")),
                           Utf8ToWide(GetStringArg(*args, "filterLabel")),
                           Utf8ToWide(GetStringArg(*args, "filterSpec"))),
        *result);
    return;
  }
  if (method == "openFolder" && args != nullptr) {
    HostError err;
    ReplyBoolOrError(
        OpenLocalFolder(ctx.hwnd, Utf8ToWide(GetStringArg(*args, "path")), &err),
        err, *result);
    return;
  }
  if (method == "clipboardAttachments") {
    HostError err;
    flutter::EncodableList files;
    for (auto& path : ClipboardFilePaths(ctx.hwnd, &err)) {
      files.emplace_back(std::move(path));
    }
    if (!err.code.empty()) {
      ReplyHostError(*result, err);
      return;
    }
    std::string png;
    if (files.empty()) {
      png = ClipboardImagePngBase64(ctx.hwnd, &err);
      if (!err.code.empty()) {
        ReplyHostError(*result, err);
        return;
      }
    }
    flutter::EncodableMap out;
    out[flutter::EncodableValue("png")] =
        flutter::EncodableValue(std::move(png));
    out[flutter::EncodableValue("files")] =
        flutter::EncodableValue(std::move(files));
    result->Success(flutter::EncodableValue(std::move(out)));
    return;
  }
  if (method == "copyPicture" && args != nullptr) {
    HostError err;
    ReplyBoolOrError(CopyPictureToClipboard(ctx.hwnd, *args, &err), err,
                     *result);
    return;
  }
  if (method == "openFile" && args != nullptr) {
    HostError err;
    ReplyBoolOrError(
        OpenLocalFile(ctx.hwnd, Utf8ToWide(GetStringArg(*args, "path")), &err),
        err, *result);
    return;
  }
  if (method == "openWebLink" && args != nullptr) {
    HostError err;
    ReplyBoolOrError(
        OpenWebLink(ctx.hwnd, Utf8ToWide(GetStringArg(*args, "url")), &err),
        err, *result);
    return;
  }
  if (method == "setWindowTitle" && args != nullptr) {
    const std::wstring title = Utf8ToWide(GetStringArg(*args, "title"));
    if (ctx.hwnd == nullptr) {
      ReplyHostError(*result,
                     MakeHostError("SET_WINDOW_TITLE_FAILED",
                                   "Window title update failed",
                                   "Host window handle is null",
                                   "Retry after the main window is created."));
      return;
    }
    if (!title.empty() && !SetWindowTextW(ctx.hwnd, title.c_str())) {
      ReplyHostError(*result,
                     MakeWin32Error("SET_WINDOW_TITLE_FAILED",
                                    "Window title update failed",
                                    "SetWindowTextW", GetLastError(),
                                    "Retry setting the window title."));
      return;
    }
    result->Success(flutter::EncodableValue(true));
    return;
  }
  if (method == "getTotalMemoryBytes") {
    MEMORYSTATUSEX status{};
    status.dwLength = sizeof(status);
    if (!GlobalMemoryStatusEx(&status)) {
      ReplyHostError(*result,
                     MakeWin32Error("MEMORY_QUERY_FAILED",
                                    "System memory query failed",
                                    "GlobalMemoryStatusEx", GetLastError(),
                                    "Retry querying system memory."));
      return;
    }
    result->Success(
        flutter::EncodableValue(static_cast<int64_t>(status.ullTotalPhys)));
    return;
  }
  if (method == "getWindowBounds") {
    flutter::EncodableMap map;
    HostError err;
    if (!ReadWindowBoundsMap(ctx.hwnd, &map, &err)) {
      ReplyHostError(*result, err);
      return;
    }
    result->Success(flutter::EncodableValue(std::move(map)));
    return;
  }
  if (method == "setWindowBounds" && args != nullptr) {
    HostError err;
    ReplyBoolOrError(
        ApplyWindowBounds(ctx.hwnd, ctx.has_shown, ctx.pending_maximized,
                          ctx.tray, ctx.force_redraw, *args, &err),
        err, *result);
    return;
  }
  if (method == "isWindowFocused") {
    const bool focused =
        ctx.hwnd != nullptr && GetForegroundWindow() == ctx.hwnd;
    result->Success(flutter::EncodableValue(focused));
    return;
  }
  if (method == "isSystemQuiet") {
    QUERY_USER_NOTIFICATION_STATE state = QUNS_ACCEPTS_NOTIFICATIONS;
    const HRESULT hr = SHQueryUserNotificationState(&state);
    if (FAILED(hr)) {
      ReplyHostError(*result,
                     MakeHResultError("SYSTEM_QUIET_QUERY_FAILED",
                                      "Notification quiet-state query failed",
                                      "SHQueryUserNotificationState", hr,
                                      "Verify Windows Shell is running."));
      return;
    }
    const bool quiet = (state == QUNS_BUSY ||
                        state == QUNS_RUNNING_D3D_FULL_SCREEN ||
                        state == QUNS_PRESENTATION_MODE ||
                        state == QUNS_QUIET_TIME);
    result->Success(flutter::EncodableValue(quiet));
    return;
  }
  if (method == "showNotification" && args != nullptr) {
    HostError err;
    const bool critical = GetStringArg(*args, "urgency") == "critical";
    if (ctx.tray == nullptr ||
        !ctx.tray->ShowBalloon(
            ctx.hwnd, Utf8ToWide(GetStringArg(*args, "title", "Bistre")),
            Utf8ToWide(GetStringArg(*args, "body")),
            GetStringArg(*args, "threadId"),
            GetBoolArg(*args, "playSound", false), critical, &err)) {
      ReplyHostError(
          *result,
          !err.code.empty()
              ? err
              : MakeHostError("NOTIFICATION_FAILED", "Notification failed",
                              "System tray controller is unavailable",
                              "Restart Bistre and retry."));
      return;
    }
    result->Success(flutter::EncodableValue(true));
    return;
  }
  if (method == "setAutoStart" && args != nullptr) {
    HostError err;
    ReplyBoolOrError(
        SetWindowsAutoStartEntry(GetBoolArg(*args, "enabled", false), &err),
        err, *result);
    return;
  }
  if (method == "trimHostMemory") {
    if (ctx.trim_pending &&
        ctx.trim_pending->exchange(true, std::memory_order_acq_rel)) {
      result->Success(flutter::EncodableValue(true));
      return;
    }
    auto trim_pending = ctx.trim_pending;
    auto host_alive = ctx.host_alive;
    auto clear_pending = [trim_pending]() {
      if (trim_pending) {
        trim_pending->store(false, std::memory_order_release);
      }
    };
    if (ctx.post_platform_task) {
      auto shared_result =
          std::shared_ptr<flutter::MethodResult<flutter::EncodableValue>>(
              std::move(result));
      if (ctx.post_platform_task([clear_pending, host_alive, shared_result]() {
            clear_pending();
            if (host_alive && !host_alive->load(std::memory_order_acquire)) {
              shared_result->Success(flutter::EncodableValue(false));
              return;
            }
            TrimOsHeaps();
            shared_result->Success(flutter::EncodableValue(true));
          })) {
        return;
      }
      clear_pending();
      if (host_alive && !host_alive->load(std::memory_order_acquire)) {
        shared_result->Success(flutter::EncodableValue(false));
        return;
      }
      TrimOsHeaps();
      shared_result->Success(flutter::EncodableValue(true));
      return;
    }
    clear_pending();
    TrimOsHeaps();
    result->Success(flutter::EncodableValue(true));
    return;
  }
  if (method == "setTrayEnabled" && args != nullptr) {
    HostError err;
    if (ctx.tray == nullptr ||
        !ctx.tray->SetEnabled(ctx.hwnd, GetBoolArg(*args, "enabled", false),
                              &err)) {
      ReplyHostError(
          *result,
          !err.code.empty()
              ? err
              : MakeHostError("TRAY_UPDATE_FAILED", "System tray update failed",
                              "System tray controller is unavailable",
                              "Restart Bistre and retry."));
      return;
    }
    result->Success(flutter::EncodableValue(true));
    return;
  }
  if (method == "speakTextAloud" && args != nullptr) {
    const std::wstring text = Utf8ToWide(GetStringArg(*args, "text"));
    if (text.empty()) {
      result->Success(flutter::EncodableValue(true));
      return;
    }
    if (HostMedia* media = ctx.peek_media ? ctx.peek_media() : nullptr) {
      media->Stop();
    }
    if (ctx.start_speech) {
      ctx.start_speech(text, std::move(result));
      return;
    }
    ReplyHostError(*result,
                   MakeHostError("SPEECH_UNAVAILABLE", "Speech synthesis failed",
                                 "Host speech bridge is unavailable",
                                 "Restart Bistre and retry."));
    return;
  }
  if (method == "stopAudioPlayback") {
    if (HostMedia* media = ctx.peek_media ? ctx.peek_media() : nullptr) {
      media->Stop();
    }
    if (HostSpeech* speech = ctx.peek_speech ? ctx.peek_speech() : nullptr) {
      speech->StopSpeaking();
    }
    if (ctx.cancel_pending_speech) ctx.cancel_pending_speech();
    result->Success(flutter::EncodableValue(true));
    return;
  }
  if (method == "setTrayLabels" && args != nullptr) {
    if (ctx.tray != nullptr) {
      ctx.tray->SetLabels(Utf8ToWide(GetStringArg(*args, "open")),
                          Utf8ToWide(GetStringArg(*args, "quit")));
    }
    result->Success(flutter::EncodableValue(true));
    return;
  }
  if (method == "playMediaFile" && args != nullptr) {
    HostMedia* media = ctx.ensure_media ? ctx.ensure_media() : nullptr;
    if (media == nullptr) {
      ReplyHostError(*result,
                     MakeHostError("MEDIA_SHUTDOWN", "Media playback failed",
                                   "Host media controller is shutting down",
                                   "Retry after the window finishes starting."));
      return;
    }
    HostError err;
    ReplyBoolOrError(
        media->Play(ctx.hwnd, Utf8ToWide(GetStringArg(*args, "path")),
                    Utf8ToWide(GetStringArg(*args, "title")),
                    GetBoolArg(*args, "video", false), &err),
        err, *result);
    return;
  }
  if (method == "computerUse" && args != nullptr) {
    result->Success(flutter::EncodableValue(ExecuteWindowsComputerUse(*args)));
    return;
  }

  result->NotImplemented();
}
