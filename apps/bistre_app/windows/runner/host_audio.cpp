#include "host_audio.h"

#include <ksmedia.h>

#include <algorithm>
#include <cstdio>
#include <cstring>
#include <utility>

namespace {

constexpr DWORD kRenderEventWaitMs = 200;
constexpr DWORD kCaptureEventWaitMs = 200;
constexpr int kMaxStalledDrainWaits = 15;
constexpr REFERENCE_TIME kDefaultPeriod100Ns = 100000;  // 10 ms
constexpr REFERENCE_TIME kMinBuffer100Ns = 400000;      // 40 ms

template <typename T>
void SafeRelease(T** ptr) {
  if (ptr != nullptr && *ptr != nullptr) {
    (*ptr)->Release();
    *ptr = nullptr;
  }
}

struct ScopedCoTaskWaveFormat {
  WAVEFORMATEX* ptr = nullptr;
  ~ScopedCoTaskWaveFormat() {
    if (ptr != nullptr) {
      CoTaskMemFree(ptr);
    }
  }
  ScopedCoTaskWaveFormat(const ScopedCoTaskWaveFormat&) = delete;
  ScopedCoTaskWaveFormat& operator=(const ScopedCoTaskWaveFormat&) = delete;
  ScopedCoTaskWaveFormat() = default;
};

struct ScopedComMta {
  HRESULT hr = E_FAIL;
  bool should_uninit = false;
  ScopedComMta() {
    hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    if (SUCCEEDED(hr)) {
      should_uninit = true;
    } else if (hr == RPC_E_CHANGED_MODE) {
      // Thread already initialized COM in STA; proceed without CoUninitialize.
      hr = S_OK;
      should_uninit = false;
    }
  }
  ~ScopedComMta() {
    if (should_uninit) {
      CoUninitialize();
    }
  }
  ScopedComMta(const ScopedComMta&) = delete;
  ScopedComMta& operator=(const ScopedComMta&) = delete;
};

void NotifyOnce(HostAudio::ResultCallback& cb, const AudioResult& res) {
  if (cb) {
    auto fn = std::move(cb);
    cb = nullptr;
    fn(res);
  }
}

WAVEFORMATEX PcmFormatToWaveFormatEx(const PcmFormat& fmt) {
  WAVEFORMATEX wfx{};
  wfx.wFormatTag = (fmt.sample_kind == PcmSampleKind::kF32)
                       ? WAVE_FORMAT_IEEE_FLOAT
                       : WAVE_FORMAT_PCM;
  wfx.nChannels = fmt.channels;
  wfx.nSamplesPerSec = fmt.sample_rate;
  wfx.wBitsPerSample = fmt.bits_per_sample;
  wfx.nBlockAlign = fmt.block_align;
  wfx.nAvgBytesPerSec = fmt.sample_rate * fmt.block_align;
  wfx.cbSize = 0;
  return wfx;
}

DWORD ComputePollMs(REFERENCE_TIME period_100ns) {
  const REFERENCE_TIME half_ms = period_100ns / 20000;
  return static_cast<DWORD>(
      (std::max)(REFERENCE_TIME{5}, (std::min)(REFERENCE_TIME{20}, half_ms)));
}

DWORD WaitAudioOrStop(HANDLE stop_event,
                      HANDLE audio_event,
                      bool use_event,
                      DWORD event_timeout_ms,
                      DWORD poll_ms) {
  if (use_event && audio_event != nullptr) {
    HANDLE waits[2] = {stop_event, audio_event};
    return WaitForMultipleObjects(2, waits, FALSE, event_timeout_ms);
  }
  return WaitForSingleObject(stop_event, poll_ms);
}

void CloseRenderStream(IAudioClient** client,
                       IAudioRenderClient** render,
                       UINT32* buffer_frames,
                       bool* started) {
  if (client != nullptr && *client != nullptr) {
    if (started != nullptr && *started) {
      (*client)->Stop();
    }
  }
  SafeRelease(render);
  SafeRelease(client);
  if (buffer_frames != nullptr) *buffer_frames = 0;
  if (started != nullptr) *started = false;
}

void CloseCaptureStream(IAudioClient** client, IAudioCaptureClient** capture) {
  if (client != nullptr && *client != nullptr) {
    (*client)->Stop();
  }
  SafeRelease(capture);
  SafeRelease(client);
}

}  // namespace

std::string FormatHResultHex(HRESULT hr) {
  char buf[16] = {};
  std::snprintf(buf, sizeof(buf), "0x%08lX", static_cast<unsigned long>(hr));
  return std::string(buf);
}

AudioResult AudioResult::Fail(const char* fail_stage,
                              HRESULT code,
                              const std::string& detail) {
  AudioResult r;
  r.ok = false;
  r.hr = code;
  r.stage = (fail_stage != nullptr) ? fail_stage : "unknown";
  r.message = r.stage + " failed (" + FormatHResultHex(code) + ")";
  if (!detail.empty()) {
    r.message += ": ";
    r.message += detail;
  }
  return r;
}

bool IsRecoverableWasapiError(HRESULT hr) {
  return hr == AUDCLNT_E_DEVICE_INVALIDATED ||
         hr == AUDCLNT_E_SERVICE_NOT_RUNNING;
}

WAVEFORMATEX BuildCaptureWaveFormat() {
  return PcmFormatToWaveFormatEx(BuildTargetCapturePcmFormat());
}

bool WaveFormatExToPcmFormat(const WAVEFORMATEX* wfx, PcmFormat* out) {
  if (wfx == nullptr || out == nullptr) return false;
  bool is_float = false;
  bool known_tag = false;
  uint16_t valid_bits = wfx->wBitsPerSample;
  uint32_t channel_mask = 0;

  if (wfx->wFormatTag == WAVE_FORMAT_PCM) {
    known_tag = true;
  } else if (wfx->wFormatTag == WAVE_FORMAT_IEEE_FLOAT) {
    known_tag = true;
    is_float = true;
  } else if (wfx->wFormatTag == WAVE_FORMAT_EXTENSIBLE && wfx->cbSize >= 22) {
    const auto* ext = reinterpret_cast<const WAVEFORMATEXTENSIBLE*>(wfx);
    valid_bits = ext->Samples.wValidBitsPerSample > 0
                     ? ext->Samples.wValidBitsPerSample
                     : wfx->wBitsPerSample;
    channel_mask = ext->dwChannelMask;
    if (IsEqualGUID(ext->SubFormat, KSDATAFORMAT_SUBTYPE_PCM)) {
      known_tag = true;
    } else if (IsEqualGUID(ext->SubFormat, KSDATAFORMAT_SUBTYPE_IEEE_FLOAT)) {
      known_tag = true;
      is_float = true;
    }
  }
  if (!known_tag) return false;

  PcmFormat fmt{};
  if (is_float) {
    fmt.sample_kind = (wfx->wBitsPerSample == 32) ? PcmSampleKind::kF32
                                                  : PcmSampleKind::kUnknown;
  } else {
    switch (wfx->wBitsPerSample) {
      case 8:
        fmt.sample_kind = PcmSampleKind::kU8;
        break;
      case 16:
        fmt.sample_kind = PcmSampleKind::kS16;
        break;
      case 24:
        fmt.sample_kind = PcmSampleKind::kS24;
        break;
      case 32:
        fmt.sample_kind = PcmSampleKind::kS32;
        break;
      default:
        fmt.sample_kind = PcmSampleKind::kUnknown;
        break;
    }
  }
  fmt.channels = wfx->nChannels;
  fmt.sample_rate = wfx->nSamplesPerSec;
  fmt.bits_per_sample = wfx->wBitsPerSample;
  fmt.valid_bits_per_sample = valid_bits;
  fmt.block_align = wfx->nBlockAlign;
  fmt.channel_mask = channel_mask;
  if (!fmt.IsValid()) return false;
  *out = fmt;
  return true;
}

AudioResult ParsePcmWav(const uint8_t* data, size_t size, ParsedWavBuffer* out) {
  std::string detail;
  if (!ParseWavBuffer(data, size, out, &detail)) {
    return AudioResult::Fail("wav_parse", E_INVALIDARG, detail);
  }
  return AudioResult::Ok();
}

HostAudio::HostAudio(EnumeratorFactory enumerator_factory)
    : enumerator_factory_(enumerator_factory) {
  render_stop_event_ = CreateEventW(nullptr, TRUE, FALSE, nullptr);
  capture_stop_event_ = CreateEventW(nullptr, TRUE, FALSE, nullptr);
}

HostAudio::~HostAudio() {
  Shutdown();
}

HRESULT HostAudio::CreateEnumerator(IMMDeviceEnumerator** out_enumerator) const {
  if (out_enumerator == nullptr) return E_POINTER;
  *out_enumerator = nullptr;
  if (enumerator_factory_ != nullptr) {
    return enumerator_factory_(out_enumerator);
  }
  return CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL,
                          __uuidof(IMMDeviceEnumerator),
                          reinterpret_cast<void**>(out_enumerator));
}

AudioResult HostAudio::ProbeWasapiComActivation() const {
  AudioResult result;
  std::thread probe([this, &result]() {
    ScopedComMta com;
    if (FAILED(com.hr)) {
      result = AudioResult::Fail("wasapi_com_init", com.hr);
      return;
    }
    IMMDeviceEnumerator* enumerator = nullptr;
    const HRESULT enum_hr = CreateEnumerator(&enumerator);
    if (FAILED(enum_hr) || enumerator == nullptr) {
      result = AudioResult::Fail("wasapi_create_enumerator",
                                 FAILED(enum_hr) ? enum_hr : E_FAIL);
    } else {
      SafeRelease(&enumerator);
      result = AudioResult::Ok();
    }
  });
  probe.join();
  return result;
}

AudioResult HostAudio::SelectAudioEndpoint(IMMDeviceEnumerator* enumerator,
                                           EDataFlow flow,
                                           IMMDevice** out_device) const {
  const char* stage = (flow == eRender) ? "wasapi_get_default_render_endpoint"
                                        : "wasapi_get_default_capture_endpoint";
  if (enumerator == nullptr || out_device == nullptr) {
    return AudioResult::Fail(stage, E_POINTER);
  }
  *out_device = nullptr;

  constexpr ERole kRoles[3] = {eConsole, eMultimedia, eCommunications};
  HRESULT last_hr = HRESULT_FROM_WIN32(ERROR_NOT_FOUND);
  for (ERole role : kRoles) {
    IMMDevice* candidate = nullptr;
    const HRESULT hr = enumerator->GetDefaultAudioEndpoint(flow, role, &candidate);
    if (SUCCEEDED(hr) && candidate != nullptr) {
      *out_device = candidate;
      return AudioResult::Ok();
    }
    last_hr = hr;
    if (hr != HRESULT_FROM_WIN32(ERROR_NOT_FOUND)) {
      return AudioResult::Fail(stage, hr);
    }
  }

  // No default role assigned; select the first active endpoint if any exists.
  IMMDeviceCollection* collection = nullptr;
  const HRESULT enum_hr =
      enumerator->EnumAudioEndpoints(flow, DEVICE_STATE_ACTIVE, &collection);
  if (SUCCEEDED(enum_hr) && collection != nullptr) {
    UINT count = 0;
    if (SUCCEEDED(collection->GetCount(&count)) && count > 0) {
      IMMDevice* first = nullptr;
      if (SUCCEEDED(collection->Item(0, &first)) && first != nullptr) {
        SafeRelease(&collection);
        *out_device = first;
        return AudioResult::Ok();
      }
    }
    SafeRelease(&collection);
  }

  return AudioResult::Fail(
      stage, last_hr,
      (flow == eRender) ? "no active audio output device"
                        : "no active microphone device");
}

AudioResult HostAudio::InitializeSharedClient(IMMDevice* device,
                                              const PcmFormat& fallback_format,
                                              HANDLE audio_event,
                                              const char* activate_stage,
                                              const char* init_stage,
                                              IAudioClient** out_client,
                                              PcmFormat* out_format,
                                              bool* out_use_event,
                                              DWORD* out_poll_ms) const {
  auto activate = [&](IAudioClient** dst) -> HRESULT {
    *dst = nullptr;
    return device->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr,
                            reinterpret_cast<void**>(dst));
  };

  IAudioClient* client = nullptr;
  HRESULT hr = activate(&client);
  if (FAILED(hr) || client == nullptr) {
    return AudioResult::Fail(activate_stage, FAILED(hr) ? hr : E_FAIL);
  }

  REFERENCE_TIME default_period = kDefaultPeriod100Ns;
  REFERENCE_TIME min_period = 0;
  if (FAILED(client->GetDevicePeriod(&default_period, &min_period)) ||
      default_period <= 0) {
    default_period = kDefaultPeriod100Ns;
  }
  const REFERENCE_TIME buffer_duration =
      (std::max)(default_period * 4, kMinBuffer100Ns);
  const DWORD poll_ms = ComputePollMs(default_period);

  // Prefer the endpoint's native MixFormat so Windows shared-mode Initialize never
  // depends on AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM or external DMO resamplers.
  ScopedCoTaskWaveFormat mix_fmt;
  PcmFormat chosen_pcm{};
  WAVEFORMATEX fallback_wfx = PcmFormatToWaveFormatEx(fallback_format);
  const WAVEFORMATEX* init_wfx = nullptr;
  DWORD extra_flags = 0;

  if (SUCCEEDED(client->GetMixFormat(&mix_fmt.ptr)) && mix_fmt.ptr != nullptr &&
      WaveFormatExToPcmFormat(mix_fmt.ptr, &chosen_pcm)) {
    init_wfx = mix_fmt.ptr;
  } else {
    // Exotic endpoint or mock without GetMixFormat: probe IsFormatSupported or
    // fall back to AUTOCONVERTPCM.
    ScopedCoTaskWaveFormat closest;
    const HRESULT sup_hr = client->IsFormatSupported(
        AUDCLNT_SHAREMODE_SHARED, &fallback_wfx, &closest.ptr);
    if (sup_hr == S_OK) {
      init_wfx = &fallback_wfx;
      chosen_pcm = fallback_format;
    } else if (sup_hr == S_FALSE && closest.ptr != nullptr &&
               WaveFormatExToPcmFormat(closest.ptr, &chosen_pcm)) {
      mix_fmt.ptr = closest.ptr;
      closest.ptr = nullptr;
      init_wfx = mix_fmt.ptr;
    } else {
      init_wfx = &fallback_wfx;
      chosen_pcm = fallback_format;
      extra_flags = AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM |
                    AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY;
    }
  }

  // Attempt 1: event-driven shared mode with computed buffer duration.
  const DWORD event_flags = AUDCLNT_STREAMFLAGS_EVENTCALLBACK | extra_flags;
  hr = client->Initialize(AUDCLNT_SHAREMODE_SHARED, event_flags, buffer_duration,
                          0, init_wfx, nullptr);
  if (FAILED(hr)) {
    // Attempt 2: re-activate and retry event-driven with engine default duration (0).
    SafeRelease(&client);
    if (SUCCEEDED(activate(&client)) && client != nullptr) {
      hr = client->Initialize(AUDCLNT_SHAREMODE_SHARED, event_flags, 0, 0,
                              init_wfx, nullptr);
    }
  }

  bool use_event = false;
  if (SUCCEEDED(hr) && client != nullptr) {
    const HRESULT ev_hr = client->SetEventHandle(audio_event);
    if (SUCCEEDED(ev_hr)) {
      use_event = true;
    } else {
      hr = ev_hr;
    }
  }

  // Attempt 3: timer-driven shared mode (no EVENTCALLBACK) for virtual/RDP drivers.
  if (!use_event) {
    SafeRelease(&client);
    const HRESULT react_hr = activate(&client);
    if (SUCCEEDED(react_hr) && client != nullptr) {
      const HRESULT poll_hr = client->Initialize(
          AUDCLNT_SHAREMODE_SHARED, extra_flags, buffer_duration, 0, init_wfx,
          nullptr);
      if (SUCCEEDED(poll_hr)) {
        hr = S_OK;
      } else {
        hr = poll_hr;
      }
    } else {
      hr = FAILED(react_hr) ? react_hr : E_FAIL;
    }
  }

  if (FAILED(hr) || client == nullptr) {
    SafeRelease(&client);
    return AudioResult::Fail(init_stage, FAILED(hr) ? hr : E_FAIL);
  }

  *out_client = client;
  *out_format = chosen_pcm;
  *out_use_event = use_event;
  *out_poll_ms = poll_ms;
  return AudioResult::Ok();
}

void HostAudio::PlayWavBytes(const std::vector<uint8_t>& wav,
                             bool wait_for_completion,
                             ResultCallback on_complete) {
  ParsedWavBuffer parsed;
  const AudioResult parse_res = ParsePcmWav(wav.data(), wav.size(), &parsed);
  if (!parse_res.ok) {
    NotifyOnce(on_complete, parse_res);
    return;
  }

  RenderItem item;
  item.format = parsed.format;
  item.pcm.assign(wav.begin() + static_cast<ptrdiff_t>(parsed.data_offset),
                  wav.begin() + static_cast<ptrdiff_t>(parsed.data_offset +
                                                       parsed.data_size));
  item.wait_for_completion = wait_for_completion;
  item.on_complete = std::move(on_complete);

  {
    std::lock_guard<std::mutex> lock(render_mutex_);
    if (render_shutdown_ || render_stop_event_ == nullptr) {
      NotifyOnce(item.on_complete,
                 AudioResult::Fail("wasapi_render_shutdown", E_ABORT));
      return;
    }
    if (render_queue_.size() >= kMaxQueuedWavChunks) {
      NotifyOnce(item.on_complete,
                 AudioResult::Fail("wasapi_render_queue_full",
                                   HRESULT_FROM_WIN32(ERROR_INSUFFICIENT_BUFFER)));
      return;
    }
    if (!render_thread_started_) {
      render_thread_started_ = true;
      render_thread_ = std::thread([this]() { RenderWorkerLoop(); });
    }
    item.generation = render_generation_.load(std::memory_order_acquire);
    render_queue_.push_back(std::move(item));
  }
  render_cv_.notify_one();
}

void HostAudio::StopPlayback() {
  std::deque<RenderItem> dropped;
  {
    std::lock_guard<std::mutex> lock(render_mutex_);
    render_generation_.fetch_add(1, std::memory_order_acq_rel);
    dropped.swap(render_queue_);
    if (render_stop_event_ != nullptr) {
      SetEvent(render_stop_event_);
    }
  }
  render_cv_.notify_one();
  for (auto& item : dropped) {
    NotifyOnce(item.on_complete, AudioResult::Ok());
  }
}

void HostAudio::StartMicCapture(ResultCallback on_started,
                                PcmChunkCallback on_chunk) {
  CaptureRequest req;
  req.on_started = std::move(on_started);
  req.on_chunk = std::move(on_chunk);

  ResultCallback dropped_start;
  {
    std::lock_guard<std::mutex> lock(capture_mutex_);
    if (capture_shutdown_ || capture_stop_event_ == nullptr) {
      NotifyOnce(req.on_started,
                 AudioResult::Fail("wasapi_capture_shutdown", E_ABORT));
      return;
    }
    if (!capture_thread_started_) {
      capture_thread_started_ = true;
      capture_thread_ = std::thread([this]() { CaptureWorkerLoop(); });
    }
    const uint32_t gen =
        capture_generation_.fetch_add(1, std::memory_order_acq_rel) + 1;
    req.generation = gen;
    if (has_capture_request_) {
      dropped_start = std::move(pending_capture_.on_started);
    }
    pending_capture_ = std::move(req);
    has_capture_request_ = true;
    SetEvent(capture_stop_event_);
  }
  NotifyOnce(dropped_start,
             AudioResult::Fail("wasapi_capture_superseded", E_ABORT));
  capture_cv_.notify_one();
}

void HostAudio::StopMicCapture() {
  ResultCallback dropped_start;
  {
    std::lock_guard<std::mutex> lock(capture_mutex_);
    capture_generation_.fetch_add(1, std::memory_order_acq_rel);
    if (has_capture_request_) {
      dropped_start = std::move(pending_capture_.on_started);
      pending_capture_ = CaptureRequest{};
      has_capture_request_ = false;
    }
    if (capture_stop_event_ != nullptr) {
      SetEvent(capture_stop_event_);
    }
  }
  NotifyOnce(dropped_start,
             AudioResult::Fail("wasapi_capture_stopped", E_ABORT));
  capture_cv_.notify_one();
}

void HostAudio::Shutdown() {
  std::deque<RenderItem> dropped_render;
  {
    std::lock_guard<std::mutex> lock(render_mutex_);
    render_shutdown_ = true;
    render_generation_.fetch_add(1, std::memory_order_acq_rel);
    dropped_render.swap(render_queue_);
    if (render_stop_event_ != nullptr) {
      SetEvent(render_stop_event_);
    }
  }
  render_cv_.notify_all();
  if (render_thread_.joinable()) {
    render_thread_.join();
  }
  for (auto& item : dropped_render) {
    NotifyOnce(item.on_complete, AudioResult::Ok());
  }
  if (render_stop_event_ != nullptr) {
    CloseHandle(render_stop_event_);
    render_stop_event_ = nullptr;
  }

  ResultCallback dropped_capture;
  {
    std::lock_guard<std::mutex> lock(capture_mutex_);
    capture_shutdown_ = true;
    capture_generation_.fetch_add(1, std::memory_order_acq_rel);
    if (has_capture_request_) {
      dropped_capture = std::move(pending_capture_.on_started);
      pending_capture_ = CaptureRequest{};
      has_capture_request_ = false;
    }
    if (capture_stop_event_ != nullptr) {
      SetEvent(capture_stop_event_);
    }
  }
  capture_cv_.notify_all();
  if (capture_thread_.joinable()) {
    capture_thread_.join();
  }
  NotifyOnce(dropped_capture,
             AudioResult::Fail("wasapi_capture_shutdown", E_ABORT));
  if (capture_stop_event_ != nullptr) {
    CloseHandle(capture_stop_event_);
    capture_stop_event_ = nullptr;
  }
}

bool HostAudio::IsRenderCancelled(uint32_t generation) const {
  return render_generation_.load(std::memory_order_acquire) != generation;
}

bool HostAudio::IsCaptureCancelled(uint32_t generation) const {
  return capture_generation_.load(std::memory_order_acquire) != generation;
}

AudioResult HostAudio::OpenRenderStream(IMMDeviceEnumerator* enumerator,
                                        const PcmFormat& clip_format,
                                        HANDLE audio_event,
                                        RenderStream* out_stream) const {
  if (enumerator == nullptr || audio_event == nullptr || out_stream == nullptr) {
    return AudioResult::Fail("wasapi_render_args", E_POINTER);
  }
  *out_stream = RenderStream{};

  IMMDevice* device = nullptr;
  AudioResult dev_res = SelectAudioEndpoint(enumerator, eRender, &device);
  if (!dev_res.ok || device == nullptr) {
    return dev_res;
  }

  IAudioClient* client = nullptr;
  PcmFormat stream_fmt{};
  bool use_event = true;
  DWORD poll_ms = 10;
  AudioResult init_res = InitializeSharedClient(
      device, clip_format, audio_event, "wasapi_activate_render_client",
      "wasapi_initialize_render", &client, &stream_fmt, &use_event, &poll_ms);
  SafeRelease(&device);
  if (!init_res.ok || client == nullptr) {
    return init_res;
  }

  UINT32 buffer_frames = 0;
  HRESULT hr = client->GetBufferSize(&buffer_frames);
  if (FAILED(hr) || buffer_frames == 0) {
    SafeRelease(&client);
    return AudioResult::Fail("wasapi_get_render_buffer_size",
                             FAILED(hr) ? hr : E_FAIL);
  }

  IAudioRenderClient* render = nullptr;
  hr = client->GetService(__uuidof(IAudioRenderClient),
                          reinterpret_cast<void**>(&render));
  if (FAILED(hr) || render == nullptr) {
    SafeRelease(&client);
    return AudioResult::Fail("wasapi_get_render_service",
                             FAILED(hr) ? hr : E_FAIL);
  }

  out_stream->client = client;
  out_stream->render = render;
  out_stream->buffer_frames = buffer_frames;
  out_stream->format = stream_fmt;
  out_stream->use_event = use_event;
  out_stream->poll_ms = poll_ms;
  out_stream->started = false;
  return AudioResult::Ok();
}

AudioResult HostAudio::OpenCaptureStream(IMMDeviceEnumerator* enumerator,
                                         HANDLE audio_event,
                                         CaptureStream* out_stream) const {
  if (enumerator == nullptr || audio_event == nullptr || out_stream == nullptr) {
    return AudioResult::Fail("wasapi_capture_args", E_POINTER);
  }
  *out_stream = CaptureStream{};

  IMMDevice* device = nullptr;
  AudioResult dev_res = SelectAudioEndpoint(enumerator, eCapture, &device);
  if (!dev_res.ok || device == nullptr) {
    return dev_res;
  }

  IAudioClient* client = nullptr;
  PcmFormat stream_fmt{};
  bool use_event = true;
  DWORD poll_ms = 10;
  AudioResult init_res = InitializeSharedClient(
      device, BuildTargetCapturePcmFormat(), audio_event,
      "wasapi_activate_capture_client", "wasapi_initialize_capture", &client,
      &stream_fmt, &use_event, &poll_ms);
  SafeRelease(&device);
  if (!init_res.ok || client == nullptr) {
    return init_res;
  }

  IAudioCaptureClient* capture = nullptr;
  HRESULT hr = client->GetService(__uuidof(IAudioCaptureClient),
                                  reinterpret_cast<void**>(&capture));
  if (FAILED(hr) || capture == nullptr) {
    SafeRelease(&client);
    return AudioResult::Fail("wasapi_get_capture_service",
                             FAILED(hr) ? hr : E_FAIL);
  }

  hr = client->Start();
  if (FAILED(hr)) {
    SafeRelease(&capture);
    SafeRelease(&client);
    return AudioResult::Fail("wasapi_start_capture", hr);
  }

  out_stream->client = client;
  out_stream->capture = capture;
  out_stream->format = stream_fmt;
  out_stream->use_event = use_event;
  out_stream->poll_ms = poll_ms;
  return AudioResult::Ok();
}

void HostAudio::RenderWorkerLoop() {
  ScopedComMta com;
  HANDLE audio_event = CreateEventW(nullptr, FALSE, FALSE, nullptr);
  IMMDeviceEnumerator* enumerator = nullptr;
  RenderStream stream{};

  auto close_stream = [&]() {
    CloseRenderStream(&stream.client, &stream.render, &stream.buffer_frames,
                      &stream.started);
  };

  auto drain_and_close = [&](uint32_t generation) -> AudioResult {
    if (stream.client == nullptr) {
      return AudioResult::Ok();
    }
    UINT32 last_padding = UINT32_MAX;
    int stalled = 0;
    while (!IsRenderCancelled(generation)) {
      UINT32 padding = 0;
      const HRESULT pad_hr = stream.client->GetCurrentPadding(&padding);
      if (FAILED(pad_hr)) {
        close_stream();
        return AudioResult::Fail("wasapi_render_drain_padding", pad_hr);
      }
      if (padding == 0) {
        break;
      }
      if (padding >= last_padding) {
        if (++stalled >= kMaxStalledDrainWaits) {
          break;
        }
      } else {
        stalled = 0;
      }
      last_padding = padding;
      const DWORD wait_res = WaitAudioOrStop(
          render_stop_event_, audio_event, stream.use_event,
          kRenderEventWaitMs, stream.poll_ms);
      if (wait_res == WAIT_OBJECT_0) {
        break;
      }
    }
    close_stream();
    return AudioResult::Ok();
  };

  while (true) {
    RenderItem item;
    {
      std::unique_lock<std::mutex> lock(render_mutex_);
      if (render_queue_.empty() && stream.client != nullptr) {
        lock.unlock();
        drain_and_close(render_generation_.load(std::memory_order_acquire));
        lock.lock();
      }
      render_cv_.wait(
          lock, [this]() { return render_shutdown_ || !render_queue_.empty(); });
      if (render_shutdown_) {
        break;
      }
      item = std::move(render_queue_.front());
      render_queue_.pop_front();
      if (!IsRenderCancelled(item.generation)) {
        ResetEvent(render_stop_event_);
      }
    }

    if (IsRenderCancelled(item.generation)) {
      close_stream();
      NotifyOnce(item.on_complete, AudioResult::Ok());
      continue;
    }
    if (FAILED(com.hr)) {
      NotifyOnce(item.on_complete, AudioResult::Fail("wasapi_com_init", com.hr));
      continue;
    }
    if (audio_event == nullptr) {
      NotifyOnce(item.on_complete,
                 AudioResult::Fail("wasapi_create_render_event",
                                   HRESULT_FROM_WIN32(GetLastError())));
      continue;
    }
    if (enumerator == nullptr) {
      const HRESULT enum_hr = CreateEnumerator(&enumerator);
      if (FAILED(enum_hr) || enumerator == nullptr) {
        NotifyOnce(item.on_complete,
                   AudioResult::Fail("wasapi_create_enumerator",
                                     FAILED(enum_hr) ? enum_hr : E_FAIL));
        continue;
      }
    }

    if (stream.client == nullptr) {
      const AudioResult open_res =
          OpenRenderStream(enumerator, item.format, audio_event, &stream);
      if (!open_res.ok) {
        NotifyOnce(item.on_complete, open_res);
        continue;
      }
    }

    std::vector<uint8_t> converted;
    if (!ConvertPcmToFormat(item.format, item.pcm.data(), item.pcm.size(),
                            stream.format, &converted)) {
      NotifyOnce(item.on_complete,
                 AudioResult::Fail("wasapi_render_convert", E_INVALIDARG,
                                   "PCM conversion to endpoint MixFormat failed"));
      continue;
    }

    const size_t frame_bytes = stream.format.block_align;
    const size_t total_frames = converted.size() / frame_bytes;
    size_t written_frames = 0;
    bool recovered_once = false;
    AudioResult write_res = AudioResult::Ok();

    while (written_frames < total_frames && !IsRenderCancelled(item.generation)) {
      UINT32 padding = 0;
      HRESULT hr = stream.started ? stream.client->GetCurrentPadding(&padding)
                                  : S_OK;
      if (SUCCEEDED(hr) && padding < stream.buffer_frames) {
        const UINT32 avail = stream.buffer_frames - padding;
        const size_t remaining = total_frames - written_frames;
        const UINT32 to_write = static_cast<UINT32>(
            (std::min)(static_cast<size_t>(avail), remaining));
        BYTE* dst = nullptr;
        hr = stream.render->GetBuffer(to_write, &dst);
        if (SUCCEEDED(hr) && dst != nullptr) {
          std::memcpy(dst, converted.data() + written_frames * frame_bytes,
                      static_cast<size_t>(to_write) * frame_bytes);
          hr = stream.render->ReleaseBuffer(to_write, 0);
          if (SUCCEEDED(hr)) {
            written_frames += to_write;
            if (!stream.started) {
              hr = stream.client->Start();
              if (SUCCEEDED(hr)) {
                stream.started = true;
                if (!item.wait_for_completion) {
                  NotifyOnce(item.on_complete, AudioResult::Ok());
                }
              }
            } else if (!item.wait_for_completion) {
              NotifyOnce(item.on_complete, AudioResult::Ok());
            }
            if (SUCCEEDED(hr)) {
              continue;
            }
          }
        }
      }

      if (FAILED(hr)) {
        close_stream();
        if (!recovered_once && IsRecoverableWasapiError(hr) &&
            !IsRenderCancelled(item.generation)) {
          recovered_once = true;
          const AudioResult reopen_res =
              OpenRenderStream(enumerator, item.format, audio_event, &stream);
          if (reopen_res.ok) {
            if (!ConvertPcmToFormat(item.format, item.pcm.data(),
                                    item.pcm.size(), stream.format,
                                    &converted)) {
              write_res = AudioResult::Fail("wasapi_render_convert", E_INVALIDARG);
              break;
            }
            // Restart from frame 0 if stream format changed on recovery.
            written_frames = 0;
            continue;
          }
          write_res = reopen_res;
        } else {
          write_res = AudioResult::Fail(
              stream.started ? "wasapi_render_write" : "wasapi_start_render",
              hr);
        }
        break;
      }

      const DWORD wait_res = WaitAudioOrStop(
          render_stop_event_, audio_event, stream.use_event,
          kRenderEventWaitMs, stream.poll_ms);
      if (wait_res == WAIT_OBJECT_0) {
        break;
      }
    }

    if (IsRenderCancelled(item.generation)) {
      close_stream();
      NotifyOnce(item.on_complete, AudioResult::Ok());
      continue;
    }

    if (!write_res.ok) {
      NotifyOnce(item.on_complete, write_res);
      continue;
    }

    bool has_next = false;
    {
      std::lock_guard<std::mutex> lock(render_mutex_);
      has_next = !render_queue_.empty();
    }

    if (item.wait_for_completion || !has_next) {
      const AudioResult drain_res = drain_and_close(item.generation);
      NotifyOnce(item.on_complete,
                 IsRenderCancelled(item.generation) ? AudioResult::Ok()
                                                    : drain_res);
    } else {
      NotifyOnce(item.on_complete, AudioResult::Ok());
    }
  }

  close_stream();
  SafeRelease(&enumerator);
  if (audio_event != nullptr) {
    CloseHandle(audio_event);
  }
}

void HostAudio::CaptureWorkerLoop() {
  ScopedComMta com;
  HANDLE audio_event = CreateEventW(nullptr, FALSE, FALSE, nullptr);
  IMMDeviceEnumerator* enumerator = nullptr;

  while (true) {
    CaptureRequest req;
    {
      std::unique_lock<std::mutex> lock(capture_mutex_);
      capture_cv_.wait(lock, [this]() {
        return capture_shutdown_ || has_capture_request_;
      });
      if (capture_shutdown_) {
        break;
      }
      req = std::move(pending_capture_);
      pending_capture_ = CaptureRequest{};
      has_capture_request_ = false;
      if (IsCaptureCancelled(req.generation)) {
        lock.unlock();
        NotifyOnce(req.on_started,
                   AudioResult::Fail("wasapi_capture_cancelled", E_ABORT));
        continue;
      }
      ResetEvent(capture_stop_event_);
    }

    if (FAILED(com.hr)) {
      NotifyOnce(req.on_started, AudioResult::Fail("wasapi_com_init", com.hr));
      continue;
    }
    if (audio_event == nullptr) {
      NotifyOnce(req.on_started,
                 AudioResult::Fail("wasapi_create_capture_event",
                                   HRESULT_FROM_WIN32(GetLastError())));
      continue;
    }
    if (enumerator == nullptr) {
      const HRESULT enum_hr = CreateEnumerator(&enumerator);
      if (FAILED(enum_hr) || enumerator == nullptr) {
        NotifyOnce(req.on_started,
                   AudioResult::Fail("wasapi_create_enumerator",
                                     FAILED(enum_hr) ? enum_hr : E_FAIL));
        continue;
      }
    }

    CaptureStream stream{};
    const AudioResult open_res =
        OpenCaptureStream(enumerator, audio_event, &stream);
    if (!open_res.ok) {
      NotifyOnce(req.on_started, open_res);
      continue;
    }

    StreamingCaptureResampler resampler;
    if (!resampler.Reset(stream.format, 16000)) {
      CloseCaptureStream(&stream.client, &stream.capture);
      NotifyOnce(req.on_started,
                 AudioResult::Fail("wasapi_capture_resampler", E_INVALIDARG,
                                   "unsupported capture MixFormat"));
      continue;
    }
    NotifyOnce(req.on_started, AudioResult::Ok());

    std::vector<uint8_t> staging;
    staging.reserve(kMicChunkBytes * 2);
    bool recovered_once = false;

    while (!IsCaptureCancelled(req.generation)) {
      const DWORD wait_res = WaitAudioOrStop(
          capture_stop_event_, audio_event, stream.use_event,
          kCaptureEventWaitMs, stream.poll_ms);
      if (wait_res == WAIT_OBJECT_0 || IsCaptureCancelled(req.generation)) {
        break;
      }

      UINT32 packet_frames = 0;
      HRESULT hr = stream.capture->GetNextPacketSize(&packet_frames);
      while (SUCCEEDED(hr) && packet_frames > 0 &&
             !IsCaptureCancelled(req.generation)) {
        BYTE* data = nullptr;
        UINT32 num_frames = 0;
        DWORD flags = 0;
        hr = stream.capture->GetBuffer(&data, &num_frames, &flags, nullptr,
                                       nullptr);
        if (FAILED(hr)) {
          break;
        }
        const bool silent =
            (flags & AUDCLNT_BUFFERFLAGS_SILENT) != 0 || data == nullptr;
        resampler.ProcessFrames(data, num_frames, silent, &staging);
        while (staging.size() >= kMicChunkBytes &&
               !IsCaptureCancelled(req.generation)) {
          std::vector<uint8_t> chunk(
              staging.begin(),
              staging.begin() + static_cast<ptrdiff_t>(kMicChunkBytes));
          staging.erase(
              staging.begin(),
              staging.begin() + static_cast<ptrdiff_t>(kMicChunkBytes));
          if (req.on_chunk) {
            req.on_chunk(std::move(chunk));
          }
        }
        hr = stream.capture->ReleaseBuffer(num_frames);
        if (FAILED(hr)) {
          break;
        }
        hr = stream.capture->GetNextPacketSize(&packet_frames);
      }

      if (FAILED(hr)) {
        CloseCaptureStream(&stream.client, &stream.capture);
        if (!recovered_once && IsRecoverableWasapiError(hr) &&
            !IsCaptureCancelled(req.generation)) {
          recovered_once = true;
          const AudioResult reopen_res =
              OpenCaptureStream(enumerator, audio_event, &stream);
          if (reopen_res.ok && resampler.Reset(stream.format, 16000)) {
            continue;
          }
          CloseCaptureStream(&stream.client, &stream.capture);
        }
        break;
      }
    }

    CloseCaptureStream(&stream.client, &stream.capture);
  }

  SafeRelease(&enumerator);
  if (audio_event != nullptr) {
    CloseHandle(audio_event);
  }
}
