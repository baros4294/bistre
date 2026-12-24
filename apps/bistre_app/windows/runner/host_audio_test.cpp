#include "host_audio.h"

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <string>
#include <vector>

namespace {

int g_failures = 0;

void Check(bool cond, const char* expr, int line) {
  if (!cond) {
    std::fprintf(stderr, "FAIL [line %d]: %s\n", line, expr);
    ++g_failures;
  }
}

#define EXPECT(expr) Check((expr), #expr, __LINE__)

void WriteU16Le(std::vector<uint8_t>& out, size_t at, uint16_t v) {
  out[at] = static_cast<uint8_t>(v & 0xFFU);
  out[at + 1] = static_cast<uint8_t>((v >> 8) & 0xFFU);
}

void WriteU32Le(std::vector<uint8_t>& out, size_t at, uint32_t v) {
  out[at] = static_cast<uint8_t>(v & 0xFFU);
  out[at + 1] = static_cast<uint8_t>((v >> 8) & 0xFFU);
  out[at + 2] = static_cast<uint8_t>((v >> 16) & 0xFFU);
  out[at + 3] = static_cast<uint8_t>((v >> 24) & 0xFFU);
}

std::vector<uint8_t> BuildPcmWav(uint32_t sample_rate,
                                 uint16_t channels,
                                 uint16_t bits_per_sample,
                                 size_t frame_count,
                                 bool include_odd_metadata = false) {
  const uint16_t block_align =
      static_cast<uint16_t>(channels * (bits_per_sample / 8));
  const uint32_t data_bytes = static_cast<uint32_t>(frame_count * block_align);
  std::vector<uint8_t> wav;
  wav.insert(wav.end(), {'R', 'I', 'F', 'F', 0, 0, 0, 0, 'W', 'A', 'V', 'E'});
  // fmt chunk
  const size_t fmt_at = wav.size();
  wav.resize(fmt_at + 24, 0);
  std::memcpy(wav.data() + fmt_at, "fmt ", 4);
  WriteU32Le(wav, fmt_at + 4, 16);
  WriteU16Le(wav, fmt_at + 8, WAVE_FORMAT_PCM);
  WriteU16Le(wav, fmt_at + 10, channels);
  WriteU32Le(wav, fmt_at + 12, sample_rate);
  WriteU32Le(wav, fmt_at + 16, sample_rate * block_align);
  WriteU16Le(wav, fmt_at + 20, block_align);
  WriteU16Le(wav, fmt_at + 22, bits_per_sample);

  if (include_odd_metadata) {
    // 5-byte LIST payload + 1 pad byte to verify RIFF word-alignment skipping.
    const size_t list_at = wav.size();
    wav.resize(list_at + 14, 0);
    std::memcpy(wav.data() + list_at, "LIST", 4);
    WriteU32Le(wav, list_at + 4, 5);
    std::memcpy(wav.data() + list_at + 8, "HELLO", 5);
  }

  const size_t data_at = wav.size();
  wav.resize(data_at + 8 + data_bytes, 0);
  std::memcpy(wav.data() + data_at, "data", 4);
  WriteU32Le(wav, data_at + 4, data_bytes);
  for (size_t i = 0; i < data_bytes; ++i) {
    wav[data_at + 8 + i] = static_cast<uint8_t>((i * 37U + 11U) & 0xFFU);
  }
  WriteU32Le(wav, 4, static_cast<uint32_t>(wav.size() - 8));
  return wav;
}

// --- Deterministic Mock COM WASAPI Objects for Headless CI ---

struct MockWasapiState {
  HRESULT endpoint_hr = S_OK;
  std::atomic<int> open_count{0};
  std::atomic<int> render_invalidate_once{0};
  std::atomic<int> capture_invalidate_once{0};
  std::atomic<DWORD> last_init_flags{0};
  std::atomic<uint32_t> last_sample_rate{0};
  std::atomic<uint16_t> last_channels{0};
  std::atomic<size_t> render_frames_written{0};
  std::atomic<bool> capture_emit_silent_first{true};
};

MockWasapiState* g_mock_state = nullptr;

class MockRenderClient : public IAudioRenderClient {
 public:
  MockRenderClient(MockWasapiState* state,
                   HANDLE event_handle,
                   UINT32 frame_bytes,
                   std::atomic<UINT32>* padding)
      : state_(state),
        event_handle_(event_handle),
        frame_bytes_(frame_bytes),
        padding_(padding) {}

  STDMETHODIMP QueryInterface(REFIID riid, void** out) override {
    if (out == nullptr) return E_POINTER;
    if (riid == __uuidof(IUnknown) || riid == __uuidof(IAudioRenderClient)) {
      *out = static_cast<IAudioRenderClient*>(this);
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

  STDMETHODIMP GetBuffer(UINT32 num_frames, BYTE** data) override {
    if (data == nullptr) return E_POINTER;
    if (state_->render_invalidate_once.exchange(0) != 0) {
      return AUDCLNT_E_DEVICE_INVALIDATED;
    }
    scratch_.assign(static_cast<size_t>(num_frames) * frame_bytes_, 0);
    *data = scratch_.data();
    return S_OK;
  }

  STDMETHODIMP ReleaseBuffer(UINT32 num_frames, DWORD /*flags*/) override {
    state_->render_frames_written.fetch_add(num_frames);
    padding_->store(num_frames);
    if (event_handle_ != nullptr) {
      SetEvent(event_handle_);
    }
    return S_OK;
  }

 private:
  virtual ~MockRenderClient() = default;
  MockWasapiState* state_;
  HANDLE event_handle_;
  UINT32 frame_bytes_;
  std::atomic<UINT32>* padding_;
  std::vector<BYTE> scratch_;
  std::atomic<ULONG> refs_{1};
};

class MockCaptureClient : public IAudioCaptureClient {
 public:
  MockCaptureClient(MockWasapiState* state, HANDLE event_handle)
      : state_(state), event_handle_(event_handle) {}

  STDMETHODIMP QueryInterface(REFIID riid, void** out) override {
    if (out == nullptr) return E_POINTER;
    if (riid == __uuidof(IUnknown) || riid == __uuidof(IAudioCaptureClient)) {
      *out = static_cast<IAudioCaptureClient*>(this);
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

  STDMETHODIMP GetBuffer(BYTE** data,
                         UINT32* num_frames,
                         DWORD* flags,
                         UINT64* /*device_pos*/,
                         UINT64* /*qpc_pos*/) override {
    if (data == nullptr || num_frames == nullptr || flags == nullptr) {
      return E_POINTER;
    }
    packet_buf_.assign(1600 * 2, 0x2A);
    *data = packet_buf_.data();
    *num_frames = 1600;  // 100 ms @ 16 kHz mono = 3200 bytes
    const bool silent = state_->capture_emit_silent_first.exchange(false);
    *flags = silent ? AUDCLNT_BUFFERFLAGS_SILENT : 0;
    return S_OK;
  }

  STDMETHODIMP ReleaseBuffer(UINT32 /*num_frames*/) override {
    if (packets_remaining_ > 0) {
      --packets_remaining_;
    }
    if (packets_remaining_ > 0 && event_handle_ != nullptr) {
      SetEvent(event_handle_);
    }
    return S_OK;
  }

  STDMETHODIMP GetNextPacketSize(UINT32* packet_frames) override {
    if (packet_frames == nullptr) return E_POINTER;
    if (state_->capture_invalidate_once.exchange(0) != 0) {
      return AUDCLNT_E_DEVICE_INVALIDATED;
    }
    *packet_frames = (packets_remaining_ > 0) ? 1600 : 0;
    return S_OK;
  }

 private:
  virtual ~MockCaptureClient() = default;
  MockWasapiState* state_;
  HANDLE event_handle_;
  int packets_remaining_ = 2;
  std::vector<BYTE> packet_buf_;
  std::atomic<ULONG> refs_{1};
};

class MockAudioClient : public IAudioClient {
 public:
  explicit MockAudioClient(MockWasapiState* state) : state_(state) {}

  STDMETHODIMP QueryInterface(REFIID riid, void** out) override {
    if (out == nullptr) return E_POINTER;
    if (riid == __uuidof(IUnknown) || riid == __uuidof(IAudioClient)) {
      *out = static_cast<IAudioClient*>(this);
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

  STDMETHODIMP Initialize(AUDCLNT_SHAREMODE /*share_mode*/,
                          DWORD stream_flags,
                          REFERENCE_TIME /*buffer_duration*/,
                          REFERENCE_TIME /*periodicity*/,
                          const WAVEFORMATEX* format,
                          LPCGUID /*session_guid*/) override {
    if (format == nullptr) return E_POINTER;
    state_->last_init_flags.store(stream_flags);
    state_->last_sample_rate.store(format->nSamplesPerSec);
    state_->last_channels.store(format->nChannels);
    frame_bytes_ = format->nBlockAlign;
    return S_OK;
  }

  STDMETHODIMP GetBufferSize(UINT32* num_buffer_frames) override {
    if (num_buffer_frames == nullptr) return E_POINTER;
    *num_buffer_frames = 4096;
    return S_OK;
  }

  STDMETHODIMP GetStreamLatency(REFERENCE_TIME* latency) override {
    if (latency == nullptr) return E_POINTER;
    *latency = 100000;
    return S_OK;
  }

  STDMETHODIMP GetCurrentPadding(UINT32* num_padding_frames) override {
    if (num_padding_frames == nullptr) return E_POINTER;
    // Simulate drain: each padding query reports previous value then decays to 0.
    const UINT32 cur = padding_.exchange(0);
    *num_padding_frames = cur;
    if (cur > 0 && event_handle_ != nullptr) {
      SetEvent(event_handle_);
    }
    return S_OK;
  }

  STDMETHODIMP IsFormatSupported(AUDCLNT_SHAREMODE /*share_mode*/,
                                 const WAVEFORMATEX* /*format*/,
                                 WAVEFORMATEX** closest_match) override {
    if (closest_match != nullptr) *closest_match = nullptr;
    return S_OK;
  }

  STDMETHODIMP GetMixFormat(WAVEFORMATEX** /*device_format*/) override {
    return E_NOTIMPL;
  }

  STDMETHODIMP GetDevicePeriod(REFERENCE_TIME* def_period,
                               REFERENCE_TIME* min_period) override {
    if (def_period != nullptr) *def_period = 100000;
    if (min_period != nullptr) *min_period = 30000;
    return S_OK;
  }

  STDMETHODIMP Start() override {
    if (event_handle_ != nullptr) {
      SetEvent(event_handle_);
    }
    return S_OK;
  }

  STDMETHODIMP Stop() override { return S_OK; }
  STDMETHODIMP Reset() override { return S_OK; }

  STDMETHODIMP SetEventHandle(HANDLE event_handle) override {
    event_handle_ = event_handle;
    return S_OK;
  }

  STDMETHODIMP GetService(REFIID riid, void** out) override {
    if (out == nullptr) return E_POINTER;
    if (riid == __uuidof(IAudioRenderClient)) {
      *out = new MockRenderClient(state_, event_handle_, frame_bytes_, &padding_);
      return S_OK;
    }
    if (riid == __uuidof(IAudioCaptureClient)) {
      *out = new MockCaptureClient(state_, event_handle_);
      return S_OK;
    }
    *out = nullptr;
    return E_NOINTERFACE;
  }

 private:
  virtual ~MockAudioClient() = default;
  MockWasapiState* state_;
  HANDLE event_handle_ = nullptr;
  UINT32 frame_bytes_ = 2;
  std::atomic<UINT32> padding_{0};
  std::atomic<ULONG> refs_{1};
};

class MockDevice : public IMMDevice {
 public:
  explicit MockDevice(MockWasapiState* state) : state_(state) {}

  STDMETHODIMP QueryInterface(REFIID riid, void** out) override {
    if (out == nullptr) return E_POINTER;
    if (riid == __uuidof(IUnknown) || riid == __uuidof(IMMDevice)) {
      *out = static_cast<IMMDevice*>(this);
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

  STDMETHODIMP Activate(REFIID iid,
                        DWORD /*cls_ctx*/,
                        PROPVARIANT* /*params*/,
                        void** out) override {
    if (out == nullptr) return E_POINTER;
    if (iid == __uuidof(IAudioClient)) {
      state_->open_count.fetch_add(1);
      *out = new MockAudioClient(state_);
      return S_OK;
    }
    *out = nullptr;
    return E_NOINTERFACE;
  }

  STDMETHODIMP OpenPropertyStore(DWORD /*access*/,
                                 IPropertyStore** /*props*/) override {
    return E_NOTIMPL;
  }
  STDMETHODIMP GetId(LPWSTR* /*id*/) override { return E_NOTIMPL; }
  STDMETHODIMP GetState(DWORD* state) override {
    if (state == nullptr) return E_POINTER;
    *state = DEVICE_STATE_ACTIVE;
    return S_OK;
  }

 private:
  virtual ~MockDevice() = default;
  MockWasapiState* state_;
  std::atomic<ULONG> refs_{1};
};

class MockDeviceEnumerator : public IMMDeviceEnumerator {
 public:
  explicit MockDeviceEnumerator(MockWasapiState* state) : state_(state) {}

  STDMETHODIMP QueryInterface(REFIID riid, void** out) override {
    if (out == nullptr) return E_POINTER;
    if (riid == __uuidof(IUnknown) || riid == __uuidof(IMMDeviceEnumerator)) {
      *out = static_cast<IMMDeviceEnumerator*>(this);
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

  STDMETHODIMP EnumAudioEndpoints(EDataFlow /*flow*/,
                                  DWORD /*mask*/,
                                  IMMDeviceCollection** /*devices*/) override {
    return E_NOTIMPL;
  }

  STDMETHODIMP GetDefaultAudioEndpoint(EDataFlow /*flow*/,
                                       ERole /*role*/,
                                       IMMDevice** out_device) override {
    if (out_device == nullptr) return E_POINTER;
    if (FAILED(state_->endpoint_hr)) {
      *out_device = nullptr;
      return state_->endpoint_hr;
    }
    *out_device = new MockDevice(state_);
    return S_OK;
  }

  STDMETHODIMP GetDevice(LPCWSTR /*id*/, IMMDevice** /*device*/) override {
    return E_NOTIMPL;
  }
  STDMETHODIMP RegisterEndpointNotificationCallback(
      IMMNotificationClient* /*client*/) override {
    return S_OK;
  }
  STDMETHODIMP UnregisterEndpointNotificationCallback(
      IMMNotificationClient* /*client*/) override {
    return S_OK;
  }

 private:
  virtual ~MockDeviceEnumerator() = default;
  MockWasapiState* state_;
  std::atomic<ULONG> refs_{1};
};

HRESULT CreateMockEnumerator(IMMDeviceEnumerator** out) {
  if (out == nullptr || g_mock_state == nullptr) return E_POINTER;
  *out = new MockDeviceEnumerator(g_mock_state);
  return S_OK;
}

void TestWavParserAndFormats() {
  const auto chime_wav = BuildPcmWav(44100, 1, 16, 441);
  ParsedWav parsed{};
  AudioResult res = ParsePcmWav(chime_wav.data(), chime_wav.size(), &parsed);
  EXPECT(res.ok);
  EXPECT(parsed.format.nSamplesPerSec == 44100);
  EXPECT(parsed.format.nChannels == 1);
  EXPECT(parsed.format.wBitsPerSample == 16);
  EXPECT(parsed.data_size == 441 * 2);

  const auto live_wav = BuildPcmWav(24000, 1, 16, 480, /*include_odd_metadata=*/true);
  ParsedWav live_parsed{};
  res = ParsePcmWav(live_wav.data(), live_wav.size(), &live_parsed);
  EXPECT(res.ok);
  EXPECT(live_parsed.format.nSamplesPerSec == 24000);
  EXPECT(live_parsed.data_size == 480 * 2);
  EXPECT(!SamePcmWaveFormat(parsed.format, live_parsed.format));
  EXPECT(SamePcmWaveFormat(parsed.format, parsed.format));

  const WAVEFORMATEX cap_fmt = BuildCaptureWaveFormat();
  EXPECT(cap_fmt.wFormatTag == WAVE_FORMAT_PCM);
  EXPECT(cap_fmt.nChannels == 1);
  EXPECT(cap_fmt.nSamplesPerSec == 16000);
  EXPECT(cap_fmt.wBitsPerSample == 16);
  EXPECT(cap_fmt.nBlockAlign == 2);
  EXPECT(cap_fmt.nAvgBytesPerSec == 32000);

  // Invalid inputs must fail with wav_parse stage.
  std::vector<uint8_t> bad_magic = {'B', 'A', 'D', '!', 0, 0, 0, 0, 'W', 'A', 'V', 'E'};
  EXPECT(!ParsePcmWav(bad_magic.data(), bad_magic.size(), &parsed).ok);
  EXPECT(ParsePcmWav(nullptr, 0, &parsed).stage == "wav_parse");

  constexpr uint16_t kWaveFormatIeeeFloat = 0x0003;
  auto non_pcm = BuildPcmWav(44100, 1, 16, 100);
  WriteU16Le(non_pcm, 20, kWaveFormatIeeeFloat);
  EXPECT(!ParsePcmWav(non_pcm.data(), non_pcm.size(), &parsed).ok);

  auto empty_data = BuildPcmWav(44100, 1, 16, 0);
  EXPECT(!ParsePcmWav(empty_data.data(), empty_data.size(), &parsed).ok);

  EXPECT(FormatHResultHex(HRESULT_FROM_WIN32(ERROR_NOT_FOUND)) == "0x80070490");
  EXPECT(FormatHResultHex(AUDCLNT_E_DEVICE_INVALIDATED) == "0x88890004");
  EXPECT(IsRecoverableWasapiError(AUDCLNT_E_DEVICE_INVALIDATED));
  EXPECT(IsRecoverableWasapiError(AUDCLNT_E_SERVICE_NOT_RUNNING));
  EXPECT(!IsRecoverableWasapiError(HRESULT_FROM_WIN32(ERROR_NOT_FOUND)));
}

void TestRealWasapiComActivationAndHeadlessPaths() {
  HostAudio audio;
  const AudioResult probe = audio.ProbeWasapiComActivation();
  EXPECT(probe.ok);

  // Exercise real render endpoint open (succeeds on hardware, returns structured
  // ERROR_NOT_FOUND / AUDCLNT error on headless CI runners without audio hardware).
  std::mutex m;
  std::condition_variable cv;
  bool done = false;
  AudioResult render_res;
  const auto wav = BuildPcmWav(44100, 1, 16, 441);
  audio.PlayWavBytes(wav, /*wait_for_completion=*/true,
                     [&](const AudioResult& r) {
                       std::lock_guard<std::mutex> lock(m);
                       render_res = r;
                       done = true;
                       cv.notify_one();
                     });
  {
    std::unique_lock<std::mutex> lock(m);
    EXPECT(cv.wait_for(lock, std::chrono::seconds(5), [&]() { return done; }));
  }
  if (!render_res.ok) {
    EXPECT(!render_res.stage.empty());
    EXPECT(!render_res.message.empty());
    EXPECT(render_res.hr == HRESULT_FROM_WIN32(ERROR_NOT_FOUND) ||
           IsRecoverableWasapiError(render_res.hr) || FAILED(render_res.hr));
  }

  done = false;
  AudioResult cap_res;
  audio.StartMicCapture(
      [&](const AudioResult& r) {
        std::lock_guard<std::mutex> lock(m);
        cap_res = r;
        done = true;
        cv.notify_one();
      },
      [](std::vector<uint8_t>) {});
  {
    std::unique_lock<std::mutex> lock(m);
    EXPECT(cv.wait_for(lock, std::chrono::seconds(5), [&]() { return done; }));
  }
  if (cap_res.ok) {
    audio.StopMicCapture();
  } else {
    EXPECT(!cap_res.stage.empty());
    EXPECT(!cap_res.message.empty());
    EXPECT(cap_res.hr == HRESULT_FROM_WIN32(ERROR_NOT_FOUND) ||
           IsRecoverableWasapiError(cap_res.hr) || FAILED(cap_res.hr));
  }
  audio.Shutdown();
}

void TestDeterministicErrorPathsAndRecovery() {
  // 1. Deterministic ERROR_NOT_FOUND on both render and capture.
  {
    MockWasapiState state;
    state.endpoint_hr = HRESULT_FROM_WIN32(ERROR_NOT_FOUND);
    g_mock_state = &state;
    HostAudio audio(&CreateMockEnumerator);

    std::mutex m;
    std::condition_variable cv;
    bool done = false;
    AudioResult res;
    audio.PlayWavBytes(BuildPcmWav(44100, 1, 16, 441), true,
                       [&](const AudioResult& r) {
                         std::lock_guard<std::mutex> lock(m);
                         res = r;
                         done = true;
                         cv.notify_one();
                       });
    {
      std::unique_lock<std::mutex> lock(m);
      EXPECT(cv.wait_for(lock, std::chrono::seconds(5), [&]() { return done; }));
    }
    EXPECT(!res.ok);
    EXPECT(res.stage == "wasapi_get_default_render_endpoint");
    EXPECT(res.hr == HRESULT_FROM_WIN32(ERROR_NOT_FOUND));

    done = false;
    audio.StartMicCapture(
        [&](const AudioResult& r) {
          std::lock_guard<std::mutex> lock(m);
          res = r;
          done = true;
          cv.notify_one();
        },
        [](std::vector<uint8_t>) {});
    {
      std::unique_lock<std::mutex> lock(m);
      EXPECT(cv.wait_for(lock, std::chrono::seconds(5), [&]() { return done; }));
    }
    EXPECT(!res.ok);
    EXPECT(res.stage == "wasapi_get_default_capture_endpoint");
    EXPECT(res.hr == HRESULT_FROM_WIN32(ERROR_NOT_FOUND));
    audio.Shutdown();
    g_mock_state = nullptr;
  }

  // 2. Deterministic AUDCLNT_E_DEVICE_INVALIDATED recovery + 44.1 kHz & 24 kHz render.
  {
    MockWasapiState state;
    state.render_invalidate_once.store(1);
    g_mock_state = &state;
    HostAudio audio(&CreateMockEnumerator);

    std::mutex m;
    std::condition_variable cv;
    bool done = false;
    AudioResult res;
    audio.PlayWavBytes(BuildPcmWav(44100, 1, 16, 512), true,
                       [&](const AudioResult& r) {
                         std::lock_guard<std::mutex> lock(m);
                         res = r;
                         done = true;
                         cv.notify_one();
                       });
    {
      std::unique_lock<std::mutex> lock(m);
      EXPECT(cv.wait_for(lock, std::chrono::seconds(5), [&]() { return done; }));
    }
    EXPECT(res.ok);
    EXPECT(state.open_count.load() == 2);  // Initial open + single recovery reopen
    EXPECT((state.last_init_flags.load() & AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM) != 0);
    EXPECT((state.last_init_flags.load() & AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY) != 0);
    EXPECT(state.render_frames_written.load() == 512);

    // 24 kHz Live Voice clip
    done = false;
    audio.PlayWavBytes(BuildPcmWav(24000, 1, 16, 240), true,
                       [&](const AudioResult& r) {
                         std::lock_guard<std::mutex> lock(m);
                         res = r;
                         done = true;
                         cv.notify_one();
                       });
    {
      std::unique_lock<std::mutex> lock(m);
      EXPECT(cv.wait_for(lock, std::chrono::seconds(5), [&]() { return done; }));
    }
    EXPECT(res.ok);
    EXPECT(state.last_sample_rate.load() == 24000);
    EXPECT(state.render_frames_written.load() == 512 + 240);

    // 3. Deterministic 16 kHz mono capture + AUDCLNT_E_DEVICE_INVALIDATED recovery.
    state.capture_invalidate_once.store(1);
    bool cap_started = false;
    std::vector<std::vector<uint8_t>> chunks;
    audio.StartMicCapture(
        [&](const AudioResult& r) {
          std::lock_guard<std::mutex> lock(m);
          res = r;
          cap_started = true;
          cv.notify_one();
        },
        [&](std::vector<uint8_t> pcm) {
          std::lock_guard<std::mutex> lock(m);
          chunks.push_back(std::move(pcm));
          cv.notify_one();
        });
    {
      std::unique_lock<std::mutex> lock(m);
      EXPECT(cv.wait_for(lock, std::chrono::seconds(5),
                         [&]() { return cap_started && chunks.size() >= 2; }));
    }
    audio.StopMicCapture();
    EXPECT(res.ok);
    EXPECT(state.last_sample_rate.load() == 16000);
    EXPECT(state.last_channels.load() == 1);
    EXPECT(chunks.size() >= 2);
    EXPECT(chunks[0].size() == HostAudio::kMicChunkBytes);
    EXPECT(chunks[0][0] == 0x00);  // First packet was AUDCLNT_BUFFERFLAGS_SILENT
    EXPECT(chunks[1].size() == HostAudio::kMicChunkBytes);
    EXPECT(chunks[1][0] == 0x2A);  // Second packet was real audio payload

    audio.Shutdown();
    g_mock_state = nullptr;
  }
}

void TestIdleConstructionAndShutdown() {
  MockWasapiState state;
  g_mock_state = &state;
  HostAudio audio(&CreateMockEnumerator);
  audio.StopMicCapture();
  audio.StopPlayback();
  audio.Shutdown();
  EXPECT(state.open_count.load() == 0);
  g_mock_state = nullptr;
}

}  // namespace

int main() {
  TestWavParserAndFormats();
  TestIdleConstructionAndShutdown();
  TestRealWasapiComActivationAndHeadlessPaths();
  TestDeterministicErrorPathsAndRecovery();
  if (g_failures > 0) {
    std::fprintf(stderr, "bistre_host_audio_test: %d failure(s)\n", g_failures);
    return 1;
  }
  std::printf("bistre_host_audio_test: ALL PASSED\n");
  return 0;
}
