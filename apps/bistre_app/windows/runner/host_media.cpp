#include "host_media.h"

#include <mfapi.h>
#include <mfidl.h>
#include <mfmediaengine.h>
#include <mfreadwrite.h>
#include <propvarutil.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <thread>
#include <utility>

struct MediaCallbackState {
  std::atomic<uint32_t> generation{0};
  std::atomic<bool> alive{true};
  HWND target = nullptr;
};

namespace {

// Engine events arrive on a Media Foundation thread; they reach the UI thread as this.
constexpr UINT kEngineEventMessage = WM_APP + 0x51;
constexpr UINT_PTR kProgressTimerId = 1;
constexpr UINT kProgressIntervalMs = 60;
constexpr wchar_t kEventWindowClass[] = L"BistreMediaEvents";
constexpr wchar_t kVideoWindowClass[] = L"BistreVideoWindow";
// First size of a video window (96-DPI logical pixels), before the file reports its own.
constexpr int kVideoWindowWidth = 960;
constexpr int kVideoWindowHeight = 540;
// A video window covers at most this share of the work area, in percent.
constexpr int kMaxWorkAreaPercent = 80;

using MFCreateSourceReaderFromURLFn = HRESULT(STDAPICALLTYPE*)(
    LPCWSTR pwszURL,
    IMFAttributes* pAttributes,
    IMFSourceReader** ppSourceReader);

double ClampPlaybackRate(double rate) {
  if (!std::isfinite(rate) || rate < 0.25) return 0.25;
  if (rate > 4.0) return 4.0;
  return rate;
}

std::string DescribeMediaEngineError(IMFMediaEngine* engine) {
  if (engine == nullptr) return "Media Foundation playback error.";
  ScopedComPtr<IMFMediaError> error;
  if (FAILED(engine->GetError(&error.ptr)) || error.ptr == nullptr) {
    return "Media Foundation failed to decode audio.";
  }
  const USHORT code = error.ptr->GetErrorCode();
  switch (code) {
    case MF_MEDIA_ENGINE_ERR_ABORTED:
      return "Audio playback was aborted.";
    case MF_MEDIA_ENGINE_ERR_NETWORK:
      return "Audio source became unreadable.";
    case MF_MEDIA_ENGINE_ERR_DECODE:
      return "Audio file could not be decoded.";
    case MF_MEDIA_ENGINE_ERR_SRC_NOT_SUPPORTED:
      return "Audio format is not supported by Media Foundation.";
    default:
      return "Media Foundation playback failed (code " + std::to_string(code) + ").";
  }
}

UINT WindowDpiOr96(HWND hwnd) {
  if (hwnd == nullptr) return 96;
  const UINT dpi = GetDpiForWindow(hwnd);
  return dpi > 0 ? dpi : 96;
}

// The engine's callback: forwards the events playback needs to the UI thread while guarded
// by a weak token + generation counter so stale worker callbacks never post after teardown.
class EngineNotify : public IMFMediaEngineNotify {
 public:
  EngineNotify(std::weak_ptr<MediaCallbackState> state, uint32_t generation)
      : state_(std::move(state)), generation_(generation) {}

  STDMETHODIMP QueryInterface(REFIID riid, void** out) override {
    if (out == nullptr) return E_POINTER;
    if (riid == __uuidof(IUnknown) || riid == __uuidof(IMFMediaEngineNotify)) {
      *out = static_cast<IMFMediaEngineNotify*>(this);
      AddRef();
      return S_OK;
    }
    *out = nullptr;
    return E_NOINTERFACE;
  }
  STDMETHODIMP_(ULONG) AddRef() override { return ++refs_; }
  STDMETHODIMP_(ULONG) Release() override {
    const ULONG left = --refs_;
    if (left == 0) delete this;
    return left;
  }

  STDMETHODIMP EventNotify(DWORD event, DWORD_PTR, DWORD) override {
    if (event == MF_MEDIA_ENGINE_EVENT_LOADEDMETADATA ||
        event == MF_MEDIA_ENGINE_EVENT_PLAYING ||
        event == MF_MEDIA_ENGINE_EVENT_PAUSE ||
        event == MF_MEDIA_ENGINE_EVENT_SEEKED ||
        event == MF_MEDIA_ENGINE_EVENT_ENDED ||
        event == MF_MEDIA_ENGINE_EVENT_ERROR) {
      if (auto state = state_.lock()) {
        if (state->alive.load(std::memory_order_acquire) &&
            state->generation.load(std::memory_order_acquire) == generation_ &&
            state->target != nullptr) {
          PostMessageW(state->target, kEngineEventMessage, event,
                       static_cast<LPARAM>(generation_));
        }
      }
    }
    return S_OK;
  }

 private:
  virtual ~EngineNotify() = default;
  std::weak_ptr<MediaCallbackState> state_;
  uint32_t generation_;
  std::atomic<ULONG> refs_{1};
};

void SetError(HostError* out_error, HostError err) {
  if (out_error != nullptr) {
    *out_error = std::move(err);
  }
}

void RegisterClassOnce(const wchar_t* name, WNDPROC proc, HBRUSH background) {
  WNDCLASSEXW wc{};
  wc.cbSize = sizeof(wc);
  if (GetClassInfoExW(GetModuleHandleW(nullptr), name, &wc)) return;
  wc.lpfnWndProc = proc;
  wc.hInstance = GetModuleHandleW(nullptr);
  wc.lpszClassName = name;
  wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
  wc.hbrBackground = background;
  RegisterClassExW(&wc);
}

HostMedia* FromWindow(HWND hwnd) {
  return reinterpret_cast<HostMedia*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
}

HostAudioProbeResult ProbeAudioFileSync(const std::wstring& path, int bar_count) {
  HostAudioProbeResult out;
  const int safe_bars = std::max(8, std::min(128, bar_count));
  if (path.empty()) {
    out.error = MakeHostError("MEDIA_PROBE_INVALID_ARGS", "Audio probe failed",
                              "Audio file path is empty",
                              "Provide a valid local audio file path.");
    return out;
  }

  HMODULE mfreadwrite =
      LoadLibraryExW(L"mfreadwrite.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
  if (mfreadwrite == nullptr) {
    out.error = MakeWin32Error("MEDIA_PROBE_UNAVAILABLE", "Audio probe failed",
                               "LoadLibraryExW(mfreadwrite.dll)", GetLastError(),
                               "Verify Windows Media Foundation is installed.");
    return out;
  }
  auto* create_reader = reinterpret_cast<MFCreateSourceReaderFromURLFn>(
      GetProcAddress(mfreadwrite, "MFCreateSourceReaderFromURL"));
  if (create_reader == nullptr) {
    FreeLibrary(mfreadwrite);
    out.error = MakeHostError("MEDIA_PROBE_UNAVAILABLE", "Audio probe failed",
                              "MFCreateSourceReaderFromURL symbol missing",
                              "Verify Windows Media Foundation is installed.");
    return out;
  }

  const HRESULT co_hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
  const bool co_init = SUCCEEDED(co_hr);
  const HRESULT mf_hr = MFStartup(MF_VERSION);
  if (FAILED(mf_hr)) {
    if (co_init) CoUninitialize();
    FreeLibrary(mfreadwrite);
    out.error = MakeHResultError("MEDIA_PROBE_INIT_FAILED", "Audio probe failed",
                                 "MFStartup", mf_hr,
                                 "Verify Windows Media Foundation is installed.");
    return out;
  }

  ScopedComPtr<IMFSourceReader> reader;
  HRESULT hr = create_reader(path.c_str(), nullptr, &reader.ptr);
  if (SUCCEEDED(hr)) {
    hr = reader.ptr->SetStreamSelection(
        static_cast<DWORD>(MF_SOURCE_READER_ALL_STREAMS), FALSE);
  }
  if (SUCCEEDED(hr)) {
    hr = reader.ptr->SetStreamSelection(
        static_cast<DWORD>(MF_SOURCE_READER_FIRST_AUDIO_STREAM), TRUE);
  }

  ScopedComPtr<IMFMediaType> partial_type;
  if (SUCCEEDED(hr)) {
    hr = MFCreateMediaType(&partial_type.ptr);
  }
  if (SUCCEEDED(hr)) {
    hr = partial_type.ptr->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Audio);
  }
  if (SUCCEEDED(hr)) {
    hr = partial_type.ptr->SetGUID(MF_MT_SUBTYPE, MFAudioFormat_PCM);
  }
  if (SUCCEEDED(hr)) {
    hr = partial_type.ptr->SetUINT32(MF_MT_AUDIO_BITS_PER_SAMPLE, 16);
  }
  if (SUCCEEDED(hr)) {
    hr = reader.ptr->SetCurrentMediaType(
        static_cast<DWORD>(MF_SOURCE_READER_FIRST_AUDIO_STREAM), nullptr,
        partial_type.ptr);
  }

  ScopedComPtr<IMFMediaType> actual_type;
  UINT32 sample_rate = 0;
  UINT32 channels = 1;
  if (SUCCEEDED(hr)) {
    hr = reader.ptr->GetCurrentMediaType(
        static_cast<DWORD>(MF_SOURCE_READER_FIRST_AUDIO_STREAM),
        &actual_type.ptr);
  }
  if (SUCCEEDED(hr) && actual_type.ptr != nullptr) {
    actual_type.ptr->GetUINT32(MF_MT_AUDIO_SAMPLES_PER_SECOND, &sample_rate);
    actual_type.ptr->GetUINT32(MF_MT_AUDIO_NUM_CHANNELS, &channels);
    if (channels == 0) channels = 1;
  }

  int64_t duration_ms = 0;
  if (SUCCEEDED(hr)) {
    PROPVARIANT var;
    PropVariantInit(&var);
    if (SUCCEEDED(reader.ptr->GetPresentationAttribute(
            static_cast<DWORD>(MF_SOURCE_READER_MEDIASOURCE), MF_PD_DURATION,
            &var))) {
      if (var.vt == VT_UI8) {
        duration_ms = static_cast<int64_t>(var.uhVal.QuadPart / 10000ULL);
      } else if (var.vt == VT_I8) {
        duration_ms = static_cast<int64_t>(var.hVal.QuadPart / 10000LL);
      }
      PropVariantClear(&var);
    }
  }

  constexpr int kCoarseBins = 512;
  std::vector<double> coarse_peaks;
  coarse_peaks.reserve(kCoarseBins);
  int64_t total_frames = 0;
  constexpr int64_t kMaxFrames = 48000LL * 60LL * 20LL;

  if (SUCCEEDED(hr)) {
    double bin_peak = 0.0;
    int64_t bin_frames = 0;
    const int64_t target_frames_per_bin =
        (duration_ms > 0 && sample_rate > 0)
            ? std::max<int64_t>(
                  1, (duration_ms * static_cast<int64_t>(sample_rate)) /
                         (1000LL * kCoarseBins))
            : 256;

    while (total_frames < kMaxFrames) {
      DWORD stream_flags = 0;
      ScopedComPtr<IMFSample> sample;
      hr = reader.ptr->ReadSample(
          static_cast<DWORD>(MF_SOURCE_READER_FIRST_AUDIO_STREAM), 0, nullptr,
          &stream_flags, nullptr, &sample.ptr);
      if (FAILED(hr) || (stream_flags & MF_SOURCE_READERF_ENDOFSTREAM) != 0) {
        break;
      }
      if (sample.ptr == nullptr) continue;

      ScopedComPtr<IMFMediaBuffer> buffer;
      if (FAILED(sample.ptr->ConvertToContiguousBuffer(&buffer.ptr)) ||
          buffer.ptr == nullptr) {
        continue;
      }
      BYTE* data = nullptr;
      DWORD max_len = 0;
      DWORD cur_len = 0;
      if (FAILED(buffer.ptr->Lock(&data, &max_len, &cur_len)) ||
          data == nullptr) {
        continue;
      }
      const int16_t* pcm = reinterpret_cast<const int16_t*>(data);
      const size_t sample_count = cur_len / sizeof(int16_t);
      const size_t stride = std::max<size_t>(1, channels);
      for (size_t i = 0; i + stride <= sample_count; i += stride) {
        double frame_peak = 0.0;
        for (size_t ch = 0; ch < stride; ++ch) {
          const double v =
              std::abs(static_cast<double>(pcm[i + ch])) / 32768.0;
          if (v > frame_peak) frame_peak = v;
        }
        if (frame_peak > bin_peak) bin_peak = frame_peak;
        ++bin_frames;
        ++total_frames;
        if (bin_frames >= target_frames_per_bin) {
          coarse_peaks.push_back(bin_peak);
          bin_peak = 0.0;
          bin_frames = 0;
        }
      }
      buffer.ptr->Unlock();
    }
    if (bin_frames > 0) {
      coarse_peaks.push_back(bin_peak);
    }
  }

  if (duration_ms <= 0 && sample_rate > 0 && total_frames > 0) {
    duration_ms = (total_frames * 1000LL) / static_cast<int64_t>(sample_rate);
  }

  reader.Reset();
  actual_type.Reset();
  partial_type.Reset();
  MFShutdown();
  if (co_init) CoUninitialize();
  FreeLibrary(mfreadwrite);

  if (FAILED(hr) && coarse_peaks.empty() && duration_ms <= 0) {
    out.error = MakeHResultError("MEDIA_PROBE_FAILED", "Audio probe failed",
                                 "IMFSourceReader", hr,
                                 "Verify the audio file is valid and readable.");
    return out;
  }

  const size_t bar_total = static_cast<size_t>(safe_bars);
  std::vector<double> bars(bar_total, 0.0);
  if (!coarse_peaks.empty()) {
    double max_peak = 0.0;
    for (size_t i = 0; i < bar_total; ++i) {
      const size_t start = (i * coarse_peaks.size()) / bar_total;
      const size_t end = std::max<size_t>(
          start + 1, ((i + 1) * coarse_peaks.size()) / bar_total);
      double bucket = 0.0;
      for (size_t j = start; j < end && j < coarse_peaks.size(); ++j) {
        if (coarse_peaks[j] > bucket) bucket = coarse_peaks[j];
      }
      bars[i] = bucket;
      if (bucket > max_peak) max_peak = bucket;
    }
    if (max_peak > 1e-6) {
      for (double& v : bars) {
        v = std::max(0.0, std::min(1.0, v / max_peak));
      }
    }
  }

  out.ok = true;
  out.duration_ms = duration_ms;
  out.bars = std::move(bars);
  return out;
}

}  // namespace

HostMedia::HostMedia(HostMediaCallbacks callbacks)
    : callbacks_(std::move(callbacks)),
      callback_state_(std::make_shared<MediaCallbackState>()) {
  RegisterClassOnce(kEventWindowClass, &HostMedia::EventProc, nullptr);
  RegisterClassOnce(kVideoWindowClass, &HostMedia::VideoProc,
                    static_cast<HBRUSH>(GetStockObject(BLACK_BRUSH)));
  event_window_ = CreateWindowExW(0, kEventWindowClass, L"", 0, 0, 0, 0, 0, HWND_MESSAGE,
                                  nullptr, GetModuleHandleW(nullptr), nullptr);
  if (event_window_ != nullptr) {
    SetWindowLongPtrW(event_window_, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(this));
    callback_state_->target = event_window_;
  }
}

HostMedia::~HostMedia() {
  if (callback_state_) {
    callback_state_->alive.store(false, std::memory_order_release);
    callback_state_->generation.fetch_add(1, std::memory_order_acq_rel);
  }
  Stop();
  if (event_window_ != nullptr) {
    SetWindowLongPtrW(event_window_, GWLP_USERDATA, 0);
    DestroyWindow(event_window_);
    event_window_ = nullptr;
  }
  callback_state_.reset();
  if (mf_started_) MFShutdown();
}

bool HostMedia::Play(HWND owner,
                     const std::wstring& path,
                     const std::wstring& title,
                     bool video,
                     int64_t start_position_ms,
                     double playback_rate,
                     HostError* out_error) {
  Stop();
  if (event_window_ == nullptr || !callback_state_) {
    SetError(out_error,
             MakeHostError("MEDIA_INIT_FAILED", "Media playback failed",
                           "Host media event window is not initialized",
                           "Restart Bistre and retry playback."));
    return false;
  }
  if (path.empty()) {
    SetError(out_error,
             MakeHostError("MEDIA_INVALID_ARGS", "Media playback failed",
                           "Media file path is empty",
                           "Provide a valid local audio or video file path."));
    return false;
  }
  if (!mf_started_) {
    const HRESULT mf_hr = MFStartup(MF_VERSION);
    if (FAILED(mf_hr)) {
      SetError(out_error,
               MakeHResultError("MEDIA_INIT_FAILED", "Media playback failed",
                                "MFStartup", mf_hr,
                                "Verify Windows Media Foundation is installed."));
      return false;
    }
    mf_started_ = true;
  }
  pending_start_position_ms_ = start_position_ms > 0 ? start_position_ms : 0;
  playback_rate_ = ClampPlaybackRate(playback_rate);
  const uint32_t gen =
      callback_state_->generation.fetch_add(1, std::memory_order_acq_rel) + 1;
  generation_ = gen;
  if (video) {
    const double dpi_scale = static_cast<double>(WindowDpiOr96(owner)) / 96.0;
    const int init_w = static_cast<int>(kVideoWindowWidth * dpi_scale);
    const int init_h = static_cast<int>(kVideoWindowHeight * dpi_scale);
    RECT owner_rect{};
    if (owner == nullptr || !GetWindowRect(owner, &owner_rect)) {
      SystemParametersInfoW(SPI_GETWORKAREA, 0, &owner_rect, 0);
    }
    const int x =
        owner_rect.left + (owner_rect.right - owner_rect.left - init_w) / 2;
    const int y =
        owner_rect.top + (owner_rect.bottom - owner_rect.top - init_h) / 2;
    video_window_ = CreateWindowExW(0, kVideoWindowClass, title.c_str(),
                                    WS_OVERLAPPEDWINDOW | WS_VISIBLE, x, y,
                                    init_w, init_h, owner, nullptr,
                                    GetModuleHandleW(nullptr), nullptr);
    if (video_window_ == nullptr) {
      SetError(out_error,
               MakeWin32Error("MEDIA_WINDOW_FAILED", "Video playback failed",
                              "CreateWindowExW(BistreVideoWindow)",
                              GetLastError(),
                              "Close extra windows and retry playback."));
      return false;
    }
    SetWindowLongPtrW(video_window_, GWLP_USERDATA,
                      reinterpret_cast<LONG_PTR>(this));
  }

  ScopedComPtr<IMFMediaEngineClassFactory> factory;
  ScopedComPtr<IMFAttributes> attributes;
  ScopedComPtr<EngineNotify> notify(
      new EngineNotify(std::weak_ptr<MediaCallbackState>(callback_state_), gen));

  const char* stage = "CoCreateInstance(IMFMediaEngineClassFactory)";
  HRESULT hr = CoCreateInstance(CLSID_MFMediaEngineClassFactory, nullptr,
                                CLSCTX_INPROC_SERVER,
                                IID_PPV_ARGS(&factory.ptr));
  if (SUCCEEDED(hr)) {
    stage = "MFCreateAttributes";
    hr = MFCreateAttributes(&attributes.ptr, 2);
  }
  if (SUCCEEDED(hr)) {
    stage = "IMFAttributes::SetUnknown(MF_MEDIA_ENGINE_CALLBACK)";
    hr = attributes.ptr->SetUnknown(MF_MEDIA_ENGINE_CALLBACK, notify.ptr);
  }
  if (SUCCEEDED(hr) && video_window_ != nullptr) {
    stage = "IMFAttributes::SetUINT64(MF_MEDIA_ENGINE_PLAYBACK_HWND)";
    hr = attributes.ptr->SetUINT64(MF_MEDIA_ENGINE_PLAYBACK_HWND,
                                   reinterpret_cast<UINT64>(video_window_));
  }
  const DWORD flags = video_window_ != nullptr ? 0 : MF_MEDIA_ENGINE_AUDIOONLY;
  if (SUCCEEDED(hr)) {
    stage = "IMFMediaEngineClassFactory::CreateInstance";
    hr = factory.ptr->CreateInstance(flags, attributes.ptr, &engine_);
  }
  if (SUCCEEDED(hr)) {
    stage = "IMFMediaEngine::SetSource";
    BSTR source = SysAllocString(path.c_str());
    hr = source != nullptr ? engine_->SetSource(source) : E_OUTOFMEMORY;
    if (source != nullptr) {
      SysFreeString(source);
    }
  }
  if (SUCCEEDED(hr)) {
    engine_->SetDefaultPlaybackRate(playback_rate_);
    engine_->SetPlaybackRate(playback_rate_);
    stage = "IMFMediaEngine::Play";
    hr = engine_->Play();
  }
  if (FAILED(hr)) {
    Stop();
    SetError(out_error,
             MakeHResultError("MEDIA_PLAYBACK_FAILED", "Media playback failed",
                              stage, hr,
                              "Verify the file codec is supported by Media Foundation."));
    return false;
  }
  if (!video) {
    StartProgressTimer();
  }
  return true;
}

bool HostMedia::Pause() {
  if (engine_ == nullptr) return false;
  const HRESULT hr = engine_->Pause();
  if (FAILED(hr)) return false;
  StopProgressTimer();
  EmitProgress();
  return true;
}

bool HostMedia::Resume() {
  if (engine_ == nullptr) return false;
  engine_->SetPlaybackRate(playback_rate_);
  const HRESULT hr = engine_->Play();
  if (FAILED(hr)) return false;
  if (video_window_ == nullptr) {
    StartProgressTimer();
  }
  EmitProgress();
  return true;
}

bool HostMedia::Seek(int64_t position_ms) {
  if (engine_ == nullptr) return false;
  const double target_sec =
      std::max(0.0, static_cast<double>(position_ms) / 1000.0);
  const HRESULT hr = engine_->SetCurrentTime(target_sec);
  if (FAILED(hr)) return false;
  EmitProgress();
  return true;
}

bool HostMedia::SetRate(double rate) {
  playback_rate_ = ClampPlaybackRate(rate);
  if (engine_ == nullptr) return false;
  engine_->SetDefaultPlaybackRate(playback_rate_);
  const HRESULT hr = engine_->SetPlaybackRate(playback_rate_);
  return SUCCEEDED(hr);
}

void HostMedia::Stop() {
  StopProgressTimer();
  pending_start_position_ms_ = 0;
  generation_ = callback_state_
                    ? callback_state_->generation.fetch_add(1, std::memory_order_acq_rel) + 1
                    : generation_ + 1;
  if (engine_ != nullptr) {
    engine_->Shutdown();
    engine_->Release();
    engine_ = nullptr;
  }
  if (video_window_ != nullptr) {
    const HWND window = video_window_;
    video_window_ = nullptr;
    SetWindowLongPtrW(window, GWLP_USERDATA, 0);
    DestroyWindow(window);
  }
}

void HostMedia::ProbeAudioFileAsync(
    const std::wstring& path,
    int bar_count,
    std::function<void(HostAudioProbeResult)> on_done) {
  std::thread([path, bar_count, on_done = std::move(on_done)]() mutable {
    HostAudioProbeResult res = ProbeAudioFileSync(path, bar_count);
    if (on_done) {
      on_done(std::move(res));
    }
  }).detach();
}

void HostMedia::StartProgressTimer() {
  if (event_window_ != nullptr) {
    SetTimer(event_window_, kProgressTimerId, kProgressIntervalMs, nullptr);
  }
}

void HostMedia::StopProgressTimer() {
  if (event_window_ != nullptr) {
    KillTimer(event_window_, kProgressTimerId);
  }
}

void HostMedia::EmitProgress() {
  if (engine_ == nullptr || video_window_ != nullptr || !callbacks_.on_progress) {
    return;
  }
  const double cur_sec = engine_->GetCurrentTime();
  const double dur_sec = engine_->GetDuration();
  const int64_t pos_ms =
      (std::isfinite(cur_sec) && cur_sec > 0.0)
          ? static_cast<int64_t>(cur_sec * 1000.0)
          : 0;
  const int64_t dur_ms =
      (std::isfinite(dur_sec) && dur_sec > 0.0)
          ? static_cast<int64_t>(dur_sec * 1000.0)
          : 0;
  const bool is_playing = !engine_->IsPaused() && !engine_->IsEnded();
  callbacks_.on_progress(pos_ms, dur_ms, is_playing);
}

void HostMedia::OnEngineEvent(DWORD event, uint32_t generation) {
  if (!callback_state_ || !callback_state_->alive.load(std::memory_order_acquire) ||
      engine_ == nullptr || generation != generation_) {
    return;
  }
  switch (event) {
    case MF_MEDIA_ENGINE_EVENT_LOADEDMETADATA:
      FitVideoWindow();
      if (pending_start_position_ms_ > 0) {
        const double target_sec =
            static_cast<double>(pending_start_position_ms_) / 1000.0;
        pending_start_position_ms_ = 0;
        engine_->SetCurrentTime(target_sec);
      }
      engine_->SetPlaybackRate(playback_rate_);
      EmitProgress();
      break;
    case MF_MEDIA_ENGINE_EVENT_PLAYING:
      if (video_window_ == nullptr) StartProgressTimer();
      EmitProgress();
      break;
    case MF_MEDIA_ENGINE_EVENT_PAUSE:
      StopProgressTimer();
      EmitProgress();
      break;
    case MF_MEDIA_ENGINE_EVENT_SEEKED:
      EmitProgress();
      break;
    case MF_MEDIA_ENGINE_EVENT_ENDED: {
      const bool was_audio = (video_window_ == nullptr);
      EmitProgress();
      Stop();
      if (was_audio && callbacks_.on_completed) {
        callbacks_.on_completed();
      }
      break;
    }
    case MF_MEDIA_ENGINE_EVENT_ERROR: {
      const std::string detail = DescribeMediaEngineError(engine_);
      Stop();
      if (callbacks_.on_failed) callbacks_.on_failed(detail);
      break;
    }
    default:
      break;
  }
}

// Sizes the window to the video's own size, DPI-scaled and clamped to the monitor work area.
void HostMedia::FitVideoWindow() {
  if (video_window_ == nullptr || engine_ == nullptr) return;
  DWORD width = 0;
  DWORD height = 0;
  if (FAILED(engine_->GetNativeVideoSize(&width, &height)) || width == 0 || height == 0) {
    UpdateVideoRect();
    return;
  }
  const UINT dpi = WindowDpiOr96(video_window_);
  const double dpi_scale = static_cast<double>(dpi) / 96.0;
  RECT work{};
  HMONITOR mon = MonitorFromWindow(video_window_, MONITOR_DEFAULTTONEAREST);
  MONITORINFO mi{};
  mi.cbSize = sizeof(mi);
  if (mon != nullptr && GetMonitorInfoW(mon, &mi) != FALSE) {
    work = mi.rcWork;
  } else {
    SystemParametersInfoW(SPI_GETWORKAREA, 0, &work, 0);
  }
  const double max_w = (work.right - work.left) * kMaxWorkAreaPercent / 100.0;
  const double max_h = (work.bottom - work.top) * kMaxWorkAreaPercent / 100.0;
  const double target_w = static_cast<double>(width) * dpi_scale;
  const double target_h = static_cast<double>(height) * dpi_scale;
  double fit = 1.0;
  if (max_w > 0.0 && target_w > max_w) fit = max_w / target_w;
  if (max_h > 0.0 && target_h * fit > max_h) fit = max_h / target_h;
  RECT frame{0, 0, static_cast<LONG>(target_w * fit), static_cast<LONG>(target_h * fit)};
  if (!AdjustWindowRectExForDpi(&frame, WS_OVERLAPPEDWINDOW, FALSE, 0, dpi)) {
    AdjustWindowRectEx(&frame, WS_OVERLAPPEDWINDOW, FALSE, 0);
  }
  SetWindowPos(video_window_, nullptr, 0, 0, frame.right - frame.left, frame.bottom - frame.top,
               SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE);
  UpdateVideoRect();
}

void HostMedia::UpdateVideoRect() {
  if (video_window_ == nullptr || engine_ == nullptr) return;
  ScopedComPtr<IMFMediaEngineEx> ex;
  if (FAILED(engine_->QueryInterface(IID_PPV_ARGS(&ex.ptr)))) return;
  RECT client{};
  GetClientRect(video_window_, &client);
  const MFARGB black{0, 0, 0, 255};
  ex.ptr->UpdateVideoStream(nullptr, &client, &black);
}

LRESULT CALLBACK HostMedia::EventProc(HWND hwnd, UINT message, WPARAM wparam, LPARAM lparam) {
  if (message == kEngineEventMessage) {
    if (HostMedia* self = FromWindow(hwnd)) {
      self->OnEngineEvent(static_cast<DWORD>(wparam), static_cast<uint32_t>(lparam));
    }
    return 0;
  }
  if (message == WM_TIMER && wparam == kProgressTimerId) {
    if (HostMedia* self = FromWindow(hwnd)) {
      self->EmitProgress();
    }
    return 0;
  }
  return DefWindowProcW(hwnd, message, wparam, lparam);
}

LRESULT CALLBACK HostMedia::VideoProc(HWND hwnd, UINT message, WPARAM wparam, LPARAM lparam) {
  HostMedia* self = FromWindow(hwnd);
  switch (message) {
    case WM_SIZE:
      if (self != nullptr) self->UpdateVideoRect();
      break;
    case WM_KEYDOWN:
      if (self != nullptr && self->engine_ != nullptr && wparam == VK_SPACE) {
        if (self->engine_->IsPaused()) {
          self->engine_->Play();
        } else {
          self->engine_->Pause();
        }
        return 0;
      }
      if (wparam == VK_ESCAPE) {
        PostMessageW(hwnd, WM_CLOSE, 0, 0);
        return 0;
      }
      break;
    case WM_CLOSE:
      if (self != nullptr && self->video_window_ == hwnd) {
        self->Stop();
        return 0;
      }
      break;
    default:
      break;
  }
  return DefWindowProcW(hwnd, message, wparam, lparam);
}
