#ifndef RUNNER_HOST_DISPATCH_H_
#define RUNNER_HOST_DISPATCH_H_

#include <flutter/encodable_value.h>
#include <flutter/method_call.h>
#include <flutter/method_result.h>
#include <windows.h>

#include <atomic>
#include <functional>
#include <memory>
#include <string>

#include "host_error.h"

class HostMedia;
class HostSpeech;
class HostTray;

// Narrow host window surface exposed to the `bistre/desktop_host` dispatcher.
struct DesktopHostContext {
  HWND hwnd = nullptr;
  bool has_shown = false;
  bool* pending_maximized = nullptr;
  HostTray* tray = nullptr;
  std::shared_ptr<std::atomic<bool>> trim_pending;
  std::shared_ptr<std::atomic<bool>> host_alive;

  std::function<void(bool is_dark,
                     COLORREF caption,
                     COLORREF text,
                     COLORREF border)>
      apply_theme;
  std::function<void()> force_redraw;
  std::function<bool(std::function<void()> task)> post_platform_task;
  std::function<HostMedia*()> ensure_media;
  std::function<HostMedia*()> peek_media;
  std::function<HostSpeech*()> ensure_speech;
  std::function<HostSpeech*()> peek_speech;
  std::function<void(
      const std::wstring& text,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result)>
      start_speech;
  std::function<void()> cancel_pending_speech;
};

// Routes one `bistre/desktop_host` MethodChannel call and completes `result`.
void DispatchDesktopHostCall(
    DesktopHostContext& ctx,
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);

#endif  // RUNNER_HOST_DISPATCH_H_
