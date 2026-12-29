#include "host_drop.h"

#include <commctrl.h>
#include <shellapi.h>

#pragma comment(lib, "comctl32.lib")

#include <utility>

#include "screen_capture.h"
#include "utils.h"

namespace {

// Longest path DragQueryFileW can return, in UTF-16 units (the extended-length limit).
constexpr UINT kMaxPathUnits = 32767;
constexpr UINT_PTR kFileDropSubclassId = 4202;

struct FileDropState {
  std::function<void(std::vector<std::string>)> on_drop;
};

void SetError(HostError* out_error, HostError err) {
  if (out_error != nullptr) {
    *out_error = std::move(err);
  }
}

bool IsPlainLocalFile(const std::wstring& path) {
  if (IsBlockedWindowsDeviceOrUncPath(path)) return false;
  const DWORD attrs = GetFileAttributesW(path.c_str());
  return attrs != INVALID_FILE_ATTRIBUTES &&
         (attrs & FILE_ATTRIBUTE_DIRECTORY) == 0;
}

std::vector<std::string> PathsFromHDrop(HDROP drop) {
  std::vector<std::string> paths;
  const UINT count = DragQueryFileW(drop, 0xFFFFFFFF, nullptr, 0);
  for (UINT i = 0; i < count && paths.size() < kMaxDroppedFiles; ++i) {
    const UINT len = DragQueryFileW(drop, i, nullptr, 0);
    if (len == 0 || len > kMaxPathUnits) continue;
    std::wstring path(len + 1, L'\0');
    if (DragQueryFileW(drop, i, path.data(), len + 1) != len) continue;
    path.resize(len);
    if (IsPlainLocalFile(path)) paths.push_back(WideToUtf8(path));
  }
  return paths;
}

LRESULT CALLBACK FileDropSubclassProc(HWND hwnd,
                                      UINT message,
                                      WPARAM wparam,
                                      LPARAM lparam,
                                      UINT_PTR subclass_id,
                                      DWORD_PTR ref_data) noexcept {
  auto* state = reinterpret_cast<FileDropState*>(ref_data);
  if (message == WM_DROPFILES) {
    auto drop = reinterpret_cast<HDROP>(wparam);
    std::vector<std::string> paths = PathsFromHDrop(drop);
    DragFinish(drop);
    if (!paths.empty() && state != nullptr && state->on_drop) {
      state->on_drop(std::move(paths));
    }
    return 0;
  }
  if (message == WM_NCDESTROY) {
    RemoveWindowSubclass(hwnd, FileDropSubclassProc, subclass_id);
    delete state;
  }
  return DefSubclassProc(hwnd, message, wparam, lparam);
}

}  // namespace

std::vector<std::string> ClipboardFilePaths(HWND owner, HostError* out_error) {
  std::vector<std::string> paths;
  if (!IsClipboardFormatAvailable(CF_HDROP)) return paths;
  ScopedClipboard clipboard(owner);
  if (!clipboard.opened) {
    SetError(out_error,
             MakeWin32Error("CLIPBOARD_OPEN_FAILED", "Clipboard file read failed",
                            "OpenClipboard", GetLastError(),
                            "Another app may hold the clipboard lock; retry shortly."));
    return paths;
  }
  HANDLE drop = GetClipboardData(CF_HDROP);
  if (drop == nullptr) {
    const DWORD err = GetLastError();
    if (err != ERROR_SUCCESS) {
      SetError(out_error,
               MakeWin32Error("CLIPBOARD_READ_FAILED", "Clipboard file read failed",
                              "GetClipboardData(CF_HDROP)", err,
                              "Copy the files again and retry pasting."));
    }
    return paths;
  }
  return PathsFromHDrop(static_cast<HDROP>(drop));
}

std::string ClipboardImagePngBase64(HWND owner, HostError* out_error) {
  if (!IsClipboardFormatAvailable(CF_BITMAP)) return "";
  ScopedClipboard clipboard(owner);
  if (!clipboard.opened) {
    SetError(out_error,
             MakeWin32Error("CLIPBOARD_OPEN_FAILED", "Clipboard image read failed",
                            "OpenClipboard", GetLastError(),
                            "Another app may hold the clipboard lock; retry shortly."));
    return "";
  }
  // The clipboard owns this bitmap; it is read, never freed here.
  HANDLE bitmap = GetClipboardData(CF_BITMAP);
  if (bitmap == nullptr) {
    const DWORD err = GetLastError();
    if (err != ERROR_SUCCESS) {
      SetError(out_error,
               MakeWin32Error("CLIPBOARD_READ_FAILED", "Clipboard image read failed",
                              "GetClipboardData(CF_BITMAP)", err,
                              "Copy the image again and retry pasting."));
    }
    return "";
  }
  return EncodeHBitmapPngBase64(static_cast<HBITMAP>(bitmap), out_error);
}

bool RegisterFileDrop(HWND hwnd,
                      std::function<void(std::vector<std::string>)> on_drop) {
  if (hwnd == nullptr) return false;
  RevokeFileDrop(hwnd);
  auto* state = new FileDropState{std::move(on_drop)};
  if (!SetWindowSubclass(hwnd, FileDropSubclassProc, kFileDropSubclassId,
                         reinterpret_cast<DWORD_PTR>(state))) {
    delete state;
    return false;
  }
  DragAcceptFiles(hwnd, TRUE);
  return true;
}

void RevokeFileDrop(HWND hwnd) {
  if (hwnd == nullptr) return;
  DWORD_PTR ref_data = 0;
  if (GetWindowSubclass(hwnd, FileDropSubclassProc, kFileDropSubclassId,
                        &ref_data)) {
    RemoveWindowSubclass(hwnd, FileDropSubclassProc, kFileDropSubclassId);
    delete reinterpret_cast<FileDropState*>(ref_data);
  }
  DragAcceptFiles(hwnd, FALSE);
}
