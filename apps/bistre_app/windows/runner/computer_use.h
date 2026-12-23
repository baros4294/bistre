#ifndef RUNNER_COMPUTER_USE_H_
#define RUNNER_COMPUTER_USE_H_

#include <flutter/encodable_value.h>
#include <windows.h>

#include <string>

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
std::string EncodeHBitmapPngBase64(HBITMAP hbmp);

// Runs one computer-use action (screenshot, pointer, keyboard) from the Dart host
// channel arguments and returns its result map.
flutter::EncodableMap ExecuteWindowsComputerUse(const flutter::EncodableMap& args);

#endif  // RUNNER_COMPUTER_USE_H_
