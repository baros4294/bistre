#include "host_audio.h"

#include <audioclient.h>
#include <ksmedia.h>
#include <mmdeviceapi.h>
#include <mmsystem.h>

#include <algorithm>
#include <cstdio>
#include <cstring>
#include <utility>

#include "audio_pcm.h"

namespace {

constexpr size_t kMaxQueuedWavChunks = 256;
constexpr size_t kMicChunkBytes = 3200;  // 100 ms @ 16 kHz, 16-bit mono PCM
constexpr REFERENCE_TIME kWasapiBufferDuration = 1000000;  // 100 ms
constexpr DWORD kAudioPollMs = 10;
constexpr DWORD kMaxDrainWaitMs = 4000;

struct ScopedComInit {
  HRESULT hr = E_FAIL;
  explicit ScopedComInit(DWORD coinit = COINIT_MULTITHREADED)
      : hr(::CoInitializeEx(nullptr, coinit)) {}
  ~ScopedComInit() {
    if (SUCCEEDED(hr)) {
      ::CoUninitialize();
    }
  }
  bool Ready() const noexcept {
    return SUCCEEDED(hr) || hr == RPC_E_CHANGED_MODE;
  }
};

template <typename T>
struct ComPtr {
  T* ptr = nullptr;
  ~ComPtr() { Reset(); }
  void Reset() {
    if (ptr != nullptr) {
      ptr->Release();
      ptr = nullptr;
    }
  }
};

void LogAudioDiagnostic(const std::string& msg) {
  std::string line = "[bistre][win-audio] " + msg + "\n";
  ::OutputDebugStringA(line.c_str());
  std::fprintf(stderr, "%s", line.c_str());
}

bool WaveFormatToPcmFormat(const WAVEFORMATEX* wfex,
                           bistre_audio::PcmFormat* out) {
  if (wfex == nullptr || out == nullptr) return false;
  bistre_audio::PcmFormat fmt{};
  fmt.channels = wfex->nChannels;
  fmt.sample_rate = wfex->nSamplesPerSec;
  fmt.bits_per_sample = wfex->wBitsPerSample;
  if (wfex->wFormatTag == WAVE_FORMAT_PCM) {
    fmt.encoding = bistre_audio::SampleEncoding::kPcmInt;
  } else if (wfex->wFormatTag == WAVE_FORMAT_IEEE_FLOAT) {
    fmt.encoding = bistre_audio::SampleEncoding::kIeeeFloat;
  } else if (wfex->wFormatTag == WAVE_FORMAT_EXTENSIBLE &&
             wfex->cbSize >= 22) {
    const auto* ext = reinterpret_cast<const WAVEFORMATEXTENSIBLE*>(wfex);
    if (IsEqualGUID(ext->SubFormat, KSDATAFORMAT_SUBTYPE_IEEE_FLOAT)) {
      fmt.encoding = bistre_audio::SampleEncoding::kIeeeFloat;
    } else if (IsEqualGUID(ext->SubFormat, KSDATAFORMAT_SUBTYPE_PCM)) {
      fmt.encoding = bistre_audio::SampleEncoding::kPcmInt;
    } else {
      return false;
    }
  } else {
    return false;
  }
  if (!fmt.IsValid()) return false;
  *out = fmt;
  return true;
}

bool IsEventSignaled(HANDLE h) {
  return h != nullptr && ::WaitForSingleObject(h, 0) == WAIT_OBJECT_0;
}

void SignalStartResult(bool ok,
                       bool* out_started,
                       std::mutex* start_mutex,
                       std::condition_variable* start_cv,
                       bool* start_ready) {
  {
    std::lock_guard<std::mutex> lock(*start_mutex);
    if (*start_ready) return;
    *out_started = ok;
    *start_ready = true;
  }
  start_cv->notify_one();
}

}  // namespace

HostAudio::HostAudio(HWND notify_hwnd,
                     UINT play_done_msg,
                     MicChunkCallback on_mic_chunk)
    : notify_hwnd_(notify_hwnd),
      play_done_msg_(play_done_msg),
      on_mic_chunk_(std::move(on_mic_chunk)) {
  play_stop_event_ = ::CreateEventW(nullptr, TRUE, FALSE, nullptr);
  mic_stop_event_ = ::CreateEventW(nullptr, TRUE, FALSE, nullptr);
}

HostAudio::~HostAudio() {
  Shutdown();
}

void HostAudio::SetLastError(const std::string& detail) {
  {
    std::lock_guard<std::mutex> lock(error_mutex_);
    last_error_ = detail;
  }
  LogAudioDiagnostic(detail);
}

std::string HostAudio::LastError() const {
  std::lock_guard<std::mutex> lock(error_mutex_);
  return last_error_;
}

void HostAudio::NotifyPlayDone(uint32_t completion_id, bool ok) {
  if (completion_id == 0 || notify_hwnd_ == nullptr) return;
  ::PostMessageW(notify_hwnd_, play_done_msg_,
                 static_cast<WPARAM>(completion_id),
                 static_cast<LPARAM>(ok ? 1 : 0));
}

bool HostAudio::QueueWav(const std::vector<uint8_t>& wav,
                         uint32_t completion_id) {
  bistre_audio::ParsedWav parsed{};
  std::string parse_err;
  if (!bistre_audio::ParseWavBuffer(wav, &parsed, &parse_err)) {
    SetLastError("QueueWav.ParseWav: " + parse_err);
    return false;
  }
  {
    std::lock_guard<std::mutex> lock(play_mutex_);
    if (play_shutdown_ || play_stop_event_ == nullptr ||
        play_queue_.size() >= kMaxQueuedWavChunks) {
      SetLastError("QueueWav: queue_full_or_shutdown");
      return false;
    }
    if (!play_thread_started_) {
      play_thread_started_ = true;
      play_thread_ = std::thread([this]() { PlaybackWorkerLoop(); });
    }
    ::ResetEvent(play_stop_event_);
    QueuedWav item;
    item.raw_wav = wav;
    item.completion_id = completion_id;
    play_queue_.push_back(std::move(item));
  }
  play_cv_.notify_one();
  return true;
}

void HostAudio::StopPlayback() {
  std::deque<QueuedWav> dropped;
  {
    std::lock_guard<std::mutex> lock(play_mutex_);
    ++play_generation_;
    dropped.swap(play_queue_);
    if (play_stop_event_ != nullptr) {
      ::SetEvent(play_stop_event_);
    }
  }
  play_cv_.notify_one();
  for (const auto& item : dropped) {
    NotifyPlayDone(item.completion_id, true);
  }
}

void HostAudio::PlaybackWorkerLoop() {
  ScopedComInit com(COINIT_MULTITHREADED);
  if (!com.Ready()) {
    SetLastError(bistre_audio::FormatErrorCode("Play.CoInitializeEx",
                                               static_cast<uint32_t>(com.hr)));
  }
  while (true) {
    QueuedWav item;
    uint64_t gen = 0;
    {
      std::unique_lock<std::mutex> lock(play_mutex_);
      play_cv_.wait(lock, [this]() {
        return play_shutdown_ || !play_queue_.empty();
      });
      if (play_shutdown_) {
        break;
      }
      item = std::move(play_queue_.front());
      play_queue_.pop_front();
      gen = play_generation_;
    }

    bool ok = PlayChunkWasapi(item, gen);
    if (!ok && !IsEventSignaled(play_stop_event_)) {
      ok = PlayChunkWinmmFallback(item, gen);
    }
    NotifyPlayDone(item.completion_id, ok || IsEventSignaled(play_stop_event_));
  }
}

bool HostAudio::PlayChunkWasapi(const QueuedWav& item, uint64_t generation) {
  bistre_audio::ParsedWav parsed{};
  std::string err;
  if (!bistre_audio::ParseWavBuffer(item.raw_wav, &parsed, &err)) {
    SetLastError("WasapiPlay.ParseWav: " + err);
    return false;
  }

  ComPtr<IMMDeviceEnumerator> enumerator;
  HRESULT hr = ::CoCreateInstance(
      __uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL,
      __uuidof(IMMDeviceEnumerator),
      reinterpret_cast<void**>(&enumerator.ptr));
  if (FAILED(hr) || enumerator.ptr == nullptr) {
    SetLastError(bistre_audio::FormatErrorCode("WasapiPlay.CoCreateEnumerator",
                                               static_cast<uint32_t>(hr)));
    return false;
  }

  ComPtr<IMMDevice> device;
  hr = enumerator.ptr->GetDefaultAudioEndpoint(eRender, eConsole, &device.ptr);
  if (FAILED(hr) || device.ptr == nullptr) {
    hr = enumerator.ptr->GetDefaultAudioEndpoint(eRender, eMultimedia,
                                                 &device.ptr);
  }
  if (FAILED(hr) || device.ptr == nullptr) {
    SetLastError(bistre_audio::FormatErrorCode("WasapiPlay.GetDefaultEndpoint",
                                               static_cast<uint32_t>(hr)));
    return false;
  }

  ComPtr<IAudioClient> client;
  hr = device.ptr->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr,
                            reinterpret_cast<void**>(&client.ptr));
  if (FAILED(hr) || client.ptr == nullptr) {
    SetLastError(bistre_audio::FormatErrorCode("WasapiPlay.ActivateClient",
                                               static_cast<uint32_t>(hr)));
    return false;
  }

  WAVEFORMATEX* mix_wfex = nullptr;
  hr = client.ptr->GetMixFormat(&mix_wfex);
  if (FAILED(hr) || mix_wfex == nullptr) {
    SetLastError(bistre_audio::FormatErrorCode("WasapiPlay.GetMixFormat",
                                               static_cast<uint32_t>(hr)));
    return false;
  }

  bistre_audio::PcmFormat mix_fmt{};
  const bool mix_ok = WaveFormatToPcmFormat(mix_wfex, &mix_fmt);
  if (!mix_ok) {
    ::CoTaskMemFree(mix_wfex);
    SetLastError("WasapiPlay.UnsupportedMixFormat");
    return false;
  }

  hr = client.ptr->Initialize(AUDCLNT_SHAREMODE_SHARED, 0,
                              kWasapiBufferDuration, 0, mix_wfex, nullptr);
  ::CoTaskMemFree(mix_wfex);
  if (FAILED(hr)) {
    SetLastError(bistre_audio::FormatErrorCode("WasapiPlay.Initialize",
                                               static_cast<uint32_t>(hr)));
    return false;
  }

  UINT32 buffer_frames = 0;
  hr = client.ptr->GetBufferSize(&buffer_frames);
  if (FAILED(hr) || buffer_frames == 0) {
    SetLastError(bistre_audio::FormatErrorCode("WasapiPlay.GetBufferSize",
                                               static_cast<uint32_t>(hr)));
    return false;
  }

  ComPtr<IAudioRenderClient> render;
  hr = client.ptr->GetService(__uuidof(IAudioRenderClient),
                              reinterpret_cast<void**>(&render.ptr));
  if (FAILED(hr) || render.ptr == nullptr) {
    SetLastError(bistre_audio::FormatErrorCode("WasapiPlay.GetRenderClient",
                                               static_cast<uint32_t>(hr)));
    return false;
  }

  std::vector<uint8_t> converted;
  if (!bistre_audio::ConvertAudioToTargetFormat(
          item.raw_wav.data() + parsed.data_offset, parsed.data_length,
          parsed.format, mix_fmt, &converted, &err)) {
    SetLastError("WasapiPlay.Convert: " + err);
    return false;
  }

  const size_t frame_bytes = mix_fmt.FrameBytes();
  const size_t total_frames = converted.size() / frame_bytes;
  if (total_frames == 0) {
    return true;
  }

  hr = client.ptr->Start();
  if (FAILED(hr)) {
    SetLastError(bistre_audio::FormatErrorCode("WasapiPlay.Start",
                                               static_cast<uint32_t>(hr)));
    return false;
  }

  auto is_cancelled = [&]() -> bool {
    if (IsEventSignaled(play_stop_event_)) return true;
    std::lock_guard<std::mutex> lock(play_mutex_);
    return play_shutdown_ || play_generation_ != generation;
  };

  size_t written_frames = 0;
  bool render_ok = true;
  while (written_frames < total_frames && !is_cancelled()) {
    UINT32 padding = 0;
    hr = client.ptr->GetCurrentPadding(&padding);
    if (FAILED(hr)) {
      SetLastError(bistre_audio::FormatErrorCode("WasapiPlay.GetPadding",
                                                 static_cast<uint32_t>(hr)));
      render_ok = false;
      break;
    }
    const UINT32 avail = (padding < buffer_frames) ? (buffer_frames - padding) : 0;
    if (avail == 0) {
      ::WaitForSingleObject(play_stop_event_, kAudioPollMs);
      continue;
    }
    const UINT32 to_write = static_cast<UINT32>(
        (std::min)(static_cast<size_t>(avail), total_frames - written_frames));
    BYTE* dst = nullptr;
    hr = render.ptr->GetBuffer(to_write, &dst);
    if (FAILED(hr) || dst == nullptr) {
      SetLastError(bistre_audio::FormatErrorCode("WasapiPlay.GetBuffer",
                                                 static_cast<uint32_t>(hr)));
      render_ok = false;
      break;
    }
    std::memcpy(dst, converted.data() + written_frames * frame_bytes,
                static_cast<size_t>(to_write) * frame_bytes);
    hr = render.ptr->ReleaseBuffer(to_write, 0);
    if (FAILED(hr)) {
      SetLastError(bistre_audio::FormatErrorCode("WasapiPlay.ReleaseBuffer",
                                                 static_cast<uint32_t>(hr)));
      render_ok = false;
      break;
    }
    written_frames += to_write;
  }

  // Wait until the hardware render buffer drains so short chimes are never clipped.
  if (render_ok && !is_cancelled()) {
    const ULONGLONG drain_deadline = ::GetTickCount64() + kMaxDrainWaitMs;
    while (!is_cancelled() && ::GetTickCount64() < drain_deadline) {
      UINT32 padding = 0;
      if (FAILED(client.ptr->GetCurrentPadding(&padding)) || padding == 0) {
        break;
      }
      ::WaitForSingleObject(play_stop_event_, kAudioPollMs);
    }
  }

  client.ptr->Stop();
  return render_ok;
}

bool HostAudio::PlayChunkWinmmFallback(const QueuedWav& item,
                                       uint64_t generation) {
  // Fast fallback for one-shot non-waiting chimes: PlaySoundW from memory.
  if (item.completion_id == 0 && !item.raw_wav.empty()) {
    if (::PlaySoundW(reinterpret_cast<LPCWSTR>(item.raw_wav.data()), nullptr,
                     SND_MEMORY | SND_SYNC | SND_NODEFAULT) != FALSE) {
      return true;
    }
  }

  bistre_audio::ParsedWav parsed{};
  std::string err;
  if (!bistre_audio::ParseWavBuffer(item.raw_wav, &parsed, &err)) {
    return false;
  }
  bistre_audio::PcmFormat target_fmt{bistre_audio::SampleEncoding::kPcmInt, 2,
                                     48000, 16};
  std::vector<uint8_t> pcm;
  if (!bistre_audio::ConvertAudioToTargetFormat(
          item.raw_wav.data() + parsed.data_offset, parsed.data_length,
          parsed.format, target_fmt, &pcm, &err) ||
      pcm.empty()) {
    return false;
  }

  WAVEFORMATEX wfex{};
  wfex.wFormatTag = WAVE_FORMAT_PCM;
  wfex.nChannels = target_fmt.channels;
  wfex.nSamplesPerSec = target_fmt.sample_rate;
  wfex.wBitsPerSample = target_fmt.bits_per_sample;
  wfex.nBlockAlign = static_cast<WORD>(target_fmt.FrameBytes());
  wfex.nAvgBytesPerSec = target_fmt.sample_rate * wfex.nBlockAlign;

  HANDLE done_evt = ::CreateEventW(nullptr, TRUE, FALSE, nullptr);
  if (done_evt == nullptr) return false;

  HWAVEOUT hwo = nullptr;
  const MMRESULT open_res = ::waveOutOpen(
      &hwo, WAVE_MAPPER, &wfex, reinterpret_cast<DWORD_PTR>(done_evt), 0,
      CALLBACK_EVENT);
  if (open_res != MMSYSERR_NOERROR || hwo == nullptr) {
    ::CloseHandle(done_evt);
    SetLastError(bistre_audio::FormatErrorCode("WinmmPlay.waveOutOpen",
                                               static_cast<uint32_t>(open_res)));
    return false;
  }

  WAVEHDR hdr{};
  hdr.lpData = reinterpret_cast<LPSTR>(pcm.data());
  hdr.dwBufferLength = static_cast<DWORD>(pcm.size());
  bool ok = false;
  if (::waveOutPrepareHeader(hwo, &hdr, sizeof(hdr)) == MMSYSERR_NOERROR) {
    ::ResetEvent(done_evt);
    if (::waveOutWrite(hwo, &hdr, sizeof(hdr)) == MMSYSERR_NOERROR) {
      HANDLE waits[2] = {done_evt, play_stop_event_};
      while ((hdr.dwFlags & WHDR_DONE) == 0) {
        {
          std::lock_guard<std::mutex> lock(play_mutex_);
          if (play_shutdown_ || play_generation_ != generation) break;
        }
        const DWORD w = ::WaitForMultipleObjects(2, waits, FALSE, kAudioPollMs);
        if (w == WAIT_OBJECT_0 + 1) break;
      }
      ok = (hdr.dwFlags & WHDR_DONE) != 0;
    }
    ::waveOutReset(hwo);
    ::waveOutUnprepareHeader(hwo, &hdr, sizeof(hdr));
  }
  ::waveOutClose(hwo);
  ::CloseHandle(done_evt);
  return ok;
}

bool HostAudio::StartMicCapture() {
  StopMicCapture();
  std::lock_guard<std::mutex> lifecycle_lock(mic_lifecycle_mutex_);
  if (mic_stop_event_ == nullptr) {
    SetLastError("StartMicCapture: missing_stop_event");
    return false;
  }
  ::ResetEvent(mic_stop_event_);

  bool started = false;
  bool ready = false;
  std::mutex start_mutex;
  std::condition_variable start_cv;

  mic_thread_ = std::thread([this, &started, &start_mutex, &start_cv, &ready]() {
    CaptureWorkerMain(&started, &start_mutex, &start_cv, &ready);
  });

  {
    std::unique_lock<std::mutex> lock(start_mutex);
    start_cv.wait(lock, [&]() { return ready; });
  }
  if (!started) {
    ::SetEvent(mic_stop_event_);
    if (mic_thread_.joinable()) {
      mic_thread_.join();
    }
    return false;
  }
  return true;
}

void HostAudio::StopMicCapture() {
  std::lock_guard<std::mutex> lifecycle_lock(mic_lifecycle_mutex_);
  if (mic_stop_event_ != nullptr) {
    ::SetEvent(mic_stop_event_);
  }
  if (mic_thread_.joinable()) {
    mic_thread_.join();
  }
}

void HostAudio::CaptureWorkerMain(bool* out_started,
                                  std::mutex* start_mutex,
                                  std::condition_variable* start_cv,
                                  bool* start_ready) {
  ScopedComInit com(COINIT_MULTITHREADED);
  if (com.Ready()) {
    if (RunWasapiCapture(out_started, start_mutex, start_cv, start_ready)) {
      return;
    }
  } else {
    SetLastError(bistre_audio::FormatErrorCode("Mic.CoInitializeEx",
                                               static_cast<uint32_t>(com.hr)));
  }
  if (!IsEventSignaled(mic_stop_event_)) {
    if (RunWinmmCaptureFallback(out_started, start_mutex, start_cv,
                                start_ready)) {
      return;
    }
  }
  SignalStartResult(false, out_started, start_mutex, start_cv, start_ready);
}

bool HostAudio::RunWasapiCapture(bool* out_started,
                                 std::mutex* start_mutex,
                                 std::condition_variable* start_cv,
                                 bool* start_ready) {
  ComPtr<IMMDeviceEnumerator> enumerator;
  HRESULT hr = ::CoCreateInstance(
      __uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL,
      __uuidof(IMMDeviceEnumerator),
      reinterpret_cast<void**>(&enumerator.ptr));
  if (FAILED(hr) || enumerator.ptr == nullptr) {
    SetLastError(bistre_audio::FormatErrorCode("WasapiMic.CoCreateEnumerator",
                                               static_cast<uint32_t>(hr)));
    return false;
  }

  ComPtr<IMMDevice> device;
  hr = enumerator.ptr->GetDefaultAudioEndpoint(eCapture, eConsole, &device.ptr);
  if (FAILED(hr) || device.ptr == nullptr) {
    hr = enumerator.ptr->GetDefaultAudioEndpoint(eCapture, eCommunications,
                                                 &device.ptr);
  }
  if (FAILED(hr) || device.ptr == nullptr) {
    SetLastError(bistre_audio::FormatErrorCode("WasapiMic.GetDefaultEndpoint",
                                               static_cast<uint32_t>(hr)));
    return false;
  }

  ComPtr<IAudioClient> client;
  hr = device.ptr->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr,
                            reinterpret_cast<void**>(&client.ptr));
  if (FAILED(hr) || client.ptr == nullptr) {
    SetLastError(bistre_audio::FormatErrorCode("WasapiMic.ActivateClient",
                                               static_cast<uint32_t>(hr)));
    return false;
  }

  WAVEFORMATEX* mix_wfex = nullptr;
  hr = client.ptr->GetMixFormat(&mix_wfex);
  if (FAILED(hr) || mix_wfex == nullptr) {
    SetLastError(bistre_audio::FormatErrorCode("WasapiMic.GetMixFormat",
                                               static_cast<uint32_t>(hr)));
    return false;
  }

  bistre_audio::PcmFormat mix_fmt{};
  const bool mix_ok = WaveFormatToPcmFormat(mix_wfex, &mix_fmt);
  if (!mix_ok) {
    ::CoTaskMemFree(mix_wfex);
    SetLastError("WasapiMic.UnsupportedMixFormat");
    return false;
  }

  hr = client.ptr->Initialize(AUDCLNT_SHAREMODE_SHARED, 0,
                              kWasapiBufferDuration, 0, mix_wfex, nullptr);
  ::CoTaskMemFree(mix_wfex);
  if (FAILED(hr)) {
    SetLastError(bistre_audio::FormatErrorCode("WasapiMic.Initialize",
                                               static_cast<uint32_t>(hr)));
    return false;
  }

  ComPtr<IAudioCaptureClient> capture;
  hr = client.ptr->GetService(__uuidof(IAudioCaptureClient),
                              reinterpret_cast<void**>(&capture.ptr));
  if (FAILED(hr) || capture.ptr == nullptr) {
    SetLastError(bistre_audio::FormatErrorCode("WasapiMic.GetCaptureClient",
                                               static_cast<uint32_t>(hr)));
    return false;
  }

  hr = client.ptr->Start();
  if (FAILED(hr)) {
    SetLastError(bistre_audio::FormatErrorCode("WasapiMic.Start",
                                               static_cast<uint32_t>(hr)));
    return false;
  }

  SignalStartResult(true, out_started, start_mutex, start_cv, start_ready);

  const bistre_audio::PcmFormat target_fmt{
      bistre_audio::SampleEncoding::kPcmInt, 1, 16000, 16};
  const size_t mix_frame_bytes = mix_fmt.FrameBytes();
  std::vector<uint8_t> pcm_accum;
  pcm_accum.reserve(kMicChunkBytes * 2);
  std::vector<uint8_t> silent_buf;
  std::vector<uint8_t> converted;

  while (!IsEventSignaled(mic_stop_event_)) {
    UINT32 packet_frames = 0;
    hr = capture.ptr->GetNextPacketSize(&packet_frames);
    if (FAILED(hr)) {
      SetLastError(bistre_audio::FormatErrorCode("WasapiMic.GetNextPacketSize",
                                                 static_cast<uint32_t>(hr)));
      break;
    }
    if (packet_frames == 0) {
      ::WaitForSingleObject(mic_stop_event_, kAudioPollMs);
      continue;
    }
    while (packet_frames > 0 && !IsEventSignaled(mic_stop_event_)) {
      BYTE* data = nullptr;
      UINT32 num_frames = 0;
      DWORD flags = 0;
      hr = capture.ptr->GetBuffer(&data, &num_frames, &flags, nullptr, nullptr);
      if (FAILED(hr)) {
        break;
      }
      const size_t src_bytes = static_cast<size_t>(num_frames) * mix_frame_bytes;
      const uint8_t* src_ptr = nullptr;
      if ((flags & AUDCLNT_BUFFERFLAGS_SILENT) != 0 || data == nullptr) {
        silent_buf.assign(src_bytes, 0);
        src_ptr = silent_buf.data();
      } else {
        src_ptr = reinterpret_cast<const uint8_t*>(data);
      }
      std::string conv_err;
      if (src_bytes > 0 &&
          bistre_audio::ConvertAudioToTargetFormat(
              src_ptr, src_bytes, mix_fmt, target_fmt, &converted, &conv_err) &&
          !converted.empty()) {
        pcm_accum.insert(pcm_accum.end(), converted.begin(), converted.end());
        while (pcm_accum.size() >= kMicChunkBytes) {
          std::vector<uint8_t> chunk(pcm_accum.begin(),
                                     pcm_accum.begin() + kMicChunkBytes);
          pcm_accum.erase(pcm_accum.begin(),
                          pcm_accum.begin() + kMicChunkBytes);
          if (on_mic_chunk_) {
            on_mic_chunk_(std::move(chunk));
          }
        }
      }
      capture.ptr->ReleaseBuffer(num_frames);
      if (FAILED(capture.ptr->GetNextPacketSize(&packet_frames))) {
        packet_frames = 0;
      }
    }
  }

  client.ptr->Stop();
  return true;
}

bool HostAudio::RunWinmmCaptureFallback(bool* out_started,
                                        std::mutex* start_mutex,
                                        std::condition_variable* start_cv,
                                        bool* start_ready) {
  struct Candidate {
    uint32_t sample_rate;
    uint16_t channels;
  };
  constexpr Candidate kCandidates[] = {
      {16000, 1}, {48000, 1}, {44100, 1}, {48000, 2}, {44100, 2},
  };

  HANDLE data_evt = ::CreateEventW(nullptr, FALSE, FALSE, nullptr);
  if (data_evt == nullptr) return false;

  HWAVEIN hwi = nullptr;
  bistre_audio::PcmFormat cap_fmt{};
  MMRESULT last_open = MMSYSERR_ERROR;
  for (const auto& cand : kCandidates) {
    WAVEFORMATEX wfex{};
    wfex.wFormatTag = WAVE_FORMAT_PCM;
    wfex.nChannels = cand.channels;
    wfex.nSamplesPerSec = cand.sample_rate;
    wfex.wBitsPerSample = 16;
    wfex.nBlockAlign = static_cast<WORD>(cand.channels * 2);
    wfex.nAvgBytesPerSec = cand.sample_rate * wfex.nBlockAlign;
    last_open = ::waveInOpen(&hwi, WAVE_MAPPER, &wfex,
                             reinterpret_cast<DWORD_PTR>(data_evt), 0,
                             CALLBACK_EVENT);
    if (last_open == MMSYSERR_NOERROR && hwi != nullptr) {
      cap_fmt = {bistre_audio::SampleEncoding::kPcmInt, cand.channels,
                 cand.sample_rate, 16};
      break;
    }
    hwi = nullptr;
  }
  if (hwi == nullptr) {
    ::CloseHandle(data_evt);
    SetLastError(bistre_audio::FormatErrorCode("WinmmMic.waveInOpen",
                                               static_cast<uint32_t>(last_open)));
    return false;
  }

  const size_t buf_bytes =
      (static_cast<size_t>(cap_fmt.sample_rate) / 10) * cap_fmt.FrameBytes();
  std::vector<uint8_t> bufs[2];
  WAVEHDR hdrs[2]{};
  bool prep_ok = true;
  for (int i = 0; i < 2; ++i) {
    bufs[i].assign(buf_bytes, 0);
    hdrs[i].lpData = reinterpret_cast<LPSTR>(bufs[i].data());
    hdrs[i].dwBufferLength = static_cast<DWORD>(buf_bytes);
    if (::waveInPrepareHeader(hwi, &hdrs[i], sizeof(WAVEHDR)) !=
            MMSYSERR_NOERROR ||
        ::waveInAddBuffer(hwi, &hdrs[i], sizeof(WAVEHDR)) !=
            MMSYSERR_NOERROR) {
      prep_ok = false;
      break;
    }
  }
  if (!prep_ok || ::waveInStart(hwi) != MMSYSERR_NOERROR) {
    ::waveInReset(hwi);
    for (int i = 0; i < 2; ++i) {
      if ((hdrs[i].dwFlags & WHDR_PREPARED) != 0) {
        ::waveInUnprepareHeader(hwi, &hdrs[i], sizeof(WAVEHDR));
      }
    }
    ::waveInClose(hwi);
    ::CloseHandle(data_evt);
    SetLastError("WinmmMic.StartFailed");
    return false;
  }

  SignalStartResult(true, out_started, start_mutex, start_cv, start_ready);

  const bistre_audio::PcmFormat target_fmt{
      bistre_audio::SampleEncoding::kPcmInt, 1, 16000, 16};
  std::vector<uint8_t> pcm_accum;
  std::vector<uint8_t> converted;
  HANDLE waits[2] = {data_evt, mic_stop_event_};

  while (!IsEventSignaled(mic_stop_event_)) {
    const DWORD w = ::WaitForMultipleObjects(2, waits, FALSE, kAudioPollMs);
    if (w == WAIT_OBJECT_0 + 1) break;
    for (int i = 0; i < 2; ++i) {
      if ((hdrs[i].dwFlags & WHDR_DONE) == 0) continue;
      if (hdrs[i].dwBytesRecorded > 0) {
        std::string conv_err;
        if (bistre_audio::ConvertAudioToTargetFormat(
                reinterpret_cast<const uint8_t*>(hdrs[i].lpData),
                hdrs[i].dwBytesRecorded, cap_fmt, target_fmt, &converted,
                &conv_err) &&
            !converted.empty()) {
          pcm_accum.insert(pcm_accum.end(), converted.begin(), converted.end());
          while (pcm_accum.size() >= kMicChunkBytes) {
            std::vector<uint8_t> chunk(pcm_accum.begin(),
                                       pcm_accum.begin() + kMicChunkBytes);
            pcm_accum.erase(pcm_accum.begin(),
                            pcm_accum.begin() + kMicChunkBytes);
            if (on_mic_chunk_) {
              on_mic_chunk_(std::move(chunk));
            }
          }
        }
      }
      if (!IsEventSignaled(mic_stop_event_)) {
        ::waveInAddBuffer(hwi, &hdrs[i], sizeof(WAVEHDR));
      }
    }
  }

  ::waveInStop(hwi);
  ::waveInReset(hwi);
  for (int i = 0; i < 2; ++i) {
    if ((hdrs[i].dwFlags & WHDR_PREPARED) != 0) {
      ::waveInUnprepareHeader(hwi, &hdrs[i], sizeof(WAVEHDR));
    }
  }
  ::waveInClose(hwi);
  ::CloseHandle(data_evt);
  return true;
}

void HostAudio::Shutdown() {
  StopMicCapture();
  {
    std::lock_guard<std::mutex> lock(play_mutex_);
    play_shutdown_ = true;
    ++play_generation_;
    play_queue_.clear();
    if (play_stop_event_ != nullptr) {
      ::SetEvent(play_stop_event_);
    }
  }
  play_cv_.notify_all();
  if (play_thread_.joinable()) {
    play_thread_.join();
  }
  if (play_stop_event_ != nullptr) {
    ::CloseHandle(play_stop_event_);
    play_stop_event_ = nullptr;
  }
  if (mic_stop_event_ != nullptr) {
    ::CloseHandle(mic_stop_event_);
    mic_stop_event_ = nullptr;
  }
}
