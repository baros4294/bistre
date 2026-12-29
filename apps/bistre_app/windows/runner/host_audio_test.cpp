#include "host_audio.h"
#include "host_audio_pcm.h"

#include <ksmedia.h>

#include <atomic>
#include <chrono>
#include <cmath>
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

std::vector<uint8_t> BuildFloat32Wav(uint32_t sample_rate,
                                     uint16_t channels,
                                     size_t frame_count) {
  const uint16_t block_align = static_cast<uint16_t>(channels * 4);
  const uint32_t data_bytes = static_cast<uint32_t>(frame_count * block_align);
  std::vector<uint8_t> wav;
  wav.insert(wav.end(), {'R', 'I', 'F', 'F', 0, 0, 0, 0, 'W', 'A', 'V', 'E'});
  const size_t fmt_at = wav.size();
  wav.resize(fmt_at + 24, 0);
  std::memcpy(wav.data() + fmt_at, "fmt ", 4);
  WriteU32Le(wav, fmt_at + 4, 16);
  WriteU16Le(wav, fmt_at + 8, WAVE_FORMAT_IEEE_FLOAT);
  WriteU16Le(wav, fmt_at + 10, channels);
  WriteU32Le(wav, fmt_at + 12, sample_rate);
  WriteU32Le(wav, fmt_at + 16, sample_rate * block_align);
  WriteU16Le(wav, fmt_at + 20, block_align);
  WriteU16Le(wav, fmt_at + 22, 32);

  const size_t data_at = wav.size();
  wav.resize(data_at + 8 + data_bytes, 0);
  std::memcpy(wav.data() + data_at, "data", 4);
  WriteU32Le(wav, data_at + 4, data_bytes);
  for (size_t f = 0; f < frame_count; ++f) {
    const float sample = 0.5f;
    for (uint16_t c = 0; c < channels; ++c) {
      std::memcpy(wav.data() + data_at + 8 + (f * channels + c) * 4, &sample,
                  sizeof(float));
    }
  }
  WriteU32Le(wav, 4, static_cast<uint32_t>(wav.size() - 8));
  return wav;
}

WAVEFORMATEX* AllocExtensibleFloatMixFormat(uint32_t sample_rate,
                                            uint16_t channels) {
  auto* ext = static_cast<WAVEFORMATEXTENSIBLE*>(
      CoTaskMemAlloc(sizeof(WAVEFORMATEXTENSIBLE)));
  if (ext == nullptr) return nullptr;
  std::memset(ext, 0, sizeof(WAVEFORMATEXTENSIBLE));
  ext->Format.wFormatTag = WAVE_FORMAT_EXTENSIBLE;
  ext->Format.nChannels = channels;
  ext->Format.nSamplesPerSec = sample_rate;
  ext->Format.wBitsPerSample = 32;
  ext->Format.nBlockAlign = static_cast<uint16_t>(channels * 4);
  ext->Format.nAvgBytesPerSec = sample_rate * ext->Format.nBlockAlign;
  ext->Format.cbSize = 22;
  ext->Samples.wValidBitsPerSample = 32;
  ext->dwChannelMask = (channels == 2) ? (SPEAKER_FRONT_LEFT | SPEAKER_FRONT_RIGHT)
                                       : 0x3F;
  ext->SubFormat = KSDATAFORMAT_SUBTYPE_IEEE_FLOAT;
  return &ext->Format;
}

// --- Deterministic Mock COM WASAPI Objects for Headless CI ---

struct MockWasapiState {
  HRESULT endpoint_hr = S_OK;
  bool fallback_enum_has_device = false;
  bool default_device_in_use = false;
  bool reject_event_callback = false;
  bool reject_mix_format = false;
  bool require_zero_buffer_duration = false;
  bool stall_render_padding = false;
  bool switch_render_format_on_reopen = false;
  HRESULT render_get_buffer_hr = S_OK;
  uint32_t render_mix_rate = 48000;
  uint16_t render_mix_channels = 2;
  uint32_t capture_mix_rate = 48000;
  uint16_t capture_mix_channels = 4;
  std::atomic<int> open_count{0};
  std::atomic<int> render_invalidate_once{0};
  std::atomic<int> capture_invalidate_once{0};
  std::atomic<DWORD> last_init_flags{0};
  std::atomic<REFERENCE_TIME> last_buffer_duration{-1};
  std::atomic<uint32_t> last_sample_rate{0};
  std::atomic<uint16_t> last_channels{0};
  std::atomic<size_t> render_frames_written{0};
  std::atomic<bool> prefilled_before_start{false};
  std::atomic<bool> capture_emit_silent_first{true};
};

MockWasapiState* g_mock_state = nullptr;

class MockRenderClient : public IAudioRenderClient {
 public:
  MockRenderClient(MockWasapiState* state,
                   HANDLE event_handle,
                   UINT32 frame_bytes,
                   std::atomic<UINT32>* padding,
                   std::atomic<bool>* started)
      : state_(state),
        event_handle_(event_handle),
        frame_bytes_(frame_bytes),
        padding_(padding),
        started_(started) {}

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
    if (FAILED(state_->render_get_buffer_hr)) {
      return state_->render_get_buffer_hr;
    }
    if (state_->render_invalidate_once.exchange(0) != 0) {
      return AUDCLNT_E_DEVICE_INVALIDATED;
    }
    scratch_.assign(static_cast<size_t>(num_frames) * frame_bytes_, 0);
    *data = scratch_.data();
    return S_OK;
  }

  STDMETHODIMP ReleaseBuffer(UINT32 num_frames, DWORD /*flags*/) override {
    if (!started_->load()) {
      state_->prefilled_before_start.store(true);
    }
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
  std::atomic<bool>* started_;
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
    // 100 ms @ 48 kHz = 4800 frames, 4 channels float32 = 76800 bytes.
    const uint16_t ch = state_->capture_mix_channels;
    const UINT32 frames = state_->capture_mix_rate / 10;
    packet_buf_.resize(static_cast<size_t>(frames) * ch * sizeof(float));
    const float val = 0.25f;
    for (size_t i = 0; i < static_cast<size_t>(frames) * ch; ++i) {
      std::memcpy(packet_buf_.data() + i * sizeof(float), &val, sizeof(float));
    }
    *data = packet_buf_.data();
    *num_frames = frames;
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
    *packet_frames =
        (packets_remaining_ > 0) ? (state_->capture_mix_rate / 10) : 0;
    return S_OK;
  }

 private:
  virtual ~MockCaptureClient() = default;
  MockWasapiState* state_;
  HANDLE event_handle_;
  int packets_remaining_ = 3;
  std::vector<BYTE> packet_buf_;
  std::atomic<ULONG> refs_{1};
};

class MockAudioClient : public IAudioClient {
 public:
  MockAudioClient(MockWasapiState* state, EDataFlow flow, bool fail_in_use)
      : state_(state), flow_(flow), fail_in_use_(fail_in_use) {}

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
                          REFERENCE_TIME buffer_duration,
                          REFERENCE_TIME /*periodicity*/,
                          const WAVEFORMATEX* format,
                          LPCGUID /*session_guid*/) override {
    if (format == nullptr) return E_POINTER;
    if (fail_in_use_) {
      return AUDCLNT_E_DEVICE_IN_USE;
    }
    if (state_->reject_event_callback &&
        (stream_flags & AUDCLNT_STREAMFLAGS_EVENTCALLBACK) != 0) {
      return AUDCLNT_E_EVENTHANDLE_NOT_EXPECTED;
    }
    if (state_->require_zero_buffer_duration && buffer_duration != 0) {
      return AUDCLNT_E_BUFFER_SIZE_NOT_ALIGNED;
    }
    if (state_->reject_mix_format && format->nChannels > 2) {
      return AUDCLNT_E_UNSUPPORTED_FORMAT;
    }
    // Enforce real Windows behavior: reject mono PCM16 if MixFormat is multichannel float.
    if (format->wFormatTag == WAVE_FORMAT_PCM && format->nChannels == 1 &&
        (stream_flags & AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM) != 0) {
      return AUDCLNT_E_UNSUPPORTED_FORMAT;
    }
    state_->last_init_flags.store(stream_flags);
    state_->last_buffer_duration.store(buffer_duration);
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
    if (state_->stall_render_padding) {
      *num_padding_frames = 4096;
      return S_OK;
    }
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
    if (state_->reject_mix_format && closest_match != nullptr) {
      *closest_match = AllocExtensibleFloatMixFormat(48000, 2);
      return (*closest_match != nullptr) ? S_FALSE : E_OUTOFMEMORY;
    }
    if (closest_match != nullptr) *closest_match = nullptr;
    return AUDCLNT_E_UNSUPPORTED_FORMAT;
  }

  STDMETHODIMP GetMixFormat(WAVEFORMATEX** device_format) override {
    if (device_format == nullptr) return E_POINTER;
    uint32_t rate = (flow_ == eRender) ? state_->render_mix_rate
                                       : state_->capture_mix_rate;
    uint16_t ch = (flow_ == eRender) ? state_->render_mix_channels
                                     : state_->capture_mix_channels;
    if (flow_ == eRender && state_->switch_render_format_on_reopen &&
        state_->open_count.load() >= 2) {
      rate = 44100;
      ch = 6;
    }
    *device_format = AllocExtensibleFloatMixFormat(rate, ch);
    return (*device_format != nullptr) ? S_OK : E_OUTOFMEMORY;
  }

  STDMETHODIMP GetDevicePeriod(REFERENCE_TIME* def_period,
                               REFERENCE_TIME* min_period) override {
    if (def_period != nullptr) *def_period = 100000;
    if (min_period != nullptr) *min_period = 30000;
    return S_OK;
  }

  STDMETHODIMP Start() override {
    started_.store(true);
    if (event_handle_ != nullptr) {
      SetEvent(event_handle_);
    }
    return S_OK;
  }

  STDMETHODIMP Stop() override {
    started_.store(false);
    return S_OK;
  }
  STDMETHODIMP Reset() override { return S_OK; }

  STDMETHODIMP SetEventHandle(HANDLE event_handle) override {
    event_handle_ = event_handle;
    return S_OK;
  }

  STDMETHODIMP GetService(REFIID riid, void** out) override {
    if (out == nullptr) return E_POINTER;
    if (riid == __uuidof(IAudioRenderClient)) {
      *out = new MockRenderClient(state_, event_handle_, frame_bytes_,
                                  &padding_, &started_);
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
  EDataFlow flow_;
  bool fail_in_use_ = false;
  HANDLE event_handle_ = nullptr;
  UINT32 frame_bytes_ = 8;
  std::atomic<UINT32> padding_{0};
  std::atomic<bool> started_{false};
  std::atomic<ULONG> refs_{1};
};

class MockDevice : public IMMDevice {
 public:
  MockDevice(MockWasapiState* state,
             EDataFlow flow,
             const wchar_t* device_id = nullptr,
             bool fail_in_use = false)
      : state_(state),
        flow_(flow),
        device_id_(device_id != nullptr ? device_id : L""),
        fail_in_use_(fail_in_use) {}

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
      *out = new MockAudioClient(state_, flow_, fail_in_use_);
      return S_OK;
    }
    *out = nullptr;
    return E_NOINTERFACE;
  }

  STDMETHODIMP OpenPropertyStore(DWORD /*access*/,
                                 IPropertyStore** /*props*/) override {
    return E_NOTIMPL;
  }
  STDMETHODIMP GetId(LPWSTR* id) override {
    if (id == nullptr) return E_POINTER;
    if (device_id_.empty()) return E_NOTIMPL;
    const size_t bytes = (device_id_.size() + 1) * sizeof(wchar_t);
    auto* copy = static_cast<wchar_t*>(CoTaskMemAlloc(bytes));
    if (copy == nullptr) return E_OUTOFMEMORY;
    std::memcpy(copy, device_id_.c_str(), bytes);
    *id = copy;
    return S_OK;
  }
  STDMETHODIMP GetState(DWORD* state) override {
    if (state == nullptr) return E_POINTER;
    *state = DEVICE_STATE_ACTIVE;
    return S_OK;
  }

 private:
  virtual ~MockDevice() = default;
  MockWasapiState* state_;
  EDataFlow flow_;
  std::wstring device_id_;
  bool fail_in_use_ = false;
  std::atomic<ULONG> refs_{1};
};

class MockDeviceCollection : public IMMDeviceCollection {
 public:
  MockDeviceCollection(MockWasapiState* state, EDataFlow flow, UINT count)
      : state_(state), flow_(flow), count_(count) {}

  STDMETHODIMP QueryInterface(REFIID riid, void** out) override {
    if (out == nullptr) return E_POINTER;
    if (riid == __uuidof(IUnknown) || riid == __uuidof(IMMDeviceCollection)) {
      *out = static_cast<IMMDeviceCollection*>(this);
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

  STDMETHODIMP GetCount(UINT* pcDevices) override {
    if (pcDevices == nullptr) return E_POINTER;
    *pcDevices = count_;
    return S_OK;
  }

  STDMETHODIMP Item(UINT nDevice, IMMDevice** ppDevice) override {
    if (ppDevice == nullptr) return E_POINTER;
    if (nDevice >= count_) return E_INVALIDARG;
    *ppDevice = new MockDevice(state_, flow_, L"fallback-active-endpoint", false);
    return S_OK;
  }

 private:
  virtual ~MockDeviceCollection() = default;
  MockWasapiState* state_;
  EDataFlow flow_;
  UINT count_;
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

  STDMETHODIMP EnumAudioEndpoints(EDataFlow flow,
                                  DWORD /*mask*/,
                                  IMMDeviceCollection** devices) override {
    if (devices == nullptr) return E_POINTER;
    *devices = new MockDeviceCollection(
        state_, flow, state_->fallback_enum_has_device ? 1U : 0U);
    return S_OK;
  }

  STDMETHODIMP GetDefaultAudioEndpoint(EDataFlow flow,
                                       ERole /*role*/,
                                       IMMDevice** out_device) override {
    if (out_device == nullptr) return E_POINTER;
    if (FAILED(state_->endpoint_hr)) {
      *out_device = nullptr;
      return state_->endpoint_hr;
    }
    *out_device = new MockDevice(state_, flow, L"default-endpoint",
                                 state_->default_device_in_use);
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

void TestWavParserAndPcmConversion() {
  const auto chime_wav = BuildPcmWav(44100, 1, 16, 441);
  ParsedWavBuffer parsed{};
  AudioResult res = ParsePcmWav(chime_wav.data(), chime_wav.size(), &parsed);
  EXPECT(res.ok);
  EXPECT(parsed.format.sample_rate == 44100);
  EXPECT(parsed.format.channels == 1);
  EXPECT(parsed.format.bits_per_sample == 16);
  EXPECT(parsed.data_size == 441 * 2);

  const auto live_wav =
      BuildPcmWav(24000, 1, 16, 480, /*include_odd_metadata=*/true);
  ParsedWavBuffer live_parsed{};
  res = ParsePcmWav(live_wav.data(), live_wav.size(), &live_parsed);
  EXPECT(res.ok);
  EXPECT(live_parsed.format.sample_rate == 24000);
  EXPECT(live_parsed.data_size == 480 * 2);
  EXPECT(!SamePcmFormat(parsed.format, live_parsed.format));
  EXPECT(SamePcmFormat(parsed.format, parsed.format));

  // IEEE float32 WAV parsing.
  const auto float_wav = BuildFloat32Wav(48000, 2, 128);
  ParsedWavBuffer float_parsed{};
  res = ParsePcmWav(float_wav.data(), float_wav.size(), &float_parsed);
  EXPECT(res.ok);
  EXPECT(float_parsed.format.sample_kind == PcmSampleKind::kF32);
  EXPECT(float_parsed.format.channels == 2);

  // Convert 44.1 kHz mono S16 -> 48 kHz 6-ch F32 (surround MixFormat).
  PcmFormat surround_fmt{};
  surround_fmt.sample_kind = PcmSampleKind::kF32;
  surround_fmt.channels = 6;
  surround_fmt.sample_rate = 48000;
  surround_fmt.bits_per_sample = 32;
  surround_fmt.valid_bits_per_sample = 32;
  surround_fmt.block_align = 24;
  std::vector<uint8_t> converted;
  EXPECT(ConvertPcmToFormat(parsed.format, chime_wav.data() + parsed.data_offset,
                            parsed.data_size, surround_fmt, &converted));
  EXPECT(converted.size() == 480 * 24);
  float fl = 0.0f, fr = 0.0f, c_ch = 0.0f;
  std::memcpy(&fl, converted.data(), sizeof(float));
  std::memcpy(&fr, converted.data() + 4, sizeof(float));
  std::memcpy(&c_ch, converted.data() + 8, sizeof(float));
  EXPECT(std::fabs(fl - fr) < 1e-6f);
  EXPECT(std::fabs(c_ch) < 1e-6f);

  const WAVEFORMATEX cap_fmt = BuildCaptureWaveFormat();
  EXPECT(cap_fmt.wFormatTag == WAVE_FORMAT_PCM);
  EXPECT(cap_fmt.nChannels == 1);
  EXPECT(cap_fmt.nSamplesPerSec == 16000);
  EXPECT(cap_fmt.wBitsPerSample == 16);
  EXPECT(cap_fmt.nBlockAlign == 2);
  EXPECT(cap_fmt.nAvgBytesPerSec == 32000);

  // Invalid inputs must fail with wav_parse stage.
  std::vector<uint8_t> bad_magic = {'B', 'A', 'D', '!', 0,   0,
                                    0,   0,   'W', 'A', 'V', 'E'};
  EXPECT(!ParsePcmWav(bad_magic.data(), bad_magic.size(), &parsed).ok);
  EXPECT(ParsePcmWav(nullptr, 0, &parsed).stage == "wav_parse");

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

void TestDeterministicMixFormatAndRecovery() {
  // 1. Deterministic ERROR_NOT_FOUND with empty EnumAudioEndpoints.
  {
    MockWasapiState state;
    state.endpoint_hr = HRESULT_FROM_WIN32(ERROR_NOT_FOUND);
    state.fallback_enum_has_device = false;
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

  // 2. Endpoint fallback via EnumAudioEndpoints + timer-driven fallback when
  //    EVENTCALLBACK is rejected by a driver.
  {
    MockWasapiState state;
    state.endpoint_hr = HRESULT_FROM_WIN32(ERROR_NOT_FOUND);
    state.fallback_enum_has_device = true;
    state.reject_event_callback = true;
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
    EXPECT(res.ok);
    EXPECT((state.last_init_flags.load() & AUDCLNT_STREAMFLAGS_EVENTCALLBACK) == 0);
    EXPECT((state.last_init_flags.load() & AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM) == 0);
    EXPECT(state.last_sample_rate.load() == 48000);
    EXPECT(state.last_channels.load() == 2);
    EXPECT(state.prefilled_before_start.load());
    audio.Shutdown();
    g_mock_state = nullptr;
  }

  // 3. MixFormat negotiation (48 kHz 2-ch float32 render, 48 kHz 4-ch float32 capture)
  //    + AUDCLNT_E_DEVICE_INVALIDATED single-retry recovery.
  {
    MockWasapiState state;
    state.render_invalidate_once.store(1);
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
    EXPECT(res.ok);
    EXPECT(state.open_count.load() == 2);
    EXPECT((state.last_init_flags.load() & AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM) == 0);
    EXPECT(state.last_sample_rate.load() == 48000);
    EXPECT(state.last_channels.load() == 2);
    EXPECT(state.render_frames_written.load() == 480);

    // 24 kHz Live Voice clip resampled to 48 kHz MixFormat (240 -> 480 frames).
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
    EXPECT(state.render_frames_written.load() == 480 + 480);

    // 48 kHz 4-ch float32 capture downmixed + resampled to 16 kHz mono PCM16.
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
    EXPECT(state.last_sample_rate.load() == 48000);
    EXPECT(state.last_channels.load() == 4);
    EXPECT(chunks.size() >= 2);
    EXPECT(chunks[0].size() == HostAudio::kMicChunkBytes);
    // First packet was AUDCLNT_BUFFERFLAGS_SILENT -> all zero bytes.
    EXPECT(chunks[0][0] == 0x00 && chunks[0][1] == 0x00);
    EXPECT(chunks[1].size() == HostAudio::kMicChunkBytes);
    // Second packet had 0.25f -> ~8192 signed 16-bit LE.
    const int16_t s1 = static_cast<int16_t>(
        static_cast<uint16_t>(chunks[1][0]) |
        (static_cast<uint16_t>(chunks[1][1]) << 8));
    EXPECT(s1 > 7000 && s1 < 9000);

    audio.Shutdown();
    g_mock_state = nullptr;
  }
}

void TestResilientEndpointAndFormatFallbacks() {
  // 1. Default endpoint locked (AUDCLNT_E_DEVICE_IN_USE) falls through to active
  //    endpoint from EnumAudioEndpoints.
  {
    MockWasapiState state;
    state.default_device_in_use = true;
    state.fallback_enum_has_device = true;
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
    EXPECT(res.ok);
    EXPECT(state.render_frames_written.load() == 480);
    audio.Shutdown();
    g_mock_state = nullptr;
  }

  // 2. MixFormat 6-ch rejected with AUDCLNT_E_UNSUPPORTED_FORMAT falls back to
  //    IsFormatSupported closest match (48 kHz 2-ch float) + timer duration=0.
  {
    MockWasapiState state;
    state.render_mix_channels = 6;
    state.reject_mix_format = true;
    state.reject_event_callback = true;
    state.require_zero_buffer_duration = true;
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
    EXPECT(res.ok);
    EXPECT(state.last_channels.load() == 2);
    EXPECT(state.last_buffer_duration.load() == 0);
    EXPECT((state.last_init_flags.load() & AUDCLNT_STREAMFLAGS_EVENTCALLBACK) == 0);
    audio.Shutdown();
    g_mock_state = nullptr;
  }

  // 3. GetBuffer failure reports wasapi_render_get_buffer (not wasapi_start_render).
  {
    MockWasapiState state;
    state.render_get_buffer_hr = AUDCLNT_E_BUFFER_TOO_LARGE;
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
    EXPECT(res.stage == "wasapi_render_get_buffer");
    EXPECT(res.hr == AUDCLNT_E_BUFFER_TOO_LARGE);
    audio.Shutdown();
    g_mock_state = nullptr;
  }

  // 4. Recoverable AUDCLNT_E_DEVICE_INVALIDATED onto a different endpoint format
  //    (48 kHz 2-ch -> 44.1 kHz 6-ch) recomputes frame geometry cleanly.
  {
    MockWasapiState state;
    state.render_invalidate_once.store(1);
    state.switch_render_format_on_reopen = true;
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
    EXPECT(res.ok);
    EXPECT(state.open_count.load() == 2);
    EXPECT(state.last_sample_rate.load() == 44100);
    EXPECT(state.last_channels.load() == 6);
    EXPECT(state.render_frames_written.load() == 441);
    audio.Shutdown();
    g_mock_state = nullptr;
  }

  // 5. Permanently full render buffer fails cleanly with wasapi_render_stalled.
  {
    MockWasapiState state;
    state.reject_event_callback = true;
    state.stall_render_padding = true;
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
    EXPECT(res.stage == "wasapi_render_stalled");
    EXPECT(res.hr == HRESULT_FROM_WIN32(ERROR_TIMEOUT));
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
  TestWavParserAndPcmConversion();
  TestIdleConstructionAndShutdown();
  TestRealWasapiComActivationAndHeadlessPaths();
  TestDeterministicMixFormatAndRecovery();
  TestResilientEndpointAndFormatFallbacks();
  if (g_failures > 0) {
    std::fprintf(stderr, "bistre_host_audio_test: %d failure(s)\n", g_failures);
    return 1;
  }
  std::printf("bistre_host_audio_test: ALL PASSED\n");
  return 0;
}
