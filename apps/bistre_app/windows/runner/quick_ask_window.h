#ifndef RUNNER_QUICK_ASK_WINDOW_H_
#define RUNNER_QUICK_ASK_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/encodable_value.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <functional>
#include <memory>
#include <string>

#include "win32_window.h"

class HostAudioChannel;

// Dedicated always-on-top floating Quick Ask mini-window on Windows.
// Hosts its own FlutterViewController (`--quick-ask` entrypoint arg) without disturbing
// the main FlutterWindow's position, z-order, or tray state.
class QuickAskWindow : public Win32Window {
 public:
  QuickAskWindow(
      const flutter::DartProject& base_project,
      std::function<void(const std::string& thread_id)> on_open_in_main,
      std::function<bool(const flutter::EncodableMap& payload)> on_send_to_main,
      std::function<HostAudioChannel*()> ensure_audio_channel);
  ~QuickAskWindow() override;

  // Brings the floating mini-window to the foreground (always-on-top) with keyboard focus.
  void ShowOverlay();
  // Hides the mini-window and returns focus to the previously active application.
  void HideOverlay();
  void SetPinned(bool pinned);
  void PrepareShutdown();

 protected:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  void RegisterHostChannel();
  void HandleHostCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);
  void EmitBoundsChanged();

  flutter::DartProject project_;
  std::function<void(const std::string& thread_id)> on_open_in_main_;
  std::function<bool(const flutter::EncodableMap& payload)> on_send_to_main_;
  std::function<HostAudioChannel*()> ensure_audio_channel_;
  HostAudioChannel* audio_channel_ = nullptr;
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> host_channel_;
  HWND file_drop_hwnd_ = nullptr;
  int suppress_auto_hide_depth_ = 0;
  bool pinned_ = false;
  bool first_frame_ready_ = false;
  bool pending_show_ = false;
  bool shutting_down_ = false;
};

#endif  // RUNNER_QUICK_ASK_WINDOW_H_
