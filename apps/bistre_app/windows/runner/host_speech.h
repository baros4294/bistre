#ifndef RUNNER_HOST_SPEECH_H_
#define RUNNER_HOST_SPEECH_H_

#include <windows.h>

#include <condition_variable>
#include <cstdint>
#include <mutex>
#include <string>
#include <thread>

// Listens on the default microphone with the SAPI dictation grammar until one phrase is heard,
// `cancel` is set, or the idle/safety limit passes; returns the words heard or a
// `__bistre_status:<code>` sentinel. Serialized so concurrent calls never overlap.
std::wstring DictateOnce(HANDLE cancel);

// Owns serialized SAPI worker threads for system TTS (`ISpVoice`) and microphone dictation
// (`ISpInprocRecognizer`) so stop/restart calls never contend, overlap, or re-enter COM STA on
// the Flutter UI thread, and long utterances are never cut off by an arbitrary timeout cap.
class HostSpeech {
 public:
  HostSpeech(HWND notify_hwnd, UINT tts_done_msg, UINT dictation_done_msg);
  ~HostSpeech();
  HostSpeech(const HostSpeech&) = delete;
  HostSpeech& operator=(const HostSpeech&) = delete;

  // Cancels any active speech and queues `text`; returns a non-zero generation token matched
  // against `tts_done_msg` (`WPARAM = generation`, `LPARAM = 1` on success, `0` on failure).
  uint32_t Speak(const std::wstring& text);
  void StopSpeaking();

  // Starts one dictation session on the serialized worker; returns false if a session is
  // currently active or still tearing down so overlapping recognition sessions never start.
  bool StartDictation(uint32_t* out_generation);
  void StopDictation();
  bool IsDictationBusy() const;
  // Signals any active dictation to stop and waits up to `timeout_ms` for SAPI teardown to
  // release the audio input device before raw waveIn capture opens it.
  void StopDictationAndWait(DWORD timeout_ms);

  void Shutdown();

 private:
  void TtsWorkerLoop();
  void DictationWorkerLoop();

  HWND notify_hwnd_ = nullptr;
  UINT tts_done_msg_ = 0;
  UINT dictation_done_msg_ = 0;

  mutable std::mutex tts_mutex_;
  std::condition_variable tts_cv_;
  HANDLE tts_cancel_event_ = nullptr;
  std::thread tts_thread_;
  bool tts_thread_started_ = false;
  bool tts_shutdown_ = false;
  uint32_t tts_generation_ = 0;
  bool tts_has_pending_ = false;
  uint32_t tts_pending_gen_ = 0;
  std::wstring tts_pending_text_;

  mutable std::mutex dictation_mutex_;
  std::condition_variable dictation_cv_;
  std::condition_variable dictation_idle_cv_;
  HANDLE dictation_cancel_event_ = nullptr;
  std::thread dictation_thread_;
  bool dictation_thread_started_ = false;
  bool dictation_shutdown_ = false;
  bool dictation_in_call_ = false;
  bool dictation_pending_ = false;
  uint32_t dictation_generation_ = 0;
  uint32_t dictation_pending_gen_ = 0;
};

#endif  // RUNNER_HOST_SPEECH_H_
