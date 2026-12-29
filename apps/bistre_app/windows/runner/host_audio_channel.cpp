#include "host_audio_channel.h"

#include <string>
#include <utility>

#include "utils.h"

namespace {

constexpr UINT kDispatchMsg = WM_APP + 0x62;
constexpr wchar_t kAudioDispatchClass[] = L"BistreHostAudioDispatch";
constexpr size_t kMaxBufferedMicChunks = 32;

std::string ReadStringArg(const flutter::EncodableMap& args, const char* key) {
  auto it = args.find(flutter::EncodableValue(key));
  if (it != args.end()) {
    if (const auto* s = std::get_if<std::string>(&it->second)) return *s;
  }
  return "";
}

bool ReadBoolArg(const flutter::EncodableMap& args,
                 const char* key,
                 bool fallback = false) {
  auto it = args.find(flutter::EncodableValue(key));
  if (it != args.end()) {
    if (const auto* b = std::get_if<bool>(&it->second)) return *b;
  }
  return fallback;
}

void CompleteMethodWithAudioResult(
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result,
    const AudioResult& outcome) {
  if (!result) return;
  if (outcome.ok) {
    result->Success(flutter::EncodableValue(true));
    return;
  }
  const std::string log_line =
      "[bistre] host_audio_channel error: " + outcome.message + "\n";
  OutputDebugStringA(log_line.c_str());
  flutter::EncodableMap details;
  details[flutter::EncodableValue("stage")] =
      flutter::EncodableValue(outcome.stage);
  details[flutter::EncodableValue("hresult")] =
      flutter::EncodableValue(static_cast<int64_t>(outcome.hr));
  details[flutter::EncodableValue("hresultHex")] =
      flutter::EncodableValue(FormatHResultHex(outcome.hr));
  result->Error(outcome.stage, outcome.message,
                flutter::EncodableValue(std::move(details)));
}

void RegisterDispatchClassOnce(WNDPROC proc) {
  WNDCLASSEXW wc{};
  wc.cbSize = sizeof(wc);
  wc.lpfnWndProc = proc;
  wc.hInstance = GetModuleHandleW(nullptr);
  wc.lpszClassName = kAudioDispatchClass;
  RegisterClassExW(&wc);
}

}  // namespace

HostAudioChannel::HostAudioChannel(std::function<void()> on_stop_extra)
    : on_stop_extra_(std::move(on_stop_extra)) {}

HostAudioChannel::~HostAudioChannel() {
  Shutdown();
}

bool HostAudioChannel::HandlesMethod(const std::string& method) {
  return method == "playWavBytes" || method == "startMicCapture" ||
         method == "stopMicCapture" || method == "speakTextAloud" ||
         method == "stopAudioPlayback";
}

bool HostAudioChannel::EnsureDispatchWindow() {
  if (shutting_down_.load(std::memory_order_acquire)) return false;
  if (msg_hwnd_ != nullptr) return true;
  RegisterDispatchClassOnce(MessageWndProc);
  msg_hwnd_ = CreateWindowExW(0, kAudioDispatchClass, L"", 0, 0, 0, 0, 0,
                              HWND_MESSAGE, nullptr, GetModuleHandleW(nullptr),
                              this);
  return msg_hwnd_ != nullptr;
}

HostAudio* HostAudioChannel::EnsureAudio() {
  if (shutting_down_.load(std::memory_order_acquire)) return nullptr;
  if (!EnsureDispatchWindow()) return nullptr;
  if (!audio_) {
    audio_ = std::make_unique<HostAudio>();
  }
  return audio_.get();
}

HostSpeech* HostAudioChannel::EnsureSpeech() {
  if (shutting_down_.load(std::memory_order_acquire)) return nullptr;
  if (!EnsureDispatchWindow()) return nullptr;
  if (!speech_) {
    speech_ = std::make_unique<HostSpeech>(
        [this](uint32_t gen, bool ok) { EnqueueSpeechDone(gen, ok); });
  }
  return speech_.get();
}

LRESULT CALLBACK HostAudioChannel::MessageWndProc(HWND hwnd,
                                                  UINT message,
                                                  WPARAM wparam,
                                                  LPARAM lparam) noexcept {
  if (message == WM_NCCREATE) {
    const auto* cs = reinterpret_cast<const CREATESTRUCTW*>(lparam);
    if (cs != nullptr) {
      SetWindowLongPtrW(hwnd, GWLP_USERDATA,
                        reinterpret_cast<LONG_PTR>(cs->lpCreateParams));
    }
    return TRUE;
  }
  auto* self =
      reinterpret_cast<HostAudioChannel*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
  if (self != nullptr && message == kDispatchMsg) {
    self->DrainOnUiThread();
    return 0;
  }
  return DefWindowProcW(hwnd, message, wparam, lparam);
}

void HostAudioChannel::PostDispatch() {
  if (!shutting_down_.load(std::memory_order_acquire) && msg_hwnd_ != nullptr) {
    PostMessageW(msg_hwnd_, kDispatchMsg, 0, 0);
  }
}

uint64_t HostAudioChannel::RegisterPending(
    flutter::MethodChannel<flutter::EncodableValue>* owner,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  const uint64_t id = next_call_id_++;
  PendingCall entry;
  entry.owner = owner;
  entry.result = std::move(result);
  pending_calls_[id] = std::move(entry);
  return id;
}

void HostAudioChannel::ResolvePending(uint64_t id, const AudioResult& outcome) {
  auto it = pending_calls_.find(id);
  if (it == pending_calls_.end()) return;
  auto pending = std::move(it->second.result);
  pending_calls_.erase(it);
  CompleteMethodWithAudioResult(std::move(pending), outcome);
}

void HostAudioChannel::EnqueueCompletion(uint64_t id,
                                         const AudioResult& outcome) {
  if (shutting_down_.load(std::memory_order_acquire)) return;
  {
    std::lock_guard<std::mutex> lock(queue_mutex_);
    completed_calls_.push_back(CompletedCall{id, outcome});
  }
  PostDispatch();
}

void HostAudioChannel::EnqueueMicChunk(std::vector<uint8_t> pcm) {
  if (shutting_down_.load(std::memory_order_acquire) || pcm.empty()) return;
  {
    std::lock_guard<std::mutex> lock(queue_mutex_);
    if (mic_chunks_.size() >= kMaxBufferedMicChunks) {
      return;
    }
    mic_chunks_.push_back(std::move(pcm));
  }
  PostDispatch();
}

void HostAudioChannel::EnqueueSpeechDone(uint32_t generation, bool ok) {
  if (shutting_down_.load(std::memory_order_acquire)) return;
  {
    std::lock_guard<std::mutex> lock(queue_mutex_);
    speech_completions_.push_back(SpeechDone{generation, ok});
  }
  PostDispatch();
}

void HostAudioChannel::DrainOnUiThread() {
  if (shutting_down_.load(std::memory_order_acquire)) return;

  std::deque<CompletedCall> done_calls;
  std::deque<std::vector<uint8_t>> chunks;
  std::deque<SpeechDone> speeches;
  {
    std::lock_guard<std::mutex> lock(queue_mutex_);
    done_calls.swap(completed_calls_);
    chunks.swap(mic_chunks_);
    speeches.swap(speech_completions_);
  }

  for (const auto& done : done_calls) {
    ResolvePending(done.id, done.outcome);
  }

  if (active_mic_channel_ != nullptr) {
    for (const auto& pcm : chunks) {
      if (pcm.empty()) continue;
      active_mic_channel_->InvokeMethod(
          "onMicPcmChunk",
          std::make_unique<flutter::EncodableValue>(
              Base64EncodeBytes(pcm.data(), pcm.size())));
    }
  }

  for (const auto& s : speeches) {
    if (s.generation == active_speech_gen_ && pending_speech_) {
      active_speech_gen_ = 0;
      speech_owner_ = nullptr;
      auto res = std::move(pending_speech_);
      res->Success(flutter::EncodableValue(s.ok));
    }
  }
}

void HostAudioChannel::StopSpeakingOnUiThread() {
  active_speech_gen_ = 0;
  speech_owner_ = nullptr;
  if (speech_) {
    speech_->StopSpeaking();
  }
  if (pending_speech_) {
    auto res = std::move(pending_speech_);
    res->Success(flutter::EncodableValue(true));
  }
}

bool HostAudioChannel::TryHandleMethodCall(
    flutter::MethodChannel<flutter::EncodableValue>* channel,
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>& result) {
  const std::string& method = call.method_name();
  const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());

  if (method == "playWavBytes") {
    if (shutting_down_.load(std::memory_order_acquire)) {
      CompleteMethodWithAudioResult(
          std::move(result),
          AudioResult::Fail("wasapi_render_shutdown", E_ABORT));
      return true;
    }
    HostAudio* audio = EnsureAudio();
    if (audio == nullptr) {
      CompleteMethodWithAudioResult(
          std::move(result),
          AudioResult::Fail("wasapi_dispatch_window",
                            HRESULT_FROM_WIN32(GetLastError()),
                            "failed to create audio dispatch window"));
      return true;
    }
    if (args == nullptr) {
      CompleteMethodWithAudioResult(
          std::move(result),
          AudioResult::Fail("wav_parse", E_INVALIDARG, "missing arguments"));
      return true;
    }
    const bool wait_for_completion =
        ReadBoolArg(*args, "waitForCompletion", false);
    auto it = args->find(flutter::EncodableValue("bytes"));
    if (it == args->end()) {
      CompleteMethodWithAudioResult(
          std::move(result),
          AudioResult::Fail("wav_parse", E_INVALIDARG, "missing bytes"));
      return true;
    }
    const auto* bytes = std::get_if<std::vector<uint8_t>>(&it->second);
    if (bytes == nullptr) {
      CompleteMethodWithAudioResult(
          std::move(result),
          AudioResult::Fail("wav_parse", E_INVALIDARG, "invalid bytes type"));
      return true;
    }
    const uint64_t id = RegisterPending(channel, std::move(result));
    audio->PlayWavBytes(*bytes, wait_for_completion,
                        [this, id](const AudioResult& res) {
                          EnqueueCompletion(id, res);
                        });
    return true;
  }

  if (method == "startMicCapture") {
    if (shutting_down_.load(std::memory_order_acquire) || channel == nullptr) {
      CompleteMethodWithAudioResult(
          std::move(result),
          AudioResult::Fail("wasapi_capture_shutdown", E_ABORT));
      return true;
    }
    HostAudio* audio = EnsureAudio();
    if (audio == nullptr) {
      CompleteMethodWithAudioResult(
          std::move(result),
          AudioResult::Fail("wasapi_dispatch_window",
                            HRESULT_FROM_WIN32(GetLastError()),
                            "failed to create audio dispatch window"));
      return true;
    }
    active_mic_channel_ = channel;
    {
      std::lock_guard<std::mutex> lock(queue_mutex_);
      mic_chunks_.clear();
    }
    const uint64_t id = RegisterPending(channel, std::move(result));
    audio->StartMicCapture(
        [this, id](const AudioResult& res) { EnqueueCompletion(id, res); },
        [this](std::vector<uint8_t> pcm) { EnqueueMicChunk(std::move(pcm)); });
    return true;
  }

  if (method == "stopMicCapture") {
    active_mic_channel_ = nullptr;
    if (audio_) {
      audio_->StopMicCapture();
    }
    {
      std::lock_guard<std::mutex> lock(queue_mutex_);
      mic_chunks_.clear();
    }
    result->Success(flutter::EncodableValue(true));
    return true;
  }

  if (method == "speakTextAloud") {
    StopSpeakingOnUiThread();
    const std::wstring text =
        (args != nullptr) ? Utf8ToWide(ReadStringArg(*args, "text")) : L"";
    if (text.empty()) {
      result->Success(flutter::EncodableValue(true));
      return true;
    }
    HostSpeech* speech = EnsureSpeech();
    if (shutting_down_.load(std::memory_order_acquire) || speech == nullptr) {
      CompleteMethodWithAudioResult(
          std::move(result),
          AudioResult::Fail("sapi_init_failed", E_FAIL,
                            "Windows speech engine unavailable"));
      return true;
    }
    const uint32_t gen = speech->Speak(text);
    if (gen == 0) {
      CompleteMethodWithAudioResult(
          std::move(result),
          AudioResult::Fail("sapi_speak_failed", E_FAIL,
                            "Windows speech synthesis failed to start"));
      return true;
    }
    active_speech_gen_ = gen;
    speech_owner_ = channel;
    pending_speech_ = std::move(result);
    return true;
  }

  if (method == "stopAudioPlayback") {
    if (on_stop_extra_) {
      on_stop_extra_();
    }
    if (audio_) {
      audio_->StopPlayback();
    }
    StopSpeakingOnUiThread();
    result->Success(flutter::EncodableValue(true));
    return true;
  }

  return false;
}

void HostAudioChannel::DetachChannel(
    flutter::MethodChannel<flutter::EncodableValue>* channel) {
  if (channel == nullptr) return;
  if (active_mic_channel_ == channel) {
    active_mic_channel_ = nullptr;
    if (audio_) {
      audio_->StopMicCapture();
    }
    std::lock_guard<std::mutex> lock(queue_mutex_);
    mic_chunks_.clear();
  }
  if (speech_owner_ == channel) {
    StopSpeakingOnUiThread();
  }
  for (auto it = pending_calls_.begin(); it != pending_calls_.end();) {
    if (it->second.owner == channel) {
      it = pending_calls_.erase(it);
    } else {
      ++it;
    }
  }
}

void HostAudioChannel::StopAll() {
  active_mic_channel_ = nullptr;
  if (audio_) {
    audio_->StopMicCapture();
    audio_->StopPlayback();
  }
  StopSpeakingOnUiThread();
  std::lock_guard<std::mutex> lock(queue_mutex_);
  mic_chunks_.clear();
}

void HostAudioChannel::Shutdown() {
  if (shutting_down_.exchange(true, std::memory_order_acq_rel)) {
    return;
  }
  active_mic_channel_ = nullptr;
  if (audio_) {
    audio_->Shutdown();
    audio_.reset();
  }
  if (speech_) {
    speech_->Shutdown();
    speech_.reset();
  }
  if (msg_hwnd_ != nullptr) {
    DestroyWindow(msg_hwnd_);
    msg_hwnd_ = nullptr;
  }
  pending_calls_.clear();
  pending_speech_.reset();
  speech_owner_ = nullptr;
  active_speech_gen_ = 0;
  std::lock_guard<std::mutex> lock(queue_mutex_);
  completed_calls_.clear();
  mic_chunks_.clear();
  speech_completions_.clear();
}
