#include "host_speech.h"

#include <sapi.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdio>
#include <utility>

#include "utils.h"

namespace {

// Wait for speech activity before timing out a silent mic, while allowing long answers up to
// the hard safety bound without cutting them off at 12 seconds.
constexpr ULONGLONG kDictationIdleTimeoutMs = 30000;
constexpr ULONGLONG kDictationMaxDurationMs = 300000;
constexpr ULONGLONG kDictationStopFlushMs = 500;
constexpr DWORD kTtsStatusPollMs = 250;

std::atomic<bool> g_dictation_running{false};

struct ScopedDictationGuard {
  bool acquired = false;
  ScopedDictationGuard() { acquired = !g_dictation_running.exchange(true); }
  ~ScopedDictationGuard() {
    if (acquired) {
      g_dictation_running.store(false);
    }
  }
};

void DrainRecoEvents(ISpRecoContext* context,
                     std::wstring* heard,
                     std::wstring* hypothesis,
                     bool* stream_ended,
                     bool* had_activity) {
  if (context == nullptr) return;
  SPEVENT event{};
  ULONG fetched = 0;
  while (SUCCEEDED(context->GetEvents(1, &event, &fetched)) && fetched == 1) {
    if (event.eEventId == SPEI_END_SR_STREAM && stream_ended != nullptr) {
      *stream_ended = true;
    } else if (event.eEventId == SPEI_SOUND_START ||
               event.eEventId == SPEI_PHRASE_START) {
      if (had_activity != nullptr) *had_activity = true;
    } else if ((event.eEventId == SPEI_RECOGNITION ||
                event.eEventId == SPEI_HYPOTHESIS) &&
               event.elParamType == SPET_LPARAM_IS_OBJECT &&
               event.lParam != 0) {
      auto* result = reinterpret_cast<ISpRecoResult*>(event.lParam);
      if (had_activity != nullptr) *had_activity = true;
      LPWSTR text = nullptr;
      if (SUCCEEDED(result->GetText(static_cast<ULONG>(SP_GETWHOLEPHRASE),
                                    static_cast<ULONG>(SP_GETWHOLEPHRASE), TRUE,
                                    &text, nullptr)) &&
          text != nullptr) {
        if (*text != L'\0') {
          if (event.eEventId == SPEI_RECOGNITION && heard != nullptr &&
              heard->empty()) {
            *heard = text;
          } else if (event.eEventId == SPEI_HYPOTHESIS &&
                     hypothesis != nullptr) {
            *hypothesis = text;
          }
        }
        CoTaskMemFree(text);
      }
    }
    if (event.elParamType == SPET_LPARAM_IS_OBJECT && event.lParam != 0) {
      reinterpret_cast<IUnknown*>(event.lParam)->Release();
    }
  }
}

bool IsEventSignaled(HANDLE event_handle) {
  return event_handle != nullptr &&
         WaitForSingleObject(event_handle, 0) == WAIT_OBJECT_0;
}

bool CreateConfiguredVoice(ISpVoice** out_voice) {
  if (out_voice == nullptr) return false;
  *out_voice = nullptr;
  ISpVoice* created = nullptr;
  if (FAILED(CoCreateInstance(CLSID_SpVoice, nullptr, CLSCTX_ALL,
                              IID_PPV_ARGS(&created))) ||
      created == nullptr) {
    return false;
  }
  const ULONGLONG interest = SPFEI(SPEI_END_INPUT_STREAM);
  if (FAILED(created->SetInterest(interest, interest)) ||
      FAILED(created->SetNotifyWin32Event())) {
    created->Release();
    return false;
  }
  *out_voice = created;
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

std::wstring MakeMicUnavailableStatus(const char* step, HRESULT hr) {
  const std::string detail =
      bistre_audio::FormatErrorCode(step, static_cast<uint32_t>(hr));
  const std::string line = "[bistre][win-speech] " + detail + "\n";
  ::OutputDebugStringA(line.c_str());
  std::fprintf(stderr, "%s", line.c_str());
  return L"__bistre_status:mic_unavailable:" + Utf8ToWide(detail);
}

}  // namespace

std::wstring DictateOnce(HANDLE cancel) {
  if (IsEventSignaled(cancel)) {
    return L"__bistre_status:cancelled";
  }
  ScopedDictationGuard guard;
  if (!guard.acquired) {
    return L"__bistre_status:mic_unavailable:dictation_busy";
  }
  const HRESULT com_hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
  if (FAILED(com_hr) && com_hr != RPC_E_CHANGED_MODE) {
    return MakeMicUnavailableStatus("Sapi.CoInitializeEx", com_hr);
  }
  const bool should_uninit = SUCCEEDED(com_hr);

  ISpRecognizer* recognizer = nullptr;
  ISpObjectTokenCategory* category = nullptr;
  ISpObjectToken* mic = nullptr;
  ISpRecoContext* context = nullptr;
  ISpRecoGrammar* grammar = nullptr;
  LPWSTR mic_id = nullptr;
  bool dictation_loaded = false;
  bool dictation_active = false;

  const ULONGLONG interest =
      SPFEI(SPEI_RECOGNITION) | SPFEI(SPEI_HYPOTHESIS) |
      SPFEI(SPEI_END_SR_STREAM) | SPFEI(SPEI_SOUND_START) |
      SPFEI(SPEI_PHRASE_START);

  // Keep the in-proc recognizer inactive while configuring audio input, context,
  // and grammar so microphone capture never races setup.
  const char* failed_step = nullptr;
  HRESULT hr = S_OK;
  auto check = [&](const char* step, HRESULT call_hr) -> bool {
    if (SUCCEEDED(call_hr)) return true;
    failed_step = step;
    hr = call_hr;
    return false;
  };
  const bool ready =
      check("Sapi.CreateRecognizer",
            CoCreateInstance(CLSID_SpInprocRecognizer, nullptr,
                             CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&recognizer))) &&
      check("Sapi.SetInactive", recognizer->SetRecoState(SPRST_INACTIVE)) &&
      check("Sapi.CreateCategory",
            CoCreateInstance(CLSID_SpObjectTokenCategory, nullptr, CLSCTX_ALL,
                             IID_PPV_ARGS(&category))) &&
      check("Sapi.SetAudioInCategory", category->SetId(SPCAT_AUDIOIN, FALSE)) &&
      check("Sapi.GetDefaultMicId", category->GetDefaultTokenId(&mic_id)) &&
      check("Sapi.CreateMicToken",
            CoCreateInstance(CLSID_SpObjectToken, nullptr, CLSCTX_ALL,
                             IID_PPV_ARGS(&mic))) &&
      check("Sapi.SetMicId", mic->SetId(nullptr, mic_id, FALSE)) &&
      check("Sapi.SetInput", recognizer->SetInput(mic, TRUE)) &&
      check("Sapi.CreateContext", recognizer->CreateRecoContext(&context)) &&
      check("Sapi.SetNotifyEvent", context->SetNotifyWin32Event()) &&
      check("Sapi.SetInterest", context->SetInterest(interest, interest)) &&
      check("Sapi.CreateGrammar", context->CreateGrammar(1, &grammar)) &&
      check("Sapi.LoadDictation", grammar->LoadDictation(nullptr, SPLO_STATIC));
  if (ready) {
    dictation_loaded = true;
  }

  std::wstring outcome;
  if (!ready) {
    outcome = MakeMicUnavailableStatus(
        failed_step != nullptr ? failed_step : "Sapi.Init", hr);
  } else if (IsEventSignaled(cancel)) {
    outcome = L"__bistre_status:cancelled";
  } else {
    DrainRecoEvents(context, nullptr, nullptr, nullptr, nullptr);
    const bool started =
        check("Sapi.SetDictationActive",
              grammar->SetDictationState(SPRS_ACTIVE)) &&
        check("Sapi.SetRecoActive", recognizer->SetRecoState(SPRST_ACTIVE));
    if (!started) {
      outcome = MakeMicUnavailableStatus(
          failed_step != nullptr ? failed_step : "Sapi.Start", hr);
    } else {
      dictation_active = true;
      std::wstring heard;
      std::wstring hypothesis;
      bool stream_ended = false;
      bool cancelled = false;
      HANDLE notify = context->GetNotifyEventHandle();
      if (notify == nullptr || notify == INVALID_HANDLE_VALUE) {
        outcome = MakeMicUnavailableStatus("Sapi.GetNotifyEvent", E_HANDLE);
      } else {
        const ULONGLONG start_ms = GetTickCount64();
        const ULONGLONG hard_deadline = start_ms + kDictationMaxDurationMs;
        ULONGLONG idle_deadline = start_ms + kDictationIdleTimeoutMs;
        HANDLE waits[2] = {notify, cancel};
        const DWORD count = cancel != nullptr ? 2 : 1;
        while (heard.empty() && !stream_ended) {
          const ULONGLONG now = GetTickCount64();
          const ULONGLONG deadline = (std::min)(hard_deadline, idle_deadline);
          if (now >= deadline) break;
          const DWORD remaining = static_cast<DWORD>(deadline - now);
          const DWORD wait_res =
              WaitForMultipleObjects(count, waits, FALSE, remaining);
          if (wait_res == WAIT_OBJECT_0) {
            bool had_activity = false;
            DrainRecoEvents(context, &heard, &hypothesis, &stream_ended,
                            &had_activity);
            if (had_activity) {
              idle_deadline = GetTickCount64() + kDictationIdleTimeoutMs;
            }
          } else if (wait_res == WAIT_OBJECT_0 + 1) {
            cancelled = true;
            grammar->SetDictationState(SPRS_INACTIVE);
            dictation_active = false;
            DrainRecoEvents(context, &heard, &hypothesis, &stream_ended,
                            nullptr);
            // Allow SAPI to deliver a pending final recognition after deactivation.
            const ULONGLONG flush_deadline =
                GetTickCount64() + kDictationStopFlushMs;
            while (heard.empty() && !stream_ended) {
              const ULONGLONG flush_now = GetTickCount64();
              if (flush_now >= flush_deadline) break;
              const DWORD flush_wait =
                  static_cast<DWORD>(flush_deadline - flush_now);
              if (WaitForSingleObject(notify, flush_wait) != WAIT_OBJECT_0) {
                break;
              }
              DrainRecoEvents(context, &heard, &hypothesis, &stream_ended,
                              nullptr);
            }
            break;
          } else {
            break;
          }
        }
        if (!heard.empty()) {
          outcome = heard;
        } else if (!hypothesis.empty()) {
          // Keep partial hypothesis when a blank final recognition or early stop arrives.
          outcome = hypothesis;
        } else if (cancelled) {
          outcome = L"__bistre_status:cancelled";
        } else {
          outcome = L"__bistre_status:no_speech";
        }
      }
    }
  }

  // Stop grammar and purge buffered audio before releasing COM objects so SAPI
  // teardown does not stall waiting on the audio capture thread.
  if (grammar != nullptr) {
    if (dictation_active) {
      grammar->SetDictationState(SPRS_INACTIVE);
    }
    if (dictation_loaded) {
      grammar->UnloadDictation();
    }
  }
  if (recognizer != nullptr) {
    recognizer->SetRecoState(SPRST_INACTIVE_WITH_PURGE);
    recognizer->SetInput(nullptr, FALSE);
  }
  DrainRecoEvents(context, nullptr, nullptr, nullptr, nullptr);

  if (grammar != nullptr) grammar->Release();
  if (context != nullptr) context->Release();
  if (mic != nullptr) mic->Release();
  if (mic_id != nullptr) CoTaskMemFree(mic_id);
  if (category != nullptr) category->Release();
  if (recognizer != nullptr) recognizer->Release();
  if (should_uninit) {
    CoUninitialize();
  }
  return outcome;
}

HostSpeech::HostSpeech(HWND notify_hwnd,
                       UINT tts_done_msg,
                       UINT dictation_done_msg)
    : notify_hwnd_(notify_hwnd),
      tts_done_msg_(tts_done_msg),
      dictation_done_msg_(dictation_done_msg) {
  tts_cancel_event_ = CreateEventW(nullptr, TRUE, FALSE, nullptr);
  dictation_cancel_event_ = CreateEventW(nullptr, TRUE, FALSE, nullptr);
}

HostSpeech::~HostSpeech() {
  Shutdown();
}

uint32_t HostSpeech::Speak(const std::wstring& text) {
  uint32_t gen = 0;
  {
    std::lock_guard<std::mutex> lock(tts_mutex_);
    if (tts_shutdown_ || tts_cancel_event_ == nullptr) {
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

bistre_audio::DictationStartStatus HostSpeech::StartDictation(
    uint32_t* out_generation) {
  if (out_generation == nullptr) {
    return bistre_audio::DictationStartStatus::kShutdown;
  }
  uint32_t gen = 0;
  {
    std::lock_guard<std::mutex> lock(dictation_mutex_);
    if (dictation_shutdown_ || dictation_cancel_event_ == nullptr) {
      return bistre_audio::DictationStartStatus::kShutdown;
    }
    const auto status = dictation_sm_.BeginStart(&gen);
    if (status != bistre_audio::DictationStartStatus::kStarted) {
      return status;
    }
    if (!dictation_thread_started_) {
      dictation_thread_started_ = true;
      dictation_thread_ = std::thread([this]() { DictationWorkerLoop(); });
    }
    ResetEvent(dictation_cancel_event_);
  }
  *out_generation = gen;
  dictation_cv_.notify_one();
  return bistre_audio::DictationStartStatus::kStarted;
}

void HostSpeech::StopDictation() {
  bistre_audio::DictationStopResult stop_res{};
  bool idle_now = false;
  {
    std::lock_guard<std::mutex> lock(dictation_mutex_);
    stop_res = dictation_sm_.RequestStop();
    idle_now = !dictation_sm_.IsBusy();
    if (dictation_cancel_event_ != nullptr) {
      SetEvent(dictation_cancel_event_);
    }
  }
  if (stop_res.was_pending && notify_hwnd_ != nullptr) {
    auto* cancelled = new std::wstring(L"__bistre_status:cancelled");
    if (!PostMessageW(notify_hwnd_, dictation_done_msg_,
                      static_cast<WPARAM>(stop_res.cancelled_generation),
                      reinterpret_cast<LPARAM>(cancelled))) {
      delete cancelled;
    }
  }
  if (idle_now) {
    dictation_idle_cv_.notify_all();
  }
  dictation_cv_.notify_one();
}

bool HostSpeech::IsDictationBusy() const {
  std::lock_guard<std::mutex> lock(dictation_mutex_);
  return dictation_sm_.IsBusy();
}

void HostSpeech::StopDictationAndWait(DWORD timeout_ms) {
  StopDictation();
  std::unique_lock<std::mutex> lock(dictation_mutex_);
  if (!dictation_sm_.IsBusy()) {
    return;
  }
  dictation_idle_cv_.wait_for(
      lock, std::chrono::milliseconds(timeout_ms),
      [this]() { return !dictation_sm_.IsBusy(); });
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

  {
    std::lock_guard<std::mutex> lock(dictation_mutex_);
    dictation_shutdown_ = true;
    dictation_sm_.Shutdown();
    if (dictation_cancel_event_ != nullptr) {
      SetEvent(dictation_cancel_event_);
    }
  }
  dictation_cv_.notify_all();
  if (dictation_thread_.joinable()) {
    dictation_thread_.join();
  }
  if (dictation_cancel_event_ != nullptr) {
    CloseHandle(dictation_cancel_event_);
    dictation_cancel_event_ = nullptr;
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
      PostMessageW(notify_hwnd_, tts_done_msg_, static_cast<WPARAM>(gen), 0);
      continue;
    }
    if (voice == nullptr && !CreateConfiguredVoice(&voice)) {
      PostMessageW(notify_hwnd_, tts_done_msg_, static_cast<WPARAM>(gen), 0);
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
      if (CreateConfiguredVoice(&voice)) {
        hr = voice->Speak(
            text.c_str(), SPF_ASYNC | SPF_PURGEBEFORESPEAK | SPF_IS_NOT_XML,
            &stream_num);
      }
    }
    if (FAILED(hr) || voice == nullptr) {
      PostMessageW(notify_hwnd_, tts_done_msg_, static_cast<WPARAM>(gen), 0);
      continue;
    }

    HANDLE notify = voice->GetNotifyEventHandle();
    bool finished = false;
    bool cancelled = false;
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
          break;
        }
      } else {
        if (WaitForSingleObject(tts_cancel_event_, kTtsStatusPollMs) ==
            WAIT_OBJECT_0) {
          cancelled = true;
          PurgeVoice(voice);
        } else if (IsVoiceStreamDone(voice, stream_num)) {
          finished = true;
        }
      }
    }

    if (!cancelled) {
      PostMessageW(notify_hwnd_, tts_done_msg_, static_cast<WPARAM>(gen),
                   finished ? 1 : 0);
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

void HostSpeech::DictationWorkerLoop() {
  while (true) {
    uint32_t gen = 0;
    {
      std::unique_lock<std::mutex> lock(dictation_mutex_);
      dictation_cv_.wait(lock, [this]() {
        return dictation_shutdown_ ||
               dictation_sm_.State() ==
                   bistre_audio::DictationLifecycle::kPending;
      });
      if (dictation_shutdown_) {
        dictation_sm_.WorkerFinish();
        dictation_idle_cv_.notify_all();
        break;
      }
      if (!dictation_sm_.WorkerClaim(&gen)) {
        dictation_idle_cv_.notify_all();
        continue;
      }
    }

    auto* heard = new std::wstring(DictateOnce(dictation_cancel_event_));

    {
      std::lock_guard<std::mutex> lock(dictation_mutex_);
      dictation_sm_.WorkerFinish();
    }
    dictation_idle_cv_.notify_all();

    // The window owns the string once posted; a destroyed window frees it here.
    if (!PostMessageW(notify_hwnd_, dictation_done_msg_,
                      static_cast<WPARAM>(gen),
                      reinterpret_cast<LPARAM>(heard))) {
      delete heard;
    }
  }
}
