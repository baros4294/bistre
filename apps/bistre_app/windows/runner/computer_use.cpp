#include "computer_use.h"

#include <objbase.h>
#include <wincodec.h>
#include <windows.h>

#pragma comment(lib, "windowscodecs.lib")

#include <algorithm>
#include <cmath>
#include <cstring>
#include <mutex>
#include <string>
#include <utility>
#include <vector>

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
    const double scale =
        static_cast<double>(kMaxScreenshotEdge) / static_cast<double>(long_edge);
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

// Rescales coordinates from screenshot space (<= 1280 long edge) back to primary display pixels,
// refreshing cached scale if the active display resolution changed since the last capture.
std::pair<int64_t, int64_t> RescaleToPhysical(int64_t x, int64_t y) {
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
  const int64_t clamped_x = (std::max<int64_t>)(0, (std::min<int64_t>)(px, s.phys_w - 1));
  const int64_t clamped_y = (std::max<int64_t>)(0, (std::min<int64_t>)(py, s.phys_h - 1));
  return {clamped_x, clamped_y};
}

int64_t GetInt64Arg(const flutter::EncodableMap& map, const char* key, int64_t fallback = 0) {
  auto it = map.find(flutter::EncodableValue(key));
  if (it == map.end()) return fallback;
  if (const auto* v32 = std::get_if<int32_t>(&it->second)) return static_cast<int64_t>(*v32);
  if (const auto* v64 = std::get_if<int64_t>(&it->second)) return *v64;
  if (const auto* vd = std::get_if<double>(&it->second)) return static_cast<int64_t>(*vd);
  return fallback;
}

std::string GetStrArg(const flutter::EncodableMap& map, const char* key) {
  auto it = map.find(flutter::EncodableValue(key));
  if (it == map.end()) return "";
  if (const auto* s = std::get_if<std::string>(&it->second)) return *s;
  return "";
}

}  // namespace

std::string EncodeHBitmapPngBase64(HBITMAP hbmp) {
  IWICImagingFactory* factory = nullptr;
  if (FAILED(CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER,
                              IID_PPV_ARGS(&factory))) || factory == nullptr) {
    return "";
  }
  std::string out;
  IWICBitmap* wic_bmp = nullptr;
  IStream* mem_stream = nullptr;
  IWICStream* wic_stream = nullptr;
  IWICBitmapEncoder* encoder = nullptr;
  IWICBitmapFrameEncode* frame = nullptr;
  if (SUCCEEDED(factory->CreateBitmapFromHBITMAP(hbmp, nullptr, WICBitmapIgnoreAlpha, &wic_bmp)) &&
      SUCCEEDED(CreateStreamOnHGlobal(nullptr, TRUE, &mem_stream)) &&
      SUCCEEDED(factory->CreateStream(&wic_stream)) &&
      SUCCEEDED(wic_stream->InitializeFromIStream(mem_stream)) &&
      SUCCEEDED(factory->CreateEncoder(GUID_ContainerFormatPng, nullptr, &encoder)) &&
      SUCCEEDED(encoder->Initialize(wic_stream, WICBitmapEncoderNoCache)) &&
      SUCCEEDED(encoder->CreateNewFrame(&frame, nullptr)) &&
      SUCCEEDED(frame->Initialize(nullptr)) &&
      SUCCEEDED(frame->WriteSource(wic_bmp, nullptr)) &&
      SUCCEEDED(frame->Commit()) &&
      SUCCEEDED(encoder->Commit())) {
    STATSTG stat{};
    HGLOBAL hglobal = nullptr;
    if (SUCCEEDED(mem_stream->Stat(&stat, STATFLAG_NONAME)) &&
        stat.cbSize.QuadPart > 0 &&
        SUCCEEDED(GetHGlobalFromStream(mem_stream, &hglobal)) &&
        hglobal != nullptr) {
      const SIZE_T alloc_size = GlobalSize(hglobal);
      const size_t exact_size = static_cast<size_t>((std::min<uint64_t>)(
          stat.cbSize.QuadPart, static_cast<uint64_t>(alloc_size)));
      const void* ptr = GlobalLock(hglobal);
      if (ptr != nullptr && exact_size > 0) {
        out = Base64EncodeBytes(static_cast<const uint8_t*>(ptr), exact_size);
      }
      if (ptr != nullptr) GlobalUnlock(hglobal);
    }
  }
  if (frame) frame->Release();
  if (encoder) encoder->Release();
  if (wic_stream) wic_stream->Release();
  if (mem_stream) mem_stream->Release();
  if (wic_bmp) wic_bmp->Release();
  factory->Release();
  return out;
}

namespace {

WORD MapVirtualKeyToken(const std::string& raw) {
  std::string k;
  k.reserve(raw.size());
  for (unsigned char c : raw) {
    k.push_back(static_cast<char>(c >= 'A' && c <= 'Z' ? c - 'A' + 'a' : c));
  }
  if (k == "ctrl" || k == "control") return VK_CONTROL;
  if (k == "shift") return VK_SHIFT;
  if (k == "alt" || k == "option") return VK_MENU;
  if (k == "win" || k == "meta" || k == "super" || k == "cmd") return VK_LWIN;
  if (k == "enter" || k == "return") return VK_RETURN;
  if (k == "esc" || k == "escape") return VK_ESCAPE;
  if (k == "tab") return VK_TAB;
  if (k == "backspace" || k == "bksp") return VK_BACK;
  if (k == "delete" || k == "del") return VK_DELETE;
  if (k == "space") return VK_SPACE;
  if (k == "up") return VK_UP;
  if (k == "down") return VK_DOWN;
  if (k == "left") return VK_LEFT;
  if (k == "right") return VK_RIGHT;
  if (k == "home") return VK_HOME;
  if (k == "end") return VK_END;
  if (k == "pageup" || k == "pgup") return VK_PRIOR;
  if (k == "pagedown" || k == "pgdn") return VK_NEXT;
  if (k.size() == 2 && k[0] == 'f' && k[1] >= '1' && k[1] <= '9') {
    return static_cast<WORD>(VK_F1 + (k[1] - '1'));
  }
  if (k == "f10") return VK_F10;
  if (k == "f11") return VK_F11;
  if (k == "f12") return VK_F12;
  if (k.size() == 1) {
    const char ch = k[0];
    if (ch >= 'a' && ch <= 'z') return static_cast<WORD>('A' + (ch - 'a'));
    if (ch >= '0' && ch <= '9') return static_cast<WORD>(ch);
  }
  return 0;
}

void SendMouseMoveAbs(int64_t x, int64_t y) {
  const int vx = GetSystemMetrics(SM_XVIRTUALSCREEN);
  const int vy = GetSystemMetrics(SM_YVIRTUALSCREEN);
  const int vw = (std::max)(1, GetSystemMetrics(SM_CXVIRTUALSCREEN));
  const int vh = (std::max)(1, GetSystemMetrics(SM_CYVIRTUALSCREEN));
  INPUT inp{};
  inp.type = INPUT_MOUSE;
  inp.mi.dwFlags = MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK;
  inp.mi.dx = static_cast<LONG>(((x - vx) * 65535) / vw);
  inp.mi.dy = static_cast<LONG>(((y - vy) * 65535) / vh);
  SendInput(1, &inp, sizeof(INPUT));
}

}  // namespace

flutter::EncodableMap ExecuteWindowsComputerUse(const flutter::EncodableMap& args) {
  flutter::EncodableMap out;
  const std::string action = GetStrArg(args, "action");
  if (action == "screenshot") {
    const int sw = GetSystemMetrics(SM_CXSCREEN);
    const int sh = GetSystemMetrics(SM_CYSCREEN);
    if (sw <= 0 || sh <= 0) {
      out[flutter::EncodableValue("ok")] = flutter::EncodableValue(false);
      out[flutter::EncodableValue("outputText")] =
          flutter::EncodableValue("Unable to read primary display bounds.");
      return out;
    }
    const auto [dw, dh] = ComputeScaledDims(sw, sh);
    ScopedScreenDc screen_dc(GetDC(nullptr));
    if (screen_dc.dc == nullptr) {
      out[flutter::EncodableValue("ok")] = flutter::EncodableValue(false);
      out[flutter::EncodableValue("outputText")] =
          flutter::EncodableValue("Unable to acquire display device context.");
      return out;
    }
    ScopedMemDc mem_dc(CreateCompatibleDC(screen_dc.dc));
    if (mem_dc.dc == nullptr) {
      out[flutter::EncodableValue("ok")] = flutter::EncodableValue(false);
      out[flutter::EncodableValue("outputText")] =
          flutter::EncodableValue("Unable to allocate compatible device context.");
      return out;
    }
    ScopedBitmap hbmp(CreateCompatibleBitmap(screen_dc.dc, dw, dh));
    if (hbmp.bmp == nullptr) {
      out[flutter::EncodableValue("ok")] = flutter::EncodableValue(false);
      out[flutter::EncodableValue("outputText")] =
          flutter::EncodableValue("Unable to allocate screenshot bitmap.");
      return out;
    }
    std::string b64;
    {
      ScopedSelectObject selected(mem_dc.dc, hbmp.bmp);
      if (!selected.valid()) {
        out[flutter::EncodableValue("ok")] = flutter::EncodableValue(false);
        out[flutter::EncodableValue("outputText")] =
            flutter::EncodableValue("Unable to select screenshot bitmap.");
        return out;
      }
      SetStretchBltMode(mem_dc.dc, HALFTONE);
      SetBrushOrgEx(mem_dc.dc, 0, 0, nullptr);
      if (!StretchBlt(mem_dc.dc, 0, 0, dw, dh, screen_dc.dc, 0, 0, sw, sh, SRCCOPY)) {
        out[flutter::EncodableValue("ok")] = flutter::EncodableValue(false);
        out[flutter::EncodableValue("outputText")] =
            flutter::EncodableValue("Unable to copy screen pixels.");
        return out;
      }
      selected.Restore();
      b64 = EncodeHBitmapPngBase64(hbmp.bmp);
    }
    if (b64.empty()) {
      out[flutter::EncodableValue("ok")] = flutter::EncodableValue(false);
      out[flutter::EncodableValue("outputText")] =
          flutter::EncodableValue("Failed to encode PNG screenshot.");
      return out;
    }
    {
      std::lock_guard<std::mutex> lock(g_scale_mutex);
      g_last_scale = {sw, sh, dw, dh};
    }
    out[flutter::EncodableValue("ok")] = flutter::EncodableValue(true);
    out[flutter::EncodableValue("outputText")] =
        flutter::EncodableValue("Captured " + std::to_string(dw) + "x" + std::to_string(dh) + " screenshot.");
    out[flutter::EncodableValue("imageBase64")] = flutter::EncodableValue(b64);
    return out;
  }

  if (action == "move" || action == "click" || action == "double_click" || action == "right_click") {
    const int64_t x = GetInt64Arg(args, "x", 0);
    const int64_t y = GetInt64Arg(args, "y", 0);
    const auto [px, py] = RescaleToPhysical(x, y);
    SendMouseMoveAbs(px, py);
    if (action != "move") {
      const DWORD down = (action == "right_click") ? MOUSEEVENTF_RIGHTDOWN : MOUSEEVENTF_LEFTDOWN;
      const DWORD up = (action == "right_click") ? MOUSEEVENTF_RIGHTUP : MOUSEEVENTF_LEFTUP;
      const int clicks = (action == "double_click") ? 2 : 1;
      std::vector<INPUT> seq;
      for (int i = 0; i < clicks; ++i) {
        INPUT d{}; d.type = INPUT_MOUSE; d.mi.dwFlags = down;
        INPUT u{}; u.type = INPUT_MOUSE; u.mi.dwFlags = up;
        seq.push_back(d);
        seq.push_back(u);
      }
      SendInput(static_cast<UINT>(seq.size()), seq.data(), sizeof(INPUT));
    }
    out[flutter::EncodableValue("ok")] = flutter::EncodableValue(true);
    out[flutter::EncodableValue("outputText")] =
        flutter::EncodableValue("Performed " + action + " at (" + std::to_string(x) + ", " + std::to_string(y) + ").");
    return out;
  }

  if (action == "scroll") {
    const int64_t x = GetInt64Arg(args, "x", 0);
    const int64_t y = GetInt64Arg(args, "y", 0);
    const int64_t dx = GetInt64Arg(args, "delta_x", 0);
    const int64_t dy = GetInt64Arg(args, "delta_y", 0);
    const auto [px, py] = RescaleToPhysical(x, y);
    SendMouseMoveAbs(px, py);
    if (dy != 0) {
      INPUT inp{};
      inp.type = INPUT_MOUSE;
      inp.mi.dwFlags = MOUSEEVENTF_WHEEL;
      inp.mi.mouseData = static_cast<DWORD>(static_cast<LONG>(-dy));
      SendInput(1, &inp, sizeof(INPUT));
    }
    if (dx != 0) {
      INPUT inp{};
      inp.type = INPUT_MOUSE;
      inp.mi.dwFlags = MOUSEEVENTF_HWHEEL;
      inp.mi.mouseData = static_cast<DWORD>(static_cast<LONG>(dx));
      SendInput(1, &inp, sizeof(INPUT));
    }
    out[flutter::EncodableValue("ok")] = flutter::EncodableValue(true);
    out[flutter::EncodableValue("outputText")] = flutter::EncodableValue("Scrolled.");
    return out;
  }

  if (action == "type") {
    const std::wstring wtext = Utf8ToWide(GetStrArg(args, "text"));
    std::vector<INPUT> seq;
    seq.reserve(wtext.size() * 2);
    for (wchar_t ch : wtext) {
      INPUT down{};
      down.type = INPUT_KEYBOARD;
      down.ki.wScan = static_cast<WORD>(ch);
      down.ki.dwFlags = KEYEVENTF_UNICODE;
      INPUT up = down;
      up.ki.dwFlags = KEYEVENTF_UNICODE | KEYEVENTF_KEYUP;
      seq.push_back(down);
      seq.push_back(up);
    }
    if (!seq.empty()) {
      SendInput(static_cast<UINT>(seq.size()), seq.data(), sizeof(INPUT));
    }
    out[flutter::EncodableValue("ok")] = flutter::EncodableValue(true);
    out[flutter::EncodableValue("outputText")] = flutter::EncodableValue("Typed text.");
    return out;
  }

  if (action == "key") {
    const std::string chord = GetStrArg(args, "key");
    std::vector<WORD> vks;
    size_t start = 0;
    while (start <= chord.size()) {
      size_t plus = chord.find('+', start);
      const std::string tok = (plus == std::string::npos)
                                  ? chord.substr(start)
                                  : chord.substr(start, plus - start);
      const WORD vk = MapVirtualKeyToken(tok);
      if (vk == 0) {
        out[flutter::EncodableValue("ok")] = flutter::EncodableValue(false);
        out[flutter::EncodableValue("outputText")] =
            flutter::EncodableValue("Unknown key token: " + tok);
        return out;
      }
      vks.push_back(vk);
      if (plus == std::string::npos) break;
      start = plus + 1;
    }
    std::vector<INPUT> seq;
    for (WORD vk : vks) {
      INPUT down{}; down.type = INPUT_KEYBOARD; down.ki.wVk = vk;
      seq.push_back(down);
    }
    for (auto it = vks.rbegin(); it != vks.rend(); ++it) {
      INPUT up{}; up.type = INPUT_KEYBOARD; up.ki.wVk = *it; up.ki.dwFlags = KEYEVENTF_KEYUP;
      seq.push_back(up);
    }
    if (!seq.empty()) {
      SendInput(static_cast<UINT>(seq.size()), seq.data(), sizeof(INPUT));
    }
    out[flutter::EncodableValue("ok")] = flutter::EncodableValue(true);
    out[flutter::EncodableValue("outputText")] = flutter::EncodableValue("Sent key chord " + chord + ".");
    return out;
  }

  out[flutter::EncodableValue("ok")] = flutter::EncodableValue(false);
  out[flutter::EncodableValue("outputText")] =
      flutter::EncodableValue("Unsupported computerUse action: " + action);
  return out;
}
