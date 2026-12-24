#include "audio_pcm.h"

#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

namespace {

int g_failures = 0;

void Check(bool cond, const char* expr, int line) {
  if (!cond) {
    std::fprintf(stderr, "FAIL line %d: %s\n", line, expr);
    ++g_failures;
  }
}

#define EXPECT_TRUE(x) Check((x), #x, __LINE__)
#define EXPECT_FALSE(x) Check(!(x), "!(" #x ")", __LINE__)
#define EXPECT_EQ(a, b) Check((a) == (b), #a " == " #b, __LINE__)

void PushU16(std::vector<uint8_t>* out, uint16_t v) {
  out->push_back(static_cast<uint8_t>(v & 0xFFU));
  out->push_back(static_cast<uint8_t>((v >> 8U) & 0xFFU));
}

void PushU32(std::vector<uint8_t>* out, uint32_t v) {
  out->push_back(static_cast<uint8_t>(v & 0xFFU));
  out->push_back(static_cast<uint8_t>((v >> 8U) & 0xFFU));
  out->push_back(static_cast<uint8_t>((v >> 16U) & 0xFFU));
  out->push_back(static_cast<uint8_t>((v >> 24U) & 0xFFU));
}

void PushFourCC(std::vector<uint8_t>* out, const char tag[4]) {
  out->insert(out->end(), tag, tag + 4);
}

std::vector<uint8_t> BuildPcm16Wav(uint32_t sample_rate,
                                   uint16_t channels,
                                   const std::vector<int16_t>& samples,
                                   bool add_junk_chunk = false) {
  std::vector<uint8_t> wav;
  PushFourCC(&wav, "RIFF");
  PushU32(&wav, 0);  // patched below
  PushFourCC(&wav, "WAVE");
  if (add_junk_chunk) {
    PushFourCC(&wav, "JUNK");
    PushU32(&wav, 3);  // odd size tests 2-byte chunk padding
    wav.push_back(1);
    wav.push_back(2);
    wav.push_back(3);
    wav.push_back(0);
  }
  PushFourCC(&wav, "fmt ");
  PushU32(&wav, 16);
  PushU16(&wav, 1);  // PCM
  PushU16(&wav, channels);
  PushU32(&wav, sample_rate);
  PushU32(&wav, sample_rate * channels * 2);
  PushU16(&wav, static_cast<uint16_t>(channels * 2));
  PushU16(&wav, 16);
  PushFourCC(&wav, "data");
  const uint32_t data_bytes = static_cast<uint32_t>(samples.size() * 2);
  PushU32(&wav, data_bytes);
  for (int16_t s : samples) {
    PushU16(&wav, static_cast<uint16_t>(s));
  }
  const uint32_t riff_size = static_cast<uint32_t>(wav.size() - 8);
  wav[4] = static_cast<uint8_t>(riff_size & 0xFFU);
  wav[5] = static_cast<uint8_t>((riff_size >> 8U) & 0xFFU);
  wav[6] = static_cast<uint8_t>((riff_size >> 16U) & 0xFFU);
  wav[7] = static_cast<uint8_t>((riff_size >> 24U) & 0xFFU);
  return wav;
}

std::vector<uint8_t> BuildExtensibleFloatWav(uint32_t sample_rate,
                                             uint16_t channels,
                                             const std::vector<float>& samples) {
  static constexpr uint8_t kIeeeFloatGuid[16] = {
      0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x00,
      0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71,
  };
  std::vector<uint8_t> wav;
  PushFourCC(&wav, "RIFF");
  PushU32(&wav, 0);
  PushFourCC(&wav, "WAVE");
  PushFourCC(&wav, "fmt ");
  PushU32(&wav, 40);
  PushU16(&wav, 0xFFFE);  // WAVE_FORMAT_EXTENSIBLE
  PushU16(&wav, channels);
  PushU32(&wav, sample_rate);
  PushU32(&wav, sample_rate * channels * 4);
  PushU16(&wav, static_cast<uint16_t>(channels * 4));
  PushU16(&wav, 32);
  PushU16(&wav, 22);  // cbSize
  PushU16(&wav, 32);  // wValidBitsPerSample
  PushU32(&wav, 3);   // dwChannelMask (L+R)
  wav.insert(wav.end(), kIeeeFloatGuid, kIeeeFloatGuid + 16);
  PushFourCC(&wav, "data");
  PushU32(&wav, static_cast<uint32_t>(samples.size() * 4));
  for (float f : samples) {
    uint32_t bits = 0;
    std::memcpy(&bits, &f, sizeof(bits));
    PushU32(&wav, bits);
  }
  const uint32_t riff_size = static_cast<uint32_t>(wav.size() - 8);
  wav[4] = static_cast<uint8_t>(riff_size & 0xFFU);
  wav[5] = static_cast<uint8_t>((riff_size >> 8U) & 0xFFU);
  wav[6] = static_cast<uint8_t>((riff_size >> 16U) & 0xFFU);
  wav[7] = static_cast<uint8_t>((riff_size >> 24U) & 0xFFU);
  return wav;
}

void TestParseWavVariants() {
  using namespace bistre_audio;
  std::vector<int16_t> chime_samples(441, 8000);
  const auto wav = BuildPcm16Wav(44100, 1, chime_samples, /*add_junk_chunk=*/true);
  ParsedWav parsed{};
  std::string err;
  EXPECT_TRUE(ParseWavBuffer(wav, &parsed, &err));
  EXPECT_EQ(parsed.format.encoding, SampleEncoding::kPcmInt);
  EXPECT_EQ(parsed.format.sample_rate, 44100U);
  EXPECT_EQ(parsed.format.channels, 1U);
  EXPECT_EQ(parsed.format.bits_per_sample, 16U);
  EXPECT_EQ(parsed.data_length, chime_samples.size() * 2);

  const auto ext_wav = BuildExtensibleFloatWav(48000, 2, {0.25f, -0.25f, 0.5f, -0.5f});
  EXPECT_TRUE(ParseWavBuffer(ext_wav, &parsed, &err));
  EXPECT_EQ(parsed.format.encoding, SampleEncoding::kIeeeFloat);
  EXPECT_EQ(parsed.format.sample_rate, 48000U);
  EXPECT_EQ(parsed.format.channels, 2U);
  EXPECT_EQ(parsed.format.bits_per_sample, 32U);
  EXPECT_EQ(parsed.data_length, 16U);

  std::vector<uint8_t> bad = {'N', 'O', 'P', 'E'};
  EXPECT_FALSE(ParseWavBuffer(bad, &parsed, &err));
  EXPECT_EQ(err, "invalid_riff_wave_header");

  const auto empty_data = BuildPcm16Wav(16000, 1, {});
  EXPECT_FALSE(ParseWavBuffer(empty_data, &parsed, &err));
  EXPECT_EQ(err, "empty_data_chunk");
}

void TestRenderAndCaptureConversion() {
  using namespace bistre_audio;
  // Render path: 44.1 kHz mono PCM16 (CalmChime) -> 48 kHz stereo float32 (WASAPI mix).
  constexpr size_t kInFrames = 441;
  std::vector<uint8_t> in_pcm(kInFrames * 2);
  for (size_t i = 0; i < kInFrames; ++i) {
    const double t = static_cast<double>(i) / 44100.0;
    const int16_t s = static_cast<int16_t>(std::sin(2.0 * 3.14159265 * 440.0 * t) * 16000.0);
    in_pcm[i * 2] = static_cast<uint8_t>(static_cast<uint16_t>(s) & 0xFFU);
    in_pcm[i * 2 + 1] = static_cast<uint8_t>((static_cast<uint16_t>(s) >> 8U) & 0xFFU);
  }
  PcmFormat src_fmt{SampleEncoding::kPcmInt, 1, 44100, 16};
  PcmFormat mix_fmt{SampleEncoding::kIeeeFloat, 2, 48000, 32};
  std::vector<uint8_t> out_mix;
  std::string err;
  EXPECT_TRUE(ConvertAudioToTargetFormat(in_pcm.data(), in_pcm.size(), src_fmt,
                                         mix_fmt, &out_mix, &err));
  EXPECT_EQ(out_mix.size(), 480U * 2U * 4U);  // 10 ms at 48 kHz stereo float32

  // Verify left == right and non-zero bounded amplitude.
  float peak = 0.0f;
  for (size_t f = 0; f < 480; ++f) {
    float l = 0.0f;
    float r = 0.0f;
    std::memcpy(&l, out_mix.data() + f * 8, 4);
    std::memcpy(&r, out_mix.data() + f * 8 + 4, 4);
    EXPECT_TRUE(std::fabs(l - r) < 1e-6f);
    EXPECT_TRUE(std::fabs(l) <= 1.0f);
    if (std::fabs(l) > peak) peak = std::fabs(l);
  }
  EXPECT_TRUE(peak > 0.4f && peak < 0.6f);

  // Capture path: 48 kHz stereo float32 -> 16 kHz mono PCM16 (Live Voice & fallback).
  PcmFormat cap_target{SampleEncoding::kPcmInt, 1, 16000, 16};
  std::vector<uint8_t> out_cap;
  EXPECT_TRUE(ConvertAudioToTargetFormat(out_mix.data(), out_mix.size(),
                                         mix_fmt, cap_target, &out_cap, &err));
  EXPECT_EQ(out_cap.size(), 160U * 2U);  // 10 ms at 16 kHz mono PCM16

  int16_t cap_peak = 0;
  for (size_t f = 0; f < 160; ++f) {
    const uint16_t u = static_cast<uint16_t>(
        out_cap[f * 2] | (static_cast<uint16_t>(out_cap[f * 2 + 1]) << 8U));
    const int16_t s = static_cast<int16_t>(u);
    const int16_t mag = s < 0 ? static_cast<int16_t>(-s) : s;
    if (mag > cap_peak) cap_peak = mag;
  }
  EXPECT_TRUE(cap_peak > 12000 && cap_peak < 18000);
}

void TestDictationStateMachine() {
  using namespace bistre_audio;
  DictationStateMachine sm;
  EXPECT_FALSE(sm.IsBusy());
  EXPECT_EQ(sm.State(), DictationLifecycle::kIdle);

  // Start -> Busy on overlapping start -> WorkerClaim -> WorkerFinish -> Idle.
  uint32_t gen1 = 0;
  EXPECT_EQ(sm.BeginStart(&gen1), DictationStartStatus::kStarted);
  EXPECT_TRUE(gen1 > 0);
  EXPECT_TRUE(sm.IsBusy());
  uint32_t dup_gen = 0;
  EXPECT_EQ(sm.BeginStart(&dup_gen), DictationStartStatus::kBusy);

  uint32_t claimed_gen = 0;
  EXPECT_TRUE(sm.WorkerClaim(&claimed_gen));
  EXPECT_EQ(claimed_gen, gen1);
  EXPECT_EQ(sm.State(), DictationLifecycle::kActive);

  // Stop while active moves to kStopping (still busy until worker finishes).
  const DictationStopResult stop_active = sm.RequestStop();
  EXPECT_TRUE(stop_active.was_active);
  EXPECT_FALSE(stop_active.was_pending);
  EXPECT_EQ(stop_active.cancelled_generation, gen1);
  EXPECT_EQ(sm.State(), DictationLifecycle::kStopping);
  EXPECT_TRUE(sm.IsBusy());
  EXPECT_EQ(sm.BeginStart(&dup_gen), DictationStartStatus::kBusy);

  sm.WorkerFinish();
  EXPECT_FALSE(sm.IsBusy());
  EXPECT_EQ(sm.State(), DictationLifecycle::kIdle);

  // Stop while pending cancels immediately without hanging in kPending.
  uint32_t gen2 = 0;
  EXPECT_EQ(sm.BeginStart(&gen2), DictationStartStatus::kStarted);
  const DictationStopResult stop_pending = sm.RequestStop();
  EXPECT_TRUE(stop_pending.was_pending);
  EXPECT_FALSE(stop_pending.was_active);
  EXPECT_EQ(stop_pending.cancelled_generation, gen2);
  EXPECT_FALSE(sm.IsBusy());
  EXPECT_FALSE(sm.WorkerClaim(&claimed_gen));

  // Shutdown rejects future starts.
  sm.Shutdown();
  EXPECT_EQ(sm.BeginStart(&dup_gen), DictationStartStatus::kShutdown);
}

void TestErrorFormatting() {
  using namespace bistre_audio;
  EXPECT_EQ(FormatErrorCode("LoadDictation", 0x8004503AU),
            "LoadDictation=0x8004503A");
}

}  // namespace

int main() {
  TestParseWavVariants();
  TestRenderAndCaptureConversion();
  TestDictationStateMachine();
  TestErrorFormatting();
  if (g_failures != 0) {
    std::fprintf(stderr, "%d test check(s) failed.\n", g_failures);
    return EXIT_FAILURE;
  }
  std::printf("bistre_audio_tests: all checks passed.\n");
  return EXIT_SUCCESS;
}
