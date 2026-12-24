#include "host_audio.h"

#include <algorithm>
#include <cstdio>
#include <cstring>
#include <utility>

namespace {

constexpr DWORD kWasapiSharedEventFlags =
    AUDCLNT_STREAMFLAGS_EVENTCALLBACK | AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM |
    AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY;
constexpr DWORD kRenderEventWaitMs = 200;
constexpr DWORD kCaptureEventWaitMs = 200;
constexpr int kMaxStalledDrainWaits = 15;
constexpr uint16_t kMaxPcmChannels = 8;
constexpr uint32_t kMinSampleRateHz = 8000;
constexpr uint32_t kMaxSampleRateHz = 192000;

template <typename T>
void SafeRelease(T** ptr) {
  if (ptr != nullptr && *ptr != nullptr) {
    (*ptr)->Release();
    *ptr = nullptr;
  }
}

uint16_t ReadU16Le(const uint8_t* data, size_t at) {
  return static_cast<uint16_t>(static_cast<uint16_t>(data[at]) |
                               (static_cast<uint16_t>(data[at + 1]) << 8));
}

uint32_t ReadU32Le(const uint8_t* data, size_t at) {
  return static_cast<uint32_t>(data[at]) |
         (static_cast<uint32_t>(data[at + 1]) << 8) |
         (static_cast<uint32_t>(data[at + 2]) << 16) |
         (static_cast<uint32_t>(data[at + 3]) << 24);
}

void NotifyOnce(HostAudio::ResultCallback& cb, const AudioResult& res) {
  if (cb) {
    auto fn = std::move(cb);
    cb = nullptr;
    fn(res);
  }
}

void CloseRenderClient(IAudioClient** client,
                       IAudioRenderClient** render,
                       UINT32* buffer_frames,
                       WAVEFORMATEX* active_format) {
  if (client != nullptr && *client != nullptr) {
    (*client)->Stop();
  }
  SafeRelease(render);
  SafeRelease(client);
  if (buffer_frames != nullptr) *buffer_frames = 0;
  if (active_format != nullptr) *active_format = WAVEFORMATEX{};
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
  WAVEFORMATEX fmt{};
  fmt.wFormatTag = WAVE_FORMAT_PCM;
  fmt.nChannels = 1;
  fmt.nSamplesPerSec = 16000;
  fmt.wBitsPerSample = 16;
  fmt.nBlockAlign = 2;
  fmt.nAvgBytesPerSec = 32000;
  fmt.cbSize = 0;
  return fmt;
}

bool SamePcmWaveFormat(const WAVEFORMATEX& a, const WAVEFORMATEX& b) {
  return a.wFormatTag == b.wFormatTag && a.nChannels == b.nChannels &&
         a.nSamplesPerSec == b.nSamplesPerSec &&
         a.wBitsPerSample == b.wBitsPerSample &&
         a.nBlockAlign == b.nBlockAlign;
}

AudioResult ParsePcmWav(const uint8_t* data, size_t size, ParsedWav* out) {
  if (data == nullptr || out == nullptr || size < 12) {
    return AudioResult::Fail("wav_parse", E_INVALIDARG, "buffer too small");
  }
  if (std::memcmp(data, "RIFF", 4) != 0 ||
      std::memcmp(data + 8, "WAVE", 4) != 0) {
    return AudioResult::Fail("wav_parse", E_INVALIDARG, "missing RIFF/WAVE header");
  }

  WAVEFORMATEX fmt{};
  bool has_fmt = false;
  size_t data_offset = 0;
  size_t data_size = 0;
  for (size_t at = 12; at + 8 <= size;) {
    const uint32_t len = ReadU32Le(data, at + 4);
    const size_t body = at + 8;
    if (len > size - body) {
      break;
    }
    if (std::memcmp(data + at, "fmt ", 4) == 0 && len >= 16) {
      fmt = WAVEFORMATEX{};
      fmt.wFormatTag = ReadU16Le(data, body);
      fmt.nChannels = ReadU16Le(data, body + 2);
      fmt.nSamplesPerSec = ReadU32Le(data, body + 4);
      fmt.nAvgBytesPerSec = ReadU32Le(data, body + 8);
      fmt.nBlockAlign = ReadU16Le(data, body + 12);
      fmt.wBitsPerSample = ReadU16Le(data, body + 14);
      fmt.cbSize = 0;
      has_fmt = true;
    } else if (std::memcmp(data + at, "data", 4) == 0) {
      data_offset = body;
      data_size = len;
    }
    const size_t padded = static_cast<size_t>(len) + (len & 1U);
    if (padded > size - body) {
      break;
    }
    at = body + padded;
  }

  if (!has_fmt || fmt.wFormatTag != WAVE_FORMAT_PCM) {
    return AudioResult::Fail("wav_parse", E_INVALIDARG, "unsupported or missing PCM fmt chunk");
  }
  if (fmt.nChannels == 0 || fmt.nChannels > kMaxPcmChannels ||
      fmt.nSamplesPerSec < kMinSampleRateHz ||
      fmt.nSamplesPerSec > kMaxSampleRateHz ||
      (fmt.wBitsPerSample != 8 && fmt.wBitsPerSample != 16 &&
       fmt.wBitsPerSample != 24 && fmt.wBitsPerSample != 32)) {
    return AudioResult::Fail("wav_parse", E_INVALIDARG, "invalid PCM format parameters");
  }
  const uint16_t expected_align =
      static_cast<uint16_t>(fmt.nChannels * (fmt.wBitsPerSample / 8));
  if (expected_align == 0) {
    return AudioResult::Fail("wav_parse", E_INVALIDARG, "invalid block align");
  }
  fmt.nBlockAlign = expected_align;
  fmt.nAvgBytesPerSec = fmt.nSamplesPerSec * fmt.nBlockAlign;

  if (data_size < fmt.nBlockAlign) {
    return AudioResult::Fail("wav_parse", E_INVALIDARG, "empty PCM data chunk");
  }
  data_size -= (data_size % fmt.nBlockAlign);
  if (data_size == 0) {
    return AudioResult::Fail("wav_parse", E_INVALIDARG, "zero aligned PCM frames");
  }

  out->format = fmt;
  out->data_offset = data_offset;
  out->data_size = data_size;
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
    const HRESULT com_hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    if (FAILED(com_hr)) {
      result = AudioResult::Fail("wasapi_com_init", com_hr);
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
    CoUninitialize();
  });
  probe.join();
  return result;
}

void HostAudio::PlayWavBytes(const std::vector<uint8_t>& wav,
                             bool wait_for_completion,
                             ResultCallback on_complete) {
  ParsedWav parsed;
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
    ResetEvent(render_stop_event_);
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
                                        const WAVEFORMATEX& format,
                                        HANDLE audio_event,
                                        IAudioClient** out_client,
                                        IAudioRenderClient** out_render,
                                        UINT32* out_buffer_frames) const {
  if (enumerator == nullptr || audio_event == nullptr || out_client == nullptr ||
      out_render == nullptr || out_buffer_frames == nullptr) {
    return AudioResult::Fail("wasapi_render_args", E_POINTER);
  }
  *out_client = nullptr;
  *out_render = nullptr;
  *out_buffer_frames = 0;

  IMMDevice* device = nullptr;
  HRESULT hr = enumerator->GetDefaultAudioEndpoint(eRender, eConsole, &device);
  if (FAILED(hr) || device == nullptr) {
    return AudioResult::Fail("wasapi_get_default_render_endpoint",
                             FAILED(hr) ? hr : E_FAIL);
  }

  IAudioClient* client = nullptr;
  hr = device->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr,
                        reinterpret_cast<void**>(&client));
  SafeRelease(&device);
  if (FAILED(hr) || client == nullptr) {
    return AudioResult::Fail("wasapi_activate_render_client",
                             FAILED(hr) ? hr : E_FAIL);
  }

  hr = client->Initialize(AUDCLNT_SHAREMODE_SHARED, kWasapiSharedEventFlags, 0,
                          0, &format, nullptr);
  if (FAILED(hr)) {
    SafeRelease(&client);
    return AudioResult::Fail("wasapi_initialize_render", hr);
  }

  hr = client->SetEventHandle(audio_event);
  if (FAILED(hr)) {
    SafeRelease(&client);
    return AudioResult::Fail("wasapi_set_render_event", hr);
  }

  UINT32 buffer_frames = 0;
  hr = client->GetBufferSize(&buffer_frames);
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

  hr = client->Start();
  if (FAILED(hr)) {
    SafeRelease(&render);
    SafeRelease(&client);
    return AudioResult::Fail("wasapi_start_render", hr);
  }

  *out_client = client;
  *out_render = render;
  *out_buffer_frames = buffer_frames;
  return AudioResult::Ok();
}

AudioResult HostAudio::OpenCaptureStream(IMMDeviceEnumerator* enumerator,
                                         const WAVEFORMATEX& format,
                                         HANDLE audio_event,
                                         IAudioClient** out_client,
                                         IAudioCaptureClient** out_capture) const {
  if (enumerator == nullptr || audio_event == nullptr || out_client == nullptr ||
      out_capture == nullptr) {
    return AudioResult::Fail("wasapi_capture_args", E_POINTER);
  }
  *out_client = nullptr;
  *out_capture = nullptr;

  IMMDevice* device = nullptr;
  HRESULT hr = enumerator->GetDefaultAudioEndpoint(eCapture, eConsole, &device);
  if (hr == HRESULT_FROM_WIN32(ERROR_NOT_FOUND)) {
    hr = enumerator->GetDefaultAudioEndpoint(eCapture, eCommunications, &device);
  }
  if (FAILED(hr) || device == nullptr) {
    return AudioResult::Fail("wasapi_get_default_capture_endpoint",
                             FAILED(hr) ? hr : E_FAIL);
  }

  IAudioClient* client = nullptr;
  hr = device->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr,
                        reinterpret_cast<void**>(&client));
  SafeRelease(&device);
  if (FAILED(hr) || client == nullptr) {
    return AudioResult::Fail("wasapi_activate_capture_client",
                             FAILED(hr) ? hr : E_FAIL);
  }

  hr = client->Initialize(AUDCLNT_SHAREMODE_SHARED, kWasapiSharedEventFlags, 0,
                          0, &format, nullptr);
  if (FAILED(hr)) {
    SafeRelease(&client);
    return AudioResult::Fail("wasapi_initialize_capture", hr);
  }

  hr = client->SetEventHandle(audio_event);
  if (FAILED(hr)) {
    SafeRelease(&client);
    return AudioResult::Fail("wasapi_set_capture_event", hr);
  }

  IAudioCaptureClient* capture = nullptr;
  hr = client->GetService(__uuidof(IAudioCaptureClient),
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

  *out_client = client;
  *out_capture = capture;
  return AudioResult::Ok();
}

void HostAudio::RenderWorkerLoop() {
  const HRESULT com_hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
  HANDLE audio_event = CreateEventW(nullptr, FALSE, FALSE, nullptr);
  IMMDeviceEnumerator* enumerator = nullptr;
  IAudioClient* client = nullptr;
  IAudioRenderClient* render = nullptr;
  UINT32 buffer_frames = 0;
  WAVEFORMATEX active_format{};

  auto drain_and_close = [&](uint32_t generation) -> AudioResult {
    if (client == nullptr) {
      return AudioResult::Ok();
    }
    UINT32 last_padding = UINT32_MAX;
    int stalled = 0;
    while (!IsRenderCancelled(generation)) {
      UINT32 padding = 0;
      const HRESULT pad_hr = client->GetCurrentPadding(&padding);
      if (FAILED(pad_hr)) {
        CloseRenderClient(&client, &render, &buffer_frames, &active_format);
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
      HANDLE waits[2] = {render_stop_event_, audio_event};
      const DWORD wait_res =
          WaitForMultipleObjects(2, waits, FALSE, kRenderEventWaitMs);
      if (wait_res == WAIT_OBJECT_0) {
        break;
      }
    }
    CloseRenderClient(&client, &render, &buffer_frames, &active_format);
    return AudioResult::Ok();
  };

  while (true) {
    RenderItem item;
    {
      std::unique_lock<std::mutex> lock(render_mutex_);
      if (render_queue_.empty() && client != nullptr) {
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
    }

    if (IsRenderCancelled(item.generation)) {
      CloseRenderClient(&client, &render, &buffer_frames, &active_format);
      NotifyOnce(item.on_complete, AudioResult::Ok());
      continue;
    }
    if (FAILED(com_hr)) {
      NotifyOnce(item.on_complete, AudioResult::Fail("wasapi_com_init", com_hr));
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

    if (client != nullptr && !SamePcmWaveFormat(active_format, item.format)) {
      drain_and_close(item.generation);
    }

    if (client == nullptr) {
      const AudioResult open_res = OpenRenderStream(
          enumerator, item.format, audio_event, &client, &render, &buffer_frames);
      if (!open_res.ok) {
        NotifyOnce(item.on_complete, open_res);
        continue;
      }
      active_format = item.format;
    }

    if (!item.wait_for_completion) {
      NotifyOnce(item.on_complete, AudioResult::Ok());
    }

    const size_t frame_bytes = item.format.nBlockAlign;
    const size_t total_frames = item.pcm.size() / frame_bytes;
    size_t written_frames = 0;
    bool recovered_once = false;
    AudioResult write_res = AudioResult::Ok();

    while (written_frames < total_frames && !IsRenderCancelled(item.generation)) {
      UINT32 padding = 0;
      HRESULT hr = client->GetCurrentPadding(&padding);
      if (SUCCEEDED(hr) && padding < buffer_frames) {
        const UINT32 avail = buffer_frames - padding;
        const size_t remaining = total_frames - written_frames;
        const UINT32 to_write =
            static_cast<UINT32>((std::min)(static_cast<size_t>(avail), remaining));
        BYTE* dst = nullptr;
        hr = render->GetBuffer(to_write, &dst);
        if (SUCCEEDED(hr) && dst != nullptr) {
          std::memcpy(dst, item.pcm.data() + written_frames * frame_bytes,
                      static_cast<size_t>(to_write) * frame_bytes);
          hr = render->ReleaseBuffer(to_write, 0);
          if (SUCCEEDED(hr)) {
            written_frames += to_write;
            continue;
          }
        }
      }

      if (FAILED(hr)) {
        CloseRenderClient(&client, &render, &buffer_frames, &active_format);
        if (!recovered_once && IsRecoverableWasapiError(hr) &&
            !IsRenderCancelled(item.generation)) {
          recovered_once = true;
          const AudioResult reopen_res = OpenRenderStream(
              enumerator, item.format, audio_event, &client, &render,
              &buffer_frames);
          if (reopen_res.ok) {
            active_format = item.format;
            continue;
          }
          write_res = reopen_res;
        } else {
          write_res = AudioResult::Fail("wasapi_render_write", hr);
        }
        break;
      }

      HANDLE waits[2] = {render_stop_event_, audio_event};
      const DWORD wait_res =
          WaitForMultipleObjects(2, waits, FALSE, kRenderEventWaitMs);
      if (wait_res == WAIT_OBJECT_0) {
        break;
      }
    }

    if (IsRenderCancelled(item.generation)) {
      CloseRenderClient(&client, &render, &buffer_frames, &active_format);
      NotifyOnce(item.on_complete, AudioResult::Ok());
      continue;
    }

    if (!write_res.ok) {
      NotifyOnce(item.on_complete, write_res);
      continue;
    }

    bool has_next_same_format = false;
    {
      std::lock_guard<std::mutex> lock(render_mutex_);
      has_next_same_format =
          !render_queue_.empty() &&
          SamePcmWaveFormat(render_queue_.front().format, item.format);
    }

    if (item.wait_for_completion || !has_next_same_format) {
      const AudioResult drain_res = drain_and_close(item.generation);
      NotifyOnce(item.on_complete,
                 IsRenderCancelled(item.generation) ? AudioResult::Ok()
                                                    : drain_res);
    } else {
      NotifyOnce(item.on_complete, AudioResult::Ok());
    }
  }

  CloseRenderClient(&client, &render, &buffer_frames, &active_format);
  SafeRelease(&enumerator);
  if (audio_event != nullptr) {
    CloseHandle(audio_event);
  }
  if (SUCCEEDED(com_hr)) {
    CoUninitialize();
  }
}

void HostAudio::CaptureWorkerLoop() {
  const HRESULT com_hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
  HANDLE audio_event = CreateEventW(nullptr, FALSE, FALSE, nullptr);
  IMMDeviceEnumerator* enumerator = nullptr;
  const WAVEFORMATEX capture_fmt = BuildCaptureWaveFormat();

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

    if (FAILED(com_hr)) {
      NotifyOnce(req.on_started, AudioResult::Fail("wasapi_com_init", com_hr));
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

    IAudioClient* client = nullptr;
    IAudioCaptureClient* capture = nullptr;
    const AudioResult open_res =
        OpenCaptureStream(enumerator, capture_fmt, audio_event, &client, &capture);
    if (!open_res.ok) {
      NotifyOnce(req.on_started, open_res);
      continue;
    }
    NotifyOnce(req.on_started, AudioResult::Ok());

    std::vector<uint8_t> staging;
    staging.reserve(kMicChunkBytes * 2);
    bool recovered_once = false;

    while (!IsCaptureCancelled(req.generation)) {
      HANDLE waits[2] = {capture_stop_event_, audio_event};
      const DWORD wait_res =
          WaitForMultipleObjects(2, waits, FALSE, kCaptureEventWaitMs);
      if (wait_res == WAIT_OBJECT_0 || IsCaptureCancelled(req.generation)) {
        break;
      }

      UINT32 packet_frames = 0;
      HRESULT hr = capture->GetNextPacketSize(&packet_frames);
      while (SUCCEEDED(hr) && packet_frames > 0 &&
             !IsCaptureCancelled(req.generation)) {
        BYTE* data = nullptr;
        UINT32 num_frames = 0;
        DWORD flags = 0;
        hr = capture->GetBuffer(&data, &num_frames, &flags, nullptr, nullptr);
        if (FAILED(hr)) {
          break;
        }
        const size_t byte_count =
            static_cast<size_t>(num_frames) * capture_fmt.nBlockAlign;
        if (byte_count > 0) {
          if ((flags & AUDCLNT_BUFFERFLAGS_SILENT) != 0 || data == nullptr) {
            staging.insert(staging.end(), byte_count, 0);
          } else {
            staging.insert(staging.end(), data, data + byte_count);
          }
          while (staging.size() >= kMicChunkBytes &&
                 !IsCaptureCancelled(req.generation)) {
            std::vector<uint8_t> chunk(
                staging.begin(),
                staging.begin() + static_cast<ptrdiff_t>(kMicChunkBytes));
            staging.erase(staging.begin(),
                          staging.begin() +
                              static_cast<ptrdiff_t>(kMicChunkBytes));
            if (req.on_chunk) {
              req.on_chunk(std::move(chunk));
            }
          }
        }
        hr = capture->ReleaseBuffer(num_frames);
        if (FAILED(hr)) {
          break;
        }
        hr = capture->GetNextPacketSize(&packet_frames);
      }

      if (FAILED(hr)) {
        client->Stop();
        SafeRelease(&capture);
        SafeRelease(&client);
        if (!recovered_once && IsRecoverableWasapiError(hr) &&
            !IsCaptureCancelled(req.generation)) {
          recovered_once = true;
          const AudioResult reopen_res = OpenCaptureStream(
              enumerator, capture_fmt, audio_event, &client, &capture);
          if (reopen_res.ok) {
            continue;
          }
        }
        break;
      }
    }

    if (client != nullptr) {
      client->Stop();
    }
    SafeRelease(&capture);
    SafeRelease(&client);
  }

  SafeRelease(&enumerator);
  if (audio_event != nullptr) {
    CloseHandle(audio_event);
  }
  if (SUCCEEDED(com_hr)) {
    CoUninitialize();
  }
}
