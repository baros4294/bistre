#include "host_media.h"

#include <mfapi.h>
#include <mfmediaengine.h>

#include <atomic>
#include <utility>

struct MediaCallbackState {
  std::atomic<uint32_t> generation{0};
  std::atomic<bool> alive{true};
  HWND target = nullptr;
};

namespace {

// Engine events arrive on a Media Foundation thread; they reach the UI thread as this.
constexpr UINT kEngineEventMessage = WM_APP + 0x51;
constexpr wchar_t kEventWindowClass[] = L"BistreMediaEvents";
constexpr wchar_t kVideoWindowClass[] = L"BistreVideoWindow";
// First size of a video window (96-DPI logical pixels), before the file reports its own.
constexpr int kVideoWindowWidth = 960;
constexpr int kVideoWindowHeight = 540;
// A video window covers at most this share of the work area, in percent.
constexpr int kMaxWorkAreaPercent = 80;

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
    if (event == MF_MEDIA_ENGINE_EVENT_LOADEDMETADATA || event == MF_MEDIA_ENGINE_EVENT_ENDED ||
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

}  // namespace

HostMedia::HostMedia(std::function<void()> on_failed)
    : on_failed_(std::move(on_failed)),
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
  return true;
}

void HostMedia::Stop() {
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

void HostMedia::OnEngineEvent(DWORD event, uint32_t generation) {
  if (!callback_state_ || !callback_state_->alive.load(std::memory_order_acquire) ||
      engine_ == nullptr || generation != generation_) {
    return;
  }
  switch (event) {
    case MF_MEDIA_ENGINE_EVENT_LOADEDMETADATA:
      FitVideoWindow();
      break;
    case MF_MEDIA_ENGINE_EVENT_ENDED:
      Stop();
      break;
    case MF_MEDIA_ENGINE_EVENT_ERROR:
      Stop();
      if (on_failed_) on_failed_();
      break;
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
