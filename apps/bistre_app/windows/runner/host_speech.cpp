#include "host_speech.h"

#include <sapi.h>

#include <utility>

namespace {

constexpr DWORD kTtsStatusPollMs = 250;

bool IsEventSignaled(HANDLE event_handle) {
  return event_handle != nullptr &&
         WaitForSingleObject(event_handle, 0) == WAIT_OBJECT_0;
}

bool CreateConfiguredVoice(ISpVoice** out_voice, HostError* out_error) {
  if (out_voice == nullptr) return false;
  *out_voice = nullptr;
  ScopedComPtr<ISpVoice> created;
  HRESULT hr = CoCreateInstance(CLSID_SpVoice, nullptr, CLSCTX_ALL,
                                IID_PPV_ARGS(&created.ptr));
  if (FAILED(hr) || created.ptr == nullptr) {
    if (out_error != nullptr) {
      *out_error = MakeHResultError(
          "SPEECH_VOICE_CREATE_FAILED", "Speech synthesis failed",
          "CoCreateInstance(CLSID_SpVoice)", FAILED(hr) ? hr : E_POINTER,
          "Verify a Windows SAPI voice is installed in Speech settings.");
    }
    return false;
  }
  const ULONGLONG interest = SPFEI(SPEI_END_INPUT_STREAM);
  hr = created.ptr->SetInterest(interest, interest);
  if (FAILED(hr)) {
    if (out_error != nullptr) {
      *out_error = MakeHResultError(
          "SPEECH_VOICE_CONFIG_FAILED", "Speech synthesis failed",
          "ISpVoice::SetInterest", hr,
          "Restart the Windows Audio service and retry.");
    }
    return false;
  }
  hr = created.ptr->SetNotifyWin32Event();
  if (FAILED(hr)) {
    if (out_error != nullptr) {
      *out_error = MakeHResultError(
          "SPEECH_VOICE_CONFIG_FAILED", "Speech synthesis failed",
          "ISpVoice::SetNotifyWin32Event", hr,
          "Restart the Windows Audio service and retry.");
    }
    return false;
  }
  *out_voice = created.ReleaseOwnership();
  return true;
}

bool DrainVoiceEvents(ISpVoice* voice, ULONG target_stream) {
  if (voice == nullptr) return false;
  bool ended = false;
  SPEVENT event{};
  ULONG fetched = 0;
  while (SUCCEEDED(voice->GetEvents(1, &event, &fetched)) && fetched == 1) {
    if (event.eEventId == SPEI_END_INPUT_STREAM &&
        (target_stream == 0 || event.ulStreamNum == target_stream)) {
      ended = true;
    }
    if (event.elParamType == SPET_LPARAM_IS_OBJECT && event.lParam != 0) {
      reinterpret_cast<IUnknown*>(event.lParam)->Release();
    }
  }
  return ended;
}

void PurgeVoice(ISpVoice* voice) {
  if (voice == nullptr) return;
  voice->Speak(nullptr, SPF_ASYNC | SPF_PURGEBEFORESPEAK, nullptr);
  DrainVoiceEvents(voice, 0);
}

bool IsVoiceStreamDone(ISpVoice* voice, ULONG stream_num) {
  if (voice == nullptr) return true;
  SPVOICESTATUS status{};
  if (FAILED(voice->GetStatus(&status, nullptr))) {
    return true;
  }
  return status.dwRunningState == SPRS_DONE &&
         status.ulCurrentStream >= stream_num;
}

}  // namespace

HostSpeech::HostSpeech(CompletionCallback on_done)
    : on_done_(std::move(on_done)) {
  tts_cancel_event_ = CreateEventW(nullptr, TRUE, FALSE, nullptr);
}

HostSpeech::~HostSpeech() {
  Shutdown();
}

uint32_t HostSpeech::Speak(const std::wstring& text, HostError* out_error) {
  uint32_t gen = 0;
  {
    std::lock_guard<std::mutex> lock(tts_mutex_);
    if (tts_shutdown_) {
      if (out_error != nullptr) {
        *out_error = MakeHostError("SPEECH_SHUTDOWN", "Speech synthesis failed",
                                   "The host speech worker is shutting down",
                                   "Retry after the window finishes starting.");
      }
      return 0;
    }
    if (tts_cancel_event_ == nullptr) {
      if (out_error != nullptr) {
        *out_error = MakeWin32Error(
            "SPEECH_EVENT_FAILED", "Speech synthesis failed",
            "CreateEventW(tts_cancel_event)", GetLastError(),
            "Restart Bistre to recreate the speech worker.");
      }
      return 0;
    }
    if (!tts_thread_started_) {
      tts_thread_started_ = true;
      tts_thread_ = std::thread([this]() { TtsWorkerLoop(); });
    }
    gen = ++tts_generation_;
    if (gen == 0) {
      gen = ++tts_generation_;
    }
    tts_has_pending_ = true;
    tts_pending_gen_ = gen;
    tts_pending_text_ = text;
    SetEvent(tts_cancel_event_);
  }
  tts_cv_.notify_one();
  return gen;
}

void HostSpeech::StopSpeaking() {
  {
    std::lock_guard<std::mutex> lock(tts_mutex_);
    ++tts_generation_;
    tts_has_pending_ = false;
    tts_pending_text_.clear();
    if (tts_cancel_event_ != nullptr) {
      SetEvent(tts_cancel_event_);
    }
  }
  tts_cv_.notify_one();
}

void HostSpeech::Shutdown() {
  {
    std::lock_guard<std::mutex> lock(tts_mutex_);
    tts_shutdown_ = true;
    ++tts_generation_;
    tts_has_pending_ = false;
    tts_pending_text_.clear();
    if (tts_cancel_event_ != nullptr) {
      SetEvent(tts_cancel_event_);
    }
  }
  tts_cv_.notify_all();
  if (tts_thread_.joinable()) {
    tts_thread_.join();
  }
  if (tts_cancel_event_ != nullptr) {
    CloseHandle(tts_cancel_event_);
    tts_cancel_event_ = nullptr;
  }
}

void HostSpeech::TtsWorkerLoop() {
  const HRESULT com_hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
  ISpVoice* voice = nullptr;

  while (true) {
    uint32_t gen = 0;
    std::wstring text;
    {
      std::unique_lock<std::mutex> lock(tts_mutex_);
      tts_cv_.wait(lock,
                   [this]() { return tts_shutdown_ || tts_has_pending_; });
      if (tts_shutdown_) {
        break;
      }
      gen = tts_pending_gen_;
      text = std::move(tts_pending_text_);
      tts_has_pending_ = false;
      if (gen != tts_generation_) {
        continue;
      }
      ResetEvent(tts_cancel_event_);
    }

    if (FAILED(com_hr)) {
      if (on_done_) {
        on_done_(gen, false,
                 MakeHResultError(
                     "SPEECH_COM_INIT_FAILED", "Speech synthesis failed",
                     "CoInitializeEx(COINIT_MULTITHREADED)", com_hr,
                     "Restart Bistre and check Windows Audio health."));
      }
      continue;
    }
    HostError voice_error;
    if (voice == nullptr && !CreateConfiguredVoice(&voice, &voice_error)) {
      if (on_done_) on_done_(gen, false, std::move(voice_error));
      continue;
    }

    DrainVoiceEvents(voice, 0);
    ULONG stream_num = 0;
    HRESULT hr = voice->Speak(
        text.c_str(), SPF_ASYNC | SPF_PURGEBEFORESPEAK | SPF_IS_NOT_XML,
        &stream_num);
    if (FAILED(hr)) {
      // Recreate ISpVoice once if an audio endpoint hot-plug invalidated the COM voice.
      PurgeVoice(voice);
      voice->Release();
      voice = nullptr;
      if (CreateConfiguredVoice(&voice, &voice_error)) {
        hr = voice->Speak(
            text.c_str(), SPF_ASYNC | SPF_PURGEBEFORESPEAK | SPF_IS_NOT_XML,
            &stream_num);
      }
    }
    if (FAILED(hr) || voice == nullptr) {
      if (on_done_) {
        HostError speak_err =
            !voice_error.code.empty()
                ? std::move(voice_error)
                : MakeHResultError(
                      "SPEECH_SPEAK_FAILED", "Speech synthesis failed",
                      "ISpVoice::Speak", FAILED(hr) ? hr : E_FAIL,
                      "Check that a default audio output device is active.");
        on_done_(gen, false, std::move(speak_err));
      }
      continue;
    }

    HANDLE notify = voice->GetNotifyEventHandle();
    bool finished = false;
    bool cancelled = false;
    std::optional<HostError> wait_error;
    while (!finished && !cancelled) {
      if (notify != nullptr && notify != INVALID_HANDLE_VALUE) {
        HANDLE waits[2] = {notify, tts_cancel_event_};
        const DWORD wait_res =
            WaitForMultipleObjects(2, waits, FALSE, kTtsStatusPollMs);
        if (wait_res == WAIT_OBJECT_0) {
          if (DrainVoiceEvents(voice, stream_num)) {
            finished = true;
          }
        } else if (wait_res == WAIT_OBJECT_0 + 1) {
          cancelled = true;
          PurgeVoice(voice);
        } else if (wait_res == WAIT_TIMEOUT) {
          if (IsEventSignaled(tts_cancel_event_)) {
            cancelled = true;
            PurgeVoice(voice);
          } else if (IsVoiceStreamDone(voice, stream_num)) {
            finished = true;
          }
        } else {
          wait_error = MakeWin32Error(
              "SPEECH_WAIT_FAILED", "Speech synthesis failed",
              "WaitForMultipleObjects(SAPI notify)", GetLastError(),
              "Retry playback or check the audio output device.");
          break;
        }
      } else {
        const DWORD wait_res =
            WaitForSingleObject(tts_cancel_event_, kTtsStatusPollMs);
        if (wait_res == WAIT_OBJECT_0) {
          cancelled = true;
          PurgeVoice(voice);
        } else if (wait_res == WAIT_TIMEOUT) {
          if (IsVoiceStreamDone(voice, stream_num)) {
            finished = true;
          }
        } else {
          wait_error = MakeWin32Error(
              "SPEECH_WAIT_FAILED", "Speech synthesis failed",
              "WaitForSingleObject(tts_cancel_event)", GetLastError(),
              "Retry playback or restart Bistre.");
          break;
        }
      }
    }

    if (!cancelled && on_done_) {
      on_done_(gen, finished, std::move(wait_error));
    }
  }

  if (voice != nullptr) {
    PurgeVoice(voice);
    voice->Release();
    voice = nullptr;
  }
  if (SUCCEEDED(com_hr)) {
    CoUninitialize();
  }
}
