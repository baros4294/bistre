#include "host_clipboard.h"

#include <cstdint>
#include <cstring>
#include <limits>
#include <utility>
#include <vector>

namespace {

// Most pixels and largest side of a copied picture (Dart scales larger ones down first).
constexpr uint64_t kMaxCopiedDimension = 16384;
constexpr uint64_t kMaxCopiedPixels = 4096ULL * 4096ULL;
constexpr uint64_t kMaxCopiedBytes = kMaxCopiedPixels * 4ULL;

void SetError(HostError* out_error, HostError err) {
  if (out_error != nullptr) {
    *out_error = std::move(err);
  }
}

// A bottom-up 32-bit BGRA `BITMAPV5HEADER` bitmap of `rgba`, or null when out of memory.
ScopedGlobalMem DibV5(const std::vector<uint8_t>& rgba,
                      int64_t width,
                      int64_t height,
                      HostError* out_error) {
  BITMAPV5HEADER header{};
  header.bV5Size = sizeof(header);
  header.bV5Width = static_cast<LONG>(width);
  header.bV5Height = static_cast<LONG>(height);
  header.bV5Planes = 1;
  header.bV5BitCount = 32;
  header.bV5Compression = BI_BITFIELDS;
  header.bV5SizeImage = static_cast<DWORD>(rgba.size());
  header.bV5RedMask = 0x00FF0000;
  header.bV5GreenMask = 0x0000FF00;
  header.bV5BlueMask = 0x000000FF;
  header.bV5AlphaMask = 0xFF000000;
  header.bV5CSType = LCS_sRGB;
  header.bV5Intent = LCS_GM_IMAGES;

  ScopedGlobalMem mem(GlobalAlloc(GMEM_MOVEABLE, sizeof(header) + rgba.size()));
  if (mem.handle == nullptr) {
    SetError(out_error,
             MakeWin32Error("CLIPBOARD_ALLOC_FAILED", "Clipboard image copy failed",
                            "GlobalAlloc(CF_DIBV5)", GetLastError(),
                            "Close memory-intensive apps or copy a smaller image."));
    return ScopedGlobalMem{};
  }
  auto* out = static_cast<uint8_t*>(GlobalLock(mem.handle));
  if (out == nullptr) {
    SetError(out_error,
             MakeWin32Error("CLIPBOARD_ALLOC_FAILED", "Clipboard image copy failed",
                            "GlobalLock(CF_DIBV5)", GetLastError(),
                            "Retry copying the image."));
    return ScopedGlobalMem{};
  }
  std::memcpy(out, &header, sizeof(header));
  uint8_t* pixels = out + sizeof(header);
  const size_t stride = static_cast<size_t>(width) * 4;
  for (int64_t y = 0; y < height; ++y) {
    const uint8_t* src =
        rgba.data() + static_cast<size_t>(height - 1 - y) * stride;
    uint8_t* dst = pixels + static_cast<size_t>(y) * stride;
    for (size_t x = 0; x < stride; x += 4) {
      dst[x] = src[x + 2];
      dst[x + 1] = src[x + 1];
      dst[x + 2] = src[x];
      dst[x + 3] = src[x + 3];
    }
  }
  GlobalUnlock(mem.handle);
  return mem;
}

ScopedGlobalMem GlobalBytes(const std::vector<uint8_t>& bytes) {
  ScopedGlobalMem mem(GlobalAlloc(GMEM_MOVEABLE, bytes.size()));
  if (mem.handle == nullptr) return ScopedGlobalMem{};
  void* out = GlobalLock(mem.handle);
  if (out == nullptr) return ScopedGlobalMem{};
  std::memcpy(out, bytes.data(), bytes.size());
  GlobalUnlock(mem.handle);
  return mem;
}

}  // namespace

bool CopyPictureToClipboard(HWND owner,
                            const flutter::EncodableMap& args,
                            HostError* out_error) {
  const auto* rgba = GetBytesArg(args, "rgba");
  const auto* png = GetBytesArg(args, "png");
  const int64_t width = GetIntArg(args, "width", 0);
  const int64_t height = GetIntArg(args, "height", 0);
  if (rgba == nullptr || width <= 0 || height <= 0) {
    SetError(out_error,
             MakeHostError("CLIPBOARD_INVALID_ARGS", "Clipboard image copy failed",
                           "Image bytes or dimensions are missing",
                           "Provide non-empty RGBA pixel data with positive width and height."));
    return false;
  }
  const uint64_t w = static_cast<uint64_t>(width);
  const uint64_t h = static_cast<uint64_t>(height);
  if (w > kMaxCopiedDimension || h > kMaxCopiedDimension ||
      h > kMaxCopiedPixels / w) {
    SetError(out_error,
             MakeHostError("CLIPBOARD_IMAGE_TOO_LARGE", "Clipboard image copy failed",
                           "Image dimensions exceed the 16384 px side or 16 MP pixel cap",
                           "Resize the image before copying."));
    return false;
  }
  const uint64_t stride = w * 4ULL;
  if (stride > std::numeric_limits<size_t>::max() / h) {
    SetError(out_error,
             MakeHostError("CLIPBOARD_IMAGE_TOO_LARGE", "Clipboard image copy failed",
                           "Image byte size overflows host address space",
                           "Resize the image before copying."));
    return false;
  }
  const uint64_t expected_bytes = stride * h;
  if (expected_bytes > kMaxCopiedBytes ||
      expected_bytes >
          std::numeric_limits<DWORD>::max() - sizeof(BITMAPV5HEADER) ||
      expected_bytes >
          std::numeric_limits<size_t>::max() - sizeof(BITMAPV5HEADER) ||
      rgba->size() != static_cast<size_t>(expected_bytes)) {
    SetError(out_error,
             MakeHostError("CLIPBOARD_INVALID_ARGS", "Clipboard image copy failed",
                           "RGBA buffer length does not match image dimensions",
                           "Re-encode the image as straight 32-bit RGBA and retry."));
    return false;
  }

  ScopedGlobalMem dib = DibV5(*rgba, width, height, out_error);
  if (dib.handle == nullptr) return false;

  ScopedGlobalMem png_mem =
      (png != nullptr && !png->empty()) ? GlobalBytes(*png) : ScopedGlobalMem{};

  ScopedClipboard clipboard(owner);
  if (!clipboard.opened) {
    SetError(out_error,
             MakeWin32Error("CLIPBOARD_OPEN_FAILED", "Clipboard image copy failed",
                            "OpenClipboard", GetLastError(),
                            "Another app may hold the clipboard lock; retry shortly."));
    return false;
  }
  if (!EmptyClipboard()) {
    SetError(out_error,
             MakeWin32Error("CLIPBOARD_WRITE_FAILED", "Clipboard image copy failed",
                            "EmptyClipboard", GetLastError(),
                            "Retry copying the image."));
    return false;
  }
  // The clipboard owns each block it accepts; one it refuses stays ours to free.
  if (SetClipboardData(CF_DIBV5, dib.handle) == nullptr) {
    SetError(out_error,
             MakeWin32Error("CLIPBOARD_WRITE_FAILED", "Clipboard image copy failed",
                            "SetClipboardData(CF_DIBV5)", GetLastError(),
                            "Retry copying the image."));
    return false;
  }
  dib.ReleaseOwnership();

  const UINT png_format = RegisterClipboardFormatW(L"PNG");
  if (png_mem.handle != nullptr && png_format != 0 &&
      SetClipboardData(png_format, png_mem.handle) != nullptr) {
    png_mem.ReleaseOwnership();
  }
  return true;
}
