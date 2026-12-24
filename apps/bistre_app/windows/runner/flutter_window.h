#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/encodable_value.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <mmsystem.h>

#include <cstdint>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

#include "host_media.h"
#include "host_speech.h"
#include "quick_ask_window.h"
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
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

 protected:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  void RegisterDesktopHostChannel();
  void EmitWindowBoundsChanged();
  void EnsureTrayIcon(bool enable);
  void ShowTrayBalloon(const std::wstring& title, const std::wstring& body,
                       bool play_sound = false, bool critical = false);
  void HandleDesktopHostCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);
  bool StartMicCapture();
  void StopMicCapture();
  void DrainMicChunks();
  // Plays a WAV after the ones already queued, so streamed chunks never cut each other off.
  // When `wait_result` is non-null, it completes once this chunk finishes playing or stops.
  bool QueueWav(
      const std::vector<uint8_t>& wav,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> wait_result);
  void ReapCompletedPlayChunks(const WAVEHDR* done_hdr, bool close_if_idle);
  void HandleWaveOutClosed();
  void StopPlayback();
  // The system voice (SAPI) reads text; the call completes when it finishes or is stopped.
  void SpeakText(const std::wstring& text,
                 std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);
  void StopSpeaking();
  void FinishSpeaking(WPARAM generation, bool ok);
  // One dictation at a time on a serialized worker thread; overlapping starts are refused
  // while a session is active or stopping.
  void StartDictation(
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);
  void StopDictation();
  void CancelDictation();
  void FinishDictation(WPARAM generation, std::wstring* text);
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
  bool has_shown_ = false;
  // Open maximized by default on first launch until saved bounds say otherwise.
  bool pending_maximized_ = true;
  bool tray_hidden_maximized_ = true;
  bool has_tray_placement_ = false;
  WINDOWPLACEMENT tray_placement_{};
  bool tray_enabled_ = false;
  UINT taskbar_created_msg_ = 0;
  UINT activate_instance_msg_ = 0;
  bool shutting_down_ = false;

  // The Flutter view accepts dropped files while this is set (`RegisterFileDrop`).
  HWND file_drop_hwnd_ = nullptr;
  HWND paste_subclass_hwnd_ = nullptr;
  bool swallow_synth_v_keyup_ = false;
  bool tray_icon_added_ = false;
  // The icon was added only to show a notification; it goes when the balloon closes.
  bool tray_for_balloon_only_ = false;
  // Originating thread ID for the active tray balloon notification (empty if none).
  std::string last_notification_thread_id_;
  // Tray menu labels from the app's catalog; Quit closes for real instead of hiding.
  std::wstring tray_quick_ask_label_ = L"Quick Ask";
  std::wstring tray_open_label_ = L"Bistre";
  std::wstring tray_quit_label_;
  bool quitting_ = false;
  std::unique_ptr<QuickAskWindow> quick_ask_window_;
  void ShowTrayMenu();
  void RestoreFromTray();
  void ShowQuickAskWindow();
  void OpenFromQuickAsk(const std::string& thread_id);
  bool SendToMainFromQuickAsk(const flutter::EncodableMap& payload);
  struct PlayChunk {
    WAVEHDR hdr{};
    std::vector<uint8_t> pcm;
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> completion;
  };
  HWAVEOUT wave_out_ = nullptr;
  WAVEFORMATEX out_format_{};
  std::vector<std::unique_ptr<PlayChunk>> play_queue_;
  uint32_t active_speech_generation_ = 0;
  std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> pending_speech_;
  std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> pending_dictation_;
  uint32_t dictation_generation_ = 0;
  HWAVEIN wave_in_ = nullptr;
  WAVEHDR wave_hdrs_[2]{};
  std::vector<uint8_t> wave_bufs_[2];
  std::mutex mic_mutex_;
  std::vector<std::vector<uint8_t>> mic_queue_;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
