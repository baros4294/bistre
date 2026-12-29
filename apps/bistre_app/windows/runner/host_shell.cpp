#include "host_shell.h"

#include <shellapi.h>

#include <algorithm>
#include <vector>

#include "host_tray.h"
#include "utils.h"

namespace {

constexpr DWORD kMaxExtendedPathChars = 32768;

std::wstring GetCurrentExecutablePath(HostError* out_error) {
  std::vector<wchar_t> buf(260);
  while (buf.size() <= kMaxExtendedPathChars) {
    const DWORD cap = static_cast<DWORD>(buf.size());
    const DWORD len = GetModuleFileNameW(nullptr, buf.data(), cap);
    if (len == 0) {
      if (out_error != nullptr) {
        *out_error = MakeWin32Error(
            "AUTO_START_PATH_FAILED", "Auto-start update failed",
            "GetModuleFileNameW", GetLastError(),
            "Verify Bistre is launched from a readable local path.");
      }
      return L"";
    }
    if (len < cap) {
      return std::wstring(buf.data(), len);
    }
    if (buf.size() >= kMaxExtendedPathChars) {
      if (out_error != nullptr) {
        *out_error = MakeHostError(
            "AUTO_START_PATH_TOO_LONG", "Auto-start update failed",
            "Executable path exceeds 32768 UTF-16 units",
            "Move Bistre to a shorter directory path.");
      }
      return L"";
    }
    const size_t next_size = (std::min)(
        buf.size() * 2, static_cast<size_t>(kMaxExtendedPathChars));
    buf.resize(next_size);
  }
  return L"";
}

}  // namespace

bool SetWindowsAutoStartEntry(bool enable, HostError* out_error) {
  constexpr wchar_t kAutoStartRegKey[] =
      L"Software\\Microsoft\\Windows\\CurrentVersion\\Run";
  constexpr wchar_t kAutoStartValueName[] = L"Bistre";
  ScopedRegKey reg;
  const LSTATUS open_st = RegOpenKeyExW(
      HKEY_CURRENT_USER, kAutoStartRegKey, 0, KEY_SET_VALUE, &reg.key);
  if (open_st != ERROR_SUCCESS) {
    if (out_error != nullptr) {
      *out_error = MakeWin32Error(
          "AUTO_START_REG_OPEN_FAILED", "Auto-start update failed",
          "RegOpenKeyExW(HKCU Run)", static_cast<DWORD>(open_st),
          "Check registry permissions for the current user Run key.");
    }
    return false;
  }
  if (enable) {
    const std::wstring exe_path = GetCurrentExecutablePath(out_error);
    if (exe_path.empty()) return false;
    const std::wstring quoted = std::wstring(L"\"") + exe_path + L"\"";
    const LSTATUS set_st = RegSetValueExW(
        reg.key, kAutoStartValueName, 0, REG_SZ,
        reinterpret_cast<const BYTE*>(quoted.c_str()),
        static_cast<DWORD>((quoted.size() + 1) * sizeof(wchar_t)));
    if (set_st != ERROR_SUCCESS) {
      if (out_error != nullptr) {
        *out_error = MakeWin32Error(
            "AUTO_START_REG_WRITE_FAILED", "Auto-start update failed",
            "RegSetValueExW(Bistre)", static_cast<DWORD>(set_st),
            "Check registry write permissions or security software.");
      }
      return false;
    }
    return true;
  }
  const LSTATUS del_st = RegDeleteValueW(reg.key, kAutoStartValueName);
  if (del_st != ERROR_SUCCESS && del_st != ERROR_FILE_NOT_FOUND) {
    if (out_error != nullptr) {
      *out_error = MakeWin32Error(
          "AUTO_START_REG_DELETE_FAILED", "Auto-start update failed",
          "RegDeleteValueW(Bistre)", static_cast<DWORD>(del_st),
          "Check registry write permissions for the current user Run key.");
    }
    return false;
  }
  return true;
}

bool OpenLocalFolder(HWND owner, const std::wstring& path, HostError* out_err) {
  // Only existing local directories: never executables, shortcuts, or UNC shares
  // (probing a share sends SMB credentials and can leak the user's NTLM hash).
  if (IsBlockedWindowsDeviceOrUncPath(path)) {
    *out_err = MakeHostError(
        "OPEN_FOLDER_BLOCKED", "Open folder failed",
        "Path is empty, a UNC share, or a Windows device namespace",
        "Provide a local directory path.");
    return false;
  }
  const DWORD attrs = GetFileAttributesW(path.c_str());
  if (attrs == INVALID_FILE_ATTRIBUTES) {
    *out_err = MakeWin32Error("OPEN_FOLDER_NOT_FOUND", "Open folder failed",
                              "GetFileAttributesW", GetLastError(),
                              "Verify the folder exists and is accessible.");
    return false;
  }
  if ((attrs & FILE_ATTRIBUTE_DIRECTORY) == 0) {
    *out_err = MakeHostError("OPEN_FOLDER_NOT_DIR", "Open folder failed",
                             "Target path is not a directory",
                             "Use openFile for regular files.");
    return false;
  }
  const INT_PTR res = reinterpret_cast<INT_PTR>(ShellExecuteW(
      owner, L"explore", path.c_str(), nullptr, nullptr, SW_SHOWNORMAL));
  if (res <= 32) {
    *out_err = MakeWin32Error("OPEN_FOLDER_EXEC_FAILED", "Open folder failed",
                              "ShellExecuteW(explore)", static_cast<DWORD>(res),
                              "Verify Windows Explorer is available and retry.");
    return false;
  }
  return true;
}

bool OpenLocalFile(HWND owner, const std::wstring& path, HostError* out_err) {
  if (IsBlockedOpenExtension(path)) {
    *out_err = MakeHostError(
        "OPEN_FILE_BLOCKED", "Open file rejected",
        "Path is a UNC share, device path, or blocked executable/script type",
        "Open only non-executable local files.");
    return false;
  }
  const DWORD attrs = GetFileAttributesW(path.c_str());
  if (attrs == INVALID_FILE_ATTRIBUTES) {
    *out_err = MakeWin32Error("OPEN_FILE_NOT_FOUND", "Open file failed",
                              "GetFileAttributesW", GetLastError(),
                              "Verify the file exists and is readable.");
    return false;
  }
  if ((attrs & FILE_ATTRIBUTE_DIRECTORY) != 0) {
    *out_err = MakeHostError("OPEN_FILE_IS_DIR", "Open file failed",
                             "Target path is a directory",
                             "Use openFolder to browse directories.");
    return false;
  }
  const INT_PTR res = reinterpret_cast<INT_PTR>(ShellExecuteW(
      owner, L"open", path.c_str(), nullptr, nullptr, SW_SHOWNORMAL));
  if (res <= 32) {
    *out_err = MakeWin32Error(
        "OPEN_FILE_EXEC_FAILED", "Open file failed", "ShellExecuteW(open)",
        static_cast<DWORD>(res),
        "Verify a default app is associated with this file type.");
    return false;
  }
  return true;
}

bool OpenWebLink(HWND owner, const std::wstring& url, HostError* out_err) {
  const bool web =
      url.rfind(L"https://", 0) == 0 || url.rfind(L"http://", 0) == 0;
  if (!web || url.find_first_of(L" \t\r\n\"") != std::wstring::npos) {
    *out_err = MakeHostError(
        "OPEN_WEB_LINK_INVALID", "Open link rejected",
        "URL is not a clean http:// or https:// web address",
        "Provide a normalized http or https URL without spaces or quotes.");
    return false;
  }
  const INT_PTR res = reinterpret_cast<INT_PTR>(ShellExecuteW(
      owner, L"open", url.c_str(), nullptr, nullptr, SW_SHOWNORMAL));
  if (res <= 32) {
    *out_err = MakeWin32Error(
        "OPEN_WEB_LINK_FAILED", "Open link failed", "ShellExecuteW(open)",
        static_cast<DWORD>(res),
        "Verify a default web browser is configured in Windows.");
    return false;
  }
  return true;
}

bool ReadWindowBoundsMap(HWND hwnd,
                         flutter::EncodableMap* out_map,
                         HostError* out_error) {
  if (hwnd == nullptr || out_map == nullptr) {
    if (out_error != nullptr) {
      *out_error = MakeHostError("GET_WINDOW_BOUNDS_FAILED",
                                 "Window bounds query failed",
                                 "Host window handle is null",
                                 "Retry after the main window is created.");
    }
    return false;
  }
  WINDOWPLACEMENT wp{};
  wp.length = sizeof(WINDOWPLACEMENT);
  if (!GetWindowPlacement(hwnd, &wp)) {
    if (out_error != nullptr) {
      *out_error = MakeWin32Error("GET_WINDOW_BOUNDS_FAILED",
                                  "Window bounds query failed",
                                  "GetWindowPlacement", GetLastError(),
                                  "Retry querying the window bounds.");
    }
    return false;
  }
  const RECT& r = wp.rcNormalPosition;
  (*out_map)[flutter::EncodableValue("x")] =
      flutter::EncodableValue(static_cast<int32_t>(r.left));
  (*out_map)[flutter::EncodableValue("y")] =
      flutter::EncodableValue(static_cast<int32_t>(r.top));
  (*out_map)[flutter::EncodableValue("width")] =
      flutter::EncodableValue(static_cast<int32_t>(r.right - r.left));
  (*out_map)[flutter::EncodableValue("height")] =
      flutter::EncodableValue(static_cast<int32_t>(r.bottom - r.top));
  (*out_map)[flutter::EncodableValue("maximized")] =
      flutter::EncodableValue(wp.showCmd == SW_SHOWMAXIMIZED);
  return true;
}

bool ApplyWindowBounds(HWND hwnd,
                       bool has_shown,
                       bool* pending_maximized,
                       HostTray* tray,
                       const std::function<void()>& force_redraw,
                       const flutter::EncodableMap& args,
                       HostError* out_err) {
  if (hwnd == nullptr) {
    *out_err = MakeHostError("WINDOW_BOUNDS_NO_WINDOW",
                             "Window bounds update failed",
                             "Host window handle is null",
                             "Retry after the main window is created.");
    return false;
  }
  int x = static_cast<int>(GetIntArg(args, "x", 48));
  int y = static_cast<int>(GetIntArg(args, "y", 40));
  int w = static_cast<int>(GetIntArg(args, "width", 1320));
  int h = static_cast<int>(GetIntArg(args, "height", 820));
  const bool maximized = GetBoolArg(args, "maximized", false);
  if (pending_maximized != nullptr) {
    *pending_maximized = maximized;
  }
  if (tray != nullptr) {
    tray->RecordPlacement(x, y, w, h, maximized);
  }

  WINDOWPLACEMENT cur{};
  cur.length = sizeof(WINDOWPLACEMENT);
  const bool have_cur = GetWindowPlacement(hwnd, &cur) != FALSE;
  const bool cur_max = have_cur && cur.showCmd == SW_SHOWMAXIMIZED;
  const bool same_rect =
      have_cur && cur.rcNormalPosition.left == x &&
      cur.rcNormalPosition.top == y &&
      (cur.rcNormalPosition.right - cur.rcNormalPosition.left) == w &&
      (cur.rcNormalPosition.bottom - cur.rcNormalPosition.top) == h;

  bool changed = false;
  if (!same_rect && w >= 420 && h >= 480) {
    RECT candidate = {x, y, x + w, y + h};
    HMONITOR mon = MonitorFromRect(&candidate, MONITOR_DEFAULTTONEAREST);
    if (mon != nullptr) {
      MONITORINFO mi{};
      mi.cbSize = sizeof(mi);
      if (GetMonitorInfoW(mon, &mi) != FALSE) {
        const int work_w = mi.rcWork.right - mi.rcWork.left;
        const int work_h = mi.rcWork.bottom - mi.rcWork.top;
        if (w > work_w) w = work_w;
        if (h > work_h) h = work_h;
        if (x < mi.rcWork.left) x = mi.rcWork.left;
        if (y < mi.rcWork.top) y = mi.rcWork.top;
        if (x + w > mi.rcWork.right) x = mi.rcWork.right - w;
        if (y + h > mi.rcWork.bottom) y = mi.rcWork.bottom - h;
      }
      if (!SetWindowPos(hwnd, nullptr, x, y, w, h,
                        SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED)) {
        *out_err = MakeWin32Error("SET_WINDOW_BOUNDS_FAILED",
                                  "Window bounds update failed", "SetWindowPos",
                                  GetLastError(),
                                  "Retry restoring the window bounds.");
        return false;
      }
      changed = true;
    }
  }
  if (has_shown && (changed || cur_max != maximized)) {
    ShowWindow(hwnd, maximized ? SW_SHOWMAXIMIZED : SW_SHOWNORMAL);
    UpdateWindow(hwnd);
    if (force_redraw) force_redraw();
  }
  return true;
}
