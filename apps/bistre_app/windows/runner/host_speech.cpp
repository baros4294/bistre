#include "host_speech.h"

#include <sapi.h>

namespace {

constexpr DWORD kDictationLimitMs = 12000;

void DrainRecoEvents(ISpRecoContext* context,
                     std::wstring* heard,
                     std::wstring* hypothesis,
                     bool* stream_ended) {
  if (context == nullptr) return;
  SPEVENT event{};
  ULONG fetched = 0;
  while (SUCCEEDED(context->GetEvents(1, &event, &fetched)) && fetched == 1) {
    auto* result = reinterpret_cast<ISpRecoResult*>(event.lParam);
    if (event.eEventId == SPEI_END_SR_STREAM && stream_ended != nullptr) {
      *stream_ended = true;
    } else if ((event.eEventId == SPEI_RECOGNITION ||
                event.eEventId == SPEI_HYPOTHESIS) &&
               result != nullptr) {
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
    if (event.elParamType == SPET_LPARAM_IS_OBJECT && result != nullptr) {
      result->Release();
    }
  }
}

bool IsCancelled(HANDLE cancel) {
  return cancel != nullptr && WaitForSingleObject(cancel, 0) == WAIT_OBJECT_0;
}

}  // namespace

std::wstring DictateOnce(HANDLE cancel) {
  if (IsCancelled(cancel)) {
    return L"__bistre_status:cancelled";
  }
  if (FAILED(CoInitializeEx(nullptr, COINIT_MULTITHREADED))) {
    return L"__bistre_status:mic_unavailable";
  }

  ISpRecognizer* recognizer = nullptr;
  ISpObjectTokenCategory* category = nullptr;
  ISpObjectToken* mic = nullptr;
  ISpRecoContext* context = nullptr;
  ISpRecoGrammar* grammar = nullptr;
  LPWSTR mic_id = nullptr;
  bool dictation_loaded = false;
  bool dictation_active = false;

  const ULONGLONG interest = SPFEI(SPEI_RECOGNITION) | SPFEI(SPEI_HYPOTHESIS) |
                             SPFEI(SPEI_END_SR_STREAM);

  // Follow PowerToys DictationSession: keep the in-proc recognizer inactive while
  // configuring audio input, context, and grammar so microphone capture never races setup.
  bool ready =
      SUCCEEDED(CoCreateInstance(CLSID_SpInprocRecognizer, nullptr,
                                 CLSCTX_INPROC_SERVER,
                                 IID_PPV_ARGS(&recognizer))) &&
      SUCCEEDED(recognizer->SetRecoState(SPRST_INACTIVE)) &&
      SUCCEEDED(CoCreateInstance(CLSID_SpObjectTokenCategory, nullptr,
                                 CLSCTX_ALL, IID_PPV_ARGS(&category))) &&
      SUCCEEDED(category->SetId(SPCAT_AUDIOIN, FALSE)) &&
      SUCCEEDED(category->GetDefaultTokenId(&mic_id)) &&
      SUCCEEDED(CoCreateInstance(CLSID_SpObjectToken, nullptr, CLSCTX_ALL,
                                 IID_PPV_ARGS(&mic))) &&
      SUCCEEDED(mic->SetId(nullptr, mic_id, FALSE)) &&
      SUCCEEDED(recognizer->SetInput(mic, TRUE)) &&
      SUCCEEDED(recognizer->CreateRecoContext(&context)) &&
      SUCCEEDED(context->SetNotifyWin32Event()) &&
      SUCCEEDED(context->SetInterest(interest, interest)) &&
      SUCCEEDED(context->CreateGrammar(1, &grammar)) &&
      SUCCEEDED(grammar->LoadDictation(nullptr, SPLO_STATIC));
  if (ready) {
    dictation_loaded = true;
  }

  std::wstring outcome;
  if (!ready) {
    outcome = L"__bistre_status:mic_unavailable";
  } else if (IsCancelled(cancel)) {
    outcome = L"__bistre_status:cancelled";
  } else {
    DrainRecoEvents(context, nullptr, nullptr, nullptr);
    const bool started =
        SUCCEEDED(grammar->SetDictationState(SPRS_ACTIVE)) &&
        SUCCEEDED(recognizer->SetRecoState(SPRST_ACTIVE));
    if (!started) {
      outcome = L"__bistre_status:mic_unavailable";
    } else {
      dictation_active = true;
      std::wstring heard;
      std::wstring hypothesis;
      bool stream_ended = false;
      bool cancelled = false;
      HANDLE notify = context->GetNotifyEventHandle();
      if (notify == nullptr || notify == INVALID_HANDLE_VALUE) {
        outcome = L"__bistre_status:mic_unavailable";
      } else {
        const ULONGLONG deadline = GetTickCount64() + kDictationLimitMs;
        HANDLE waits[2] = {notify, cancel};
        while (heard.empty() && !stream_ended) {
          const ULONGLONG now = GetTickCount64();
          if (now >= deadline) break;
          const DWORD remaining = static_cast<DWORD>(deadline - now);
          const DWORD count = cancel != nullptr ? 2 : 1;
          const DWORD wait_res =
              WaitForMultipleObjects(count, waits, FALSE, remaining);
          if (wait_res == WAIT_OBJECT_0) {
            DrainRecoEvents(context, &heard, &hypothesis, &stream_ended);
          } else if (wait_res == WAIT_OBJECT_0 + 1) {
            cancelled = true;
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
  DrainRecoEvents(context, nullptr, nullptr, nullptr);

  if (grammar != nullptr) grammar->Release();
  if (context != nullptr) context->Release();
  if (mic != nullptr) mic->Release();
  if (mic_id != nullptr) CoTaskMemFree(mic_id);
  if (category != nullptr) category->Release();
  if (recognizer != nullptr) recognizer->Release();
  CoUninitialize();
  return outcome;
}
