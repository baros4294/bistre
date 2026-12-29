#include "screen_capture.h"

#include <objbase.h>
#include <wincodec.h>
#include <windows.h>

#pragma comment(lib, "windowscodecs.lib")

#include <algorithm>
#include <cmath>
#include <mutex>
#include <string>
#include <utility>

#include "utils.h"

namespace {

constexpr int kMaxScreenshotEdge = 1280;

struct ScreenshotScale {
  int phys_w = 0;
  int phys_h = 0;
  int scaled_w = 0;
  int scaled_h = 0;
};

std::mutex g_scale_mutex;
ScreenshotScale g_last_scale;

std::pair<int, int> ComputeScaledDims(int sw, int sh) {
  int dw = sw;
  int dh = sh;
  const int long_edge = (std::max)(sw, sh);
  if (long_edge > kMaxScreenshotEdge) {
    const double scale = static_cast<double>(kMaxScreenshotEdge) /
                         static_cast<double>(long_edge);
    dw = (std::max)(1, static_cast<int>(sw * scale));
    dh = (std::max)(1, static_cast<int>(sh * scale));
  }
  return {dw, dh};
}

struct ScopedScreenDc {
  HDC dc = nullptr;
  explicit ScopedScreenDc(HDC h) : dc(h) {}
  ~ScopedScreenDc() {
    if (dc != nullptr) ReleaseDC(nullptr, dc);
  }
  ScopedScreenDc(const ScopedScreenDc&) = delete;
  ScopedScreenDc& operator=(const ScopedScreenDc&) = delete;
};

struct ScopedMemDc {
  HDC dc = nullptr;
  explicit ScopedMemDc(HDC h) : dc(h) {}
  ~ScopedMemDc() {
    if (dc != nullptr) DeleteDC(dc);
  }
  ScopedMemDc(const ScopedMemDc&) = delete;
  ScopedMemDc& operator=(const ScopedMemDc&) = delete;
};

struct ScopedBitmap {
  HBITMAP bmp = nullptr;
  explicit ScopedBitmap(HBITMAP h) : bmp(h) {}
  ~ScopedBitmap() {
    if (bmp != nullptr) DeleteObject(bmp);
  }
  ScopedBitmap(const ScopedBitmap&) = delete;
  ScopedBitmap& operator=(const ScopedBitmap&) = delete;
};

struct ScopedSelectObject {
  HDC dc = nullptr;
  HGDIOBJ old = nullptr;
  ScopedSelectObject(HDC target_dc, HGDIOBJ obj) : dc(target_dc) {
    if (dc != nullptr && obj != nullptr) {
      old = SelectObject(dc, obj);
    }
  }
  bool valid() const { return old != nullptr && old != HGDI_ERROR; }
  void Restore() {
    if (dc != nullptr && valid()) {
      SelectObject(dc, old);
    }
    dc = nullptr;
    old = nullptr;
  }
  ~ScopedSelectObject() { Restore(); }
  ScopedSelectObject(const ScopedSelectObject&) = delete;
  ScopedSelectObject& operator=(const ScopedSelectObject&) = delete;
};

struct ScopedGlobalLock {
  HGLOBAL handle = nullptr;
  const void* ptr = nullptr;
  explicit ScopedGlobalLock(HGLOBAL h) : handle(h) {
    if (handle != nullptr) {
      ptr = GlobalLock(handle);
    }
  }
  ~ScopedGlobalLock() {
    if (ptr != nullptr && handle != nullptr) {
      GlobalUnlock(handle);
    }
  }
  ScopedGlobalLock(const ScopedGlobalLock&) = delete;
  ScopedGlobalLock& operator=(const ScopedGlobalLock&) = delete;
};

void SetError(HostError* out_error, HostError err) {
  if (out_error != nullptr) {
    *out_error = std::move(err);
  }
}

}  // namespace

void RecordScreenshotScale(int sw, int sh, int dw, int dh) {
  std::lock_guard<std::mutex> lock(g_scale_mutex);
  g_last_scale = {sw, sh, dw, dh};
}

std::pair<int64_t, int64_t> RescaleScreenshotToPhysical(int64_t x, int64_t y) {
  const int live_w = GetSystemMetrics(SM_CXSCREEN);
  const int live_h = GetSystemMetrics(SM_CYSCREEN);
  ScreenshotScale s;
  {
    std::lock_guard<std::mutex> lock(g_scale_mutex);
    if (live_w > 0 && live_h > 0 &&
        (g_last_scale.phys_w != live_w || g_last_scale.phys_h != live_h ||
         g_last_scale.scaled_w <= 0 || g_last_scale.scaled_h <= 0)) {
      const auto [dw, dh] = ComputeScaledDims(live_w, live_h);
      g_last_scale = {live_w, live_h, dw, dh};
    }
    s = g_last_scale;
  }
  if (s.phys_w <= 0 || s.phys_h <= 0 || s.scaled_w <= 0 || s.scaled_h <= 0) {
    return {x, y};
  }
  const int64_t px = static_cast<int64_t>(
      std::llround(static_cast<double>(x) * static_cast<double>(s.phys_w) /
                   static_cast<double>(s.scaled_w)));
  const int64_t py = static_cast<int64_t>(
      std::llround(static_cast<double>(y) * static_cast<double>(s.phys_h) /
                   static_cast<double>(s.scaled_h)));
  const int64_t clamped_x =
      (std::max<int64_t>)(0, (std::min<int64_t>)(px, s.phys_w - 1));
  const int64_t clamped_y =
      (std::max<int64_t>)(0, (std::min<int64_t>)(py, s.phys_h - 1));
  return {clamped_x, clamped_y};
}

std::string EncodeHBitmapPngBase64(HBITMAP hbmp, HostError* out_error) {
  if (hbmp == nullptr) {
    SetError(out_error,
             MakeHostError("WIC_INVALID_BITMAP", "PNG encoding failed",
                           "Bitmap handle is null",
                           "Capture or copy a valid bitmap before encoding."));
    return "";
  }
  ScopedComPtr<IWICImagingFactory> factory;
  HRESULT hr = CoCreateInstance(CLSID_WICImagingFactory, nullptr,
                                CLSCTX_INPROC_SERVER,
                                IID_PPV_ARGS(&factory.ptr));
  if (FAILED(hr) || factory.ptr == nullptr) {
    SetError(out_error,
             MakeHResultError("WIC_ENCODE_FAILED", "PNG encoding failed",
                              "CoCreateInstance(CLSID_WICImagingFactory)",
                              FAILED(hr) ? hr : E_POINTER,
                              "Verify Windows Imaging Component is available."));
    return "";
  }
  ScopedComPtr<IWICBitmap> wic_bmp;
  ScopedComPtr<IStream> mem_stream;
  ScopedComPtr<IWICStream> wic_stream;
  ScopedComPtr<IWICBitmapEncoder> encoder;
  ScopedComPtr<IWICBitmapFrameEncode> frame;

  const char* stage = "CreateBitmapFromHBITMAP";
  hr = factory.ptr->CreateBitmapFromHBITMAP(hbmp, nullptr,
                                            WICBitmapIgnoreAlpha, &wic_bmp.ptr);
  if (SUCCEEDED(hr)) {
    stage = "CreateStreamOnHGlobal";
    hr = CreateStreamOnHGlobal(nullptr, TRUE, &mem_stream.ptr);
  }
  if (SUCCEEDED(hr)) {
    stage = "IWICImagingFactory::CreateStream";
    hr = factory.ptr->CreateStream(&wic_stream.ptr);
  }
  if (SUCCEEDED(hr)) {
    stage = "IWICStream::InitializeFromIStream";
    hr = wic_stream.ptr->InitializeFromIStream(mem_stream.ptr);
  }
  if (SUCCEEDED(hr)) {
    stage = "IWICImagingFactory::CreateEncoder";
    hr = factory.ptr->CreateEncoder(GUID_ContainerFormatPng, nullptr,
                                    &encoder.ptr);
  }
  if (SUCCEEDED(hr)) {
    stage = "IWICBitmapEncoder::Initialize";
    hr = encoder.ptr->Initialize(wic_stream.ptr, WICBitmapEncoderNoCache);
  }
  if (SUCCEEDED(hr)) {
    stage = "IWICBitmapEncoder::CreateNewFrame";
    hr = encoder.ptr->CreateNewFrame(&frame.ptr, nullptr);
  }
  if (SUCCEEDED(hr)) {
    stage = "IWICBitmapFrameEncode::Initialize";
    hr = frame.ptr->Initialize(nullptr);
  }
  if (SUCCEEDED(hr)) {
    stage = "IWICBitmapFrameEncode::WriteSource";
    hr = frame.ptr->WriteSource(wic_bmp.ptr, nullptr);
  }
  if (SUCCEEDED(hr)) {
    stage = "IWICBitmapFrameEncode::Commit";
    hr = frame.ptr->Commit();
  }
  if (SUCCEEDED(hr)) {
    stage = "IWICBitmapEncoder::Commit";
    hr = encoder.ptr->Commit();
  }
  if (FAILED(hr)) {
    SetError(out_error,
             MakeHResultError("WIC_ENCODE_FAILED", "PNG encoding failed", stage,
                              hr, "Retry capturing or copying the image."));
    return "";
  }

  STATSTG stat{};
  hr = mem_stream.ptr->Stat(&stat, STATFLAG_NONAME);
  if (FAILED(hr) || stat.cbSize.QuadPart == 0) {
    SetError(out_error,
             MakeHResultError("WIC_ENCODE_FAILED", "PNG encoding failed",
                              "IStream::Stat", FAILED(hr) ? hr : E_FAIL,
                              "Retry capturing or copying the image."));
    return "";
  }
  HGLOBAL hglobal = nullptr;
  hr = GetHGlobalFromStream(mem_stream.ptr, &hglobal);
  if (FAILED(hr) || hglobal == nullptr) {
    SetError(out_error,
             MakeHResultError("WIC_ENCODE_FAILED", "PNG encoding failed",
                              "GetHGlobalFromStream",
                              FAILED(hr) ? hr : E_POINTER,
                              "Retry capturing or copying the image."));
    return "";
  }
  const SIZE_T alloc_size = GlobalSize(hglobal);
  const size_t exact_size = static_cast<size_t>((std::min<uint64_t>)(
      stat.cbSize.QuadPart, static_cast<uint64_t>(alloc_size)));
  ScopedGlobalLock locked(hglobal);
  if (locked.ptr == nullptr || exact_size == 0) {
    SetError(out_error,
             MakeWin32Error("WIC_ENCODE_FAILED", "PNG encoding failed",
                            "GlobalLock", GetLastError(),
                            "Retry capturing or copying the image."));
    return "";
  }
  return Base64EncodeBytes(static_cast<const uint8_t*>(locked.ptr), exact_size);
}

ScreenCaptureResult CapturePrimaryScreenPngBase64() {
  ScreenCaptureResult res;
  res.sw = GetSystemMetrics(SM_CXSCREEN);
  res.sh = GetSystemMetrics(SM_CYSCREEN);
  if (res.sw <= 0 || res.sh <= 0) {
    res.error =
        MakeHostError("SCREEN_CAPTURE_FAILED", "Screen capture failed",
                      "GetSystemMetrics returned non-positive display bounds",
                      "Verify an active desktop session is attached.")
            .message;
    return res;
  }
  const auto [dw, dh] = ComputeScaledDims(res.sw, res.sh);
  res.dw = dw;
  res.dh = dh;
  ScopedScreenDc screen_dc(GetDC(nullptr));
  if (screen_dc.dc == nullptr) {
    res.error =
        MakeWin32Error("SCREEN_CAPTURE_FAILED", "Screen capture failed",
                       "GetDC(nullptr)", GetLastError(),
                       "Verify an active desktop session is attached.")
            .message;
    return res;
  }
  ScopedMemDc mem_dc(CreateCompatibleDC(screen_dc.dc));
  if (mem_dc.dc == nullptr) {
    res.error =
        MakeWin32Error("SCREEN_CAPTURE_FAILED", "Screen capture failed",
                       "CreateCompatibleDC", GetLastError(),
                       "Close GDI-heavy apps and retry.")
            .message;
    return res;
  }
  ScopedBitmap hbmp(CreateCompatibleBitmap(screen_dc.dc, dw, dh));
  if (hbmp.bmp == nullptr) {
    res.error =
        MakeWin32Error("SCREEN_CAPTURE_FAILED", "Screen capture failed",
                       "CreateCompatibleBitmap", GetLastError(),
                       "Free memory or GDI handles and retry.")
            .message;
    return res;
  }
  HostError encode_err;
  {
    ScopedSelectObject selected(mem_dc.dc, hbmp.bmp);
    if (!selected.valid()) {
      res.error =
          MakeWin32Error("SCREEN_CAPTURE_FAILED", "Screen capture failed",
                         "SelectObject", GetLastError(),
                         "Retry capturing the screen.")
              .message;
      return res;
    }
    SetStretchBltMode(mem_dc.dc, HALFTONE);
    SetBrushOrgEx(mem_dc.dc, 0, 0, nullptr);
    if (!StretchBlt(mem_dc.dc, 0, 0, dw, dh, screen_dc.dc, 0, 0, res.sw, res.sh,
                    SRCCOPY)) {
      res.error =
          MakeWin32Error("SCREEN_CAPTURE_FAILED", "Screen capture failed",
                         "StretchBlt", GetLastError(),
                         "Ensure the desktop is unlocked and retry.")
              .message;
      return res;
    }
    selected.Restore();
    res.image_base64 = EncodeHBitmapPngBase64(hbmp.bmp, &encode_err);
  }
  if (res.image_base64.empty()) {
    res.error = !encode_err.message.empty()
                    ? encode_err.message
                    : MakeHostError("SCREEN_CAPTURE_FAILED",
                                    "Screen capture failed",
                                    "WIC PNG encoding produced empty output",
                                    "Retry capturing the screen.")
                          .message;
    return res;
  }
  res.ok = true;
  return res;
}
