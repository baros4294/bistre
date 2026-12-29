#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/encodable_value.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <atomic>
#include <cstdint>
#include <memory>
#include <mutex>
#include <optional>
#include <string>

#include "host_error.h"
#include "host_media.h"
#include "host_speech.h"
#include "host_tray.h"
#include "win32_window.h"

// Returns empty string for the default data dir, or "_<16-hex>" for an isolated BISTRE_DATA_DIR.
const std::wstring& GetSingleInstanceScopeSuffix() noexcept;

// Scoped window property tagging Bistre's primary top-level HWND for single-instance activation.
const std::wstring& GetSingleInstanceWindowProp() noexcept;

// Registered custom Win32 message sent by a second launcher instance to focus and unhide
// the existing Bistre window for the same BISTRE_DATA_DIR scope.
UINT GetSingleInstanceActivateMessage() noexcept;

// A window hosting the Flutter view plus Bistre's native Win32 desktop host channel
// (Windows 11 DWM titlebar tinting, native IFileOpenDialog / IFileSaveDialog,
// ShellExecuteW folder opening, and multi-monitor-safe window bounds persistence).
class FlutterWindow : public Win32Window {
 public:
  explicit FlutterWindow(const flutter::DartProject& project,
                         bool headless_self_test = false);
  virtual ~FlutterWindow();

 protected:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window,
                         UINT const message,
                         WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  void RegisterDesktopHostChannel();
  HostMedia* EnsureMedia();
  HostSpeech* EnsureSpeech();
  void StartSpeech(
      const std::wstring& text,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);
  void ResolvePendingSpeech(uint32_t expected_gen,
                            bool ok,
                            bool any_gen = false);
  void EmitWindowBoundsChanged();
  void RestoreFromTray();
  void HandleDesktopHostCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);
  static LRESULT CALLBACK ChildPasteSubclassProc(HWND hwnd,
                                                 UINT message,
                                                 WPARAM wparam,
                                                 LPARAM lparam,
                                                 UINT_PTR subclass_id,
                                                 DWORD_PTR ref_data) noexcept;

  flutter::DartProject project_;
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> host_channel_;
  std::unique_ptr<HostMedia> media_;
  std::unique_ptr<HostSpeech> speech_;
  HostTray tray_;
  std::mutex speech_result_mutex_;
  uint32_t pending_speech_gen_ = 0;
  std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
      pending_speech_result_;
  uint32_t pending_speech_error_gen_ = 0;
  std::optional<HostError> pending_speech_error_;
  bool headless_self_test_ = false;
  bool has_shown_ = false;
  // Open maximized by default on first launch until saved bounds say otherwise.
  bool pending_maximized_ = true;
  UINT taskbar_created_msg_ = 0;
  UINT activate_instance_msg_ = 0;
  bool shutting_down_ = false;
  bool quitting_ = false;
  std::shared_ptr<std::atomic<bool>> trim_pending_;
  std::shared_ptr<std::atomic<bool>> host_alive_;

  // The Flutter view accepts dropped files while this is set (`RegisterFileDrop`).
  HWND file_drop_hwnd_ = nullptr;
  HWND paste_subclass_hwnd_ = nullptr;
  bool swallow_synth_v_keyup_ = false;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
