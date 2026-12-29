#ifndef RUNNER_SCREEN_CAPTURE_H_
#define RUNNER_SCREEN_CAPTURE_H_

#include <windows.h>

#include <cstdint>
#include <string>
#include <utility>

#include "host_error.h"

// Result of capturing the primary display as a scaled PNG base64 string.
struct ScreenCaptureResult {
  bool ok = false;
  int sw = 0;
  int sh = 0;
  int dw = 0;
  int dh = 0;
  std::string image_base64;
  std::string error;
};

// Captures the primary display via GDI StretchBlt + WIC PNG encoder.
ScreenCaptureResult CapturePrimaryScreenPngBase64();

// `hbmp` as base64 PNG, or empty when encoding fails; the bitmap stays the caller's.
// Populates `out_error` with WIC HRESULT details on failure.
std::string EncodeHBitmapPngBase64(HBITMAP hbmp,
                                   HostError* out_error = nullptr);

// Records the physical and scaled dimensions from the most recent screenshot capture.
void RecordScreenshotScale(int sw, int sh, int dw, int dh);

// Rescales coordinates from screenshot space (<= 1280 long edge) back to primary display
// pixels, refreshing cached scale if the active display resolution changed.
std::pair<int64_t, int64_t> RescaleScreenshotToPhysical(int64_t x, int64_t y);

#endif  // RUNNER_SCREEN_CAPTURE_H_
