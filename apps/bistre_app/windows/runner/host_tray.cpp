#include "host_tray.h"

#include <shellapi.h>

#include <cwchar>
#include <utility>

#include "resource.h"

namespace {

constexpr UINT kTrayIconId = 1001;
constexpr UINT kTrayMenuOpen = 1;
constexpr UINT kTrayMenuQuit = 2;

void SetError(HostError* out_error, HostError err) {
  if (out_error != nullptr) {
    *out_error = std::move(err);
  }
}

}  // namespace

HostTray::~HostTray() {
  ReleaseIcon();
}

void HostTray::ReleaseIcon() {
  if (owns_tray_icon_ && tray_icon_ != nullptr) {
    DestroyIcon(tray_icon_);
  }
  tray_icon_ = nullptr;
  owns_tray_icon_ = false;
}

bool HostTray::EnsureIcon(HWND hwnd, bool enable, HostError* out_error) {
  if (hwnd == nullptr) {
    SetError(out_error,
             MakeHostError("TRAY_NO_WINDOW", "System tray update failed",
                           "Host window handle is null",
                           "Retry after the main window is created."));
    return false;
  }
  if (enable) {
    for_balloon_only_ = false;
  }
  if (enable && !icon_added_) {
    if (tray_icon_ == nullptr) {
      HINSTANCE instance = GetModuleHandle(nullptr);
      tray_icon_ = static_cast<HICON>(LoadImageW(
          instance, MAKEINTRESOURCEW(IDI_APP_ICON), IMAGE_ICON,
          GetSystemMetrics(SM_CXSMICON), GetSystemMetrics(SM_CYSMICON),
          LR_DEFAULTCOLOR));
      if (tray_icon_ != nullptr) {
        owns_tray_icon_ = true;
      } else {
        tray_icon_ = LoadIconW(instance, MAKEINTRESOURCEW(IDI_APP_ICON));
        owns_tray_icon_ = false;
      }
    }
    NOTIFYICONDATAW nid{};
    nid.cbSize = sizeof(nid);
    nid.hWnd = hwnd;
    nid.uID = kTrayIconId;
    nid.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
    nid.uCallbackMessage = kTrayCallbackMsg;
    nid.hIcon = tray_icon_;
    wcsncpy_s(nid.szTip, L"Bistre", _TRUNCATE);
    if (!Shell_NotifyIconW(NIM_ADD, &nid)) {
      SetError(out_error,
               MakeWin32Error("TRAY_ADD_FAILED", "System tray update failed",
                              "Shell_NotifyIconW(NIM_ADD)", GetLastError(),
                              "Verify Explorer taskbar is running and retry."));
      return false;
    }
    icon_added_ = true;
    return true;
  }
  if (!enable && icon_added_) {
    NOTIFYICONDATAW nid{};
    nid.cbSize = sizeof(nid);
    nid.hWnd = hwnd;
    nid.uID = kTrayIconId;
    const BOOL deleted = Shell_NotifyIconW(NIM_DELETE, &nid);
    icon_added_ = false;
    ReleaseIcon();
    if (!deleted) {
      SetError(out_error,
               MakeWin32Error("TRAY_DELETE_FAILED", "System tray update failed",
                              "Shell_NotifyIconW(NIM_DELETE)", GetLastError(),
                              "Explorer may have already removed the icon."));
      return false;
    }
  }
  return true;
}

bool HostTray::SetEnabled(HWND hwnd, bool enabled, HostError* out_error) {
  enabled_ = enabled;
  return EnsureIcon(hwnd, enabled, out_error);
}

void HostTray::SetLabels(std::wstring open_label, std::wstring quit_label) {
  open_label_ = std::move(open_label);
  quit_label_ = std::move(quit_label);
}

bool HostTray::ShowBalloon(HWND hwnd,
                           const std::wstring& title,
                           const std::wstring& body,
                           std::string thread_id,
                           bool play_sound,
                           bool critical,
                           HostError* out_error) {
  if (hwnd == nullptr) {
    SetError(out_error,
             MakeHostError("NOTIFICATION_NO_WINDOW", "Notification failed",
                           "Host window handle is null",
                           "Retry after the main window is created."));
    return false;
  }
  last_notification_thread_id_ = std::move(thread_id);
  const bool was_added = icon_added_;
  if (!EnsureIcon(hwnd, true, out_error)) {
    return false;
  }
  NOTIFYICONDATAW nid{};
  nid.cbSize = sizeof(nid);
  nid.hWnd = hwnd;
  nid.uID = kTrayIconId;
  nid.uFlags = NIF_INFO;
  nid.dwInfoFlags = play_sound ? NIIF_INFO : (NIIF_INFO | NIIF_NOSOUND);
  wcsncpy_s(nid.szInfoTitle, title.c_str(), _TRUNCATE);
  wcsncpy_s(nid.szInfo, body.c_str(), _TRUNCATE);
  if (!Shell_NotifyIconW(NIM_MODIFY, &nid)) {
    const DWORD err = GetLastError();
    if (!was_added && !enabled_) {
      EnsureIcon(hwnd, false, nullptr);
    }
    SetError(out_error,
             MakeWin32Error("NOTIFICATION_SHOW_FAILED", "Notification failed",
                            "Shell_NotifyIconW(NIM_MODIFY)", err,
                            "Check Windows notification settings and retry."));
    return false;
  }
  // With the tray off, the icon stays only while the balloon shows.
  if (!was_added && !enabled_) {
    for_balloon_only_ = true;
  }
  if (critical) {
    FLASHWINFO fwi{};
    fwi.cbSize = sizeof(fwi);
    fwi.hwnd = hwnd;
    fwi.dwFlags = FLASHW_TRAY | FLASHW_TIMERNOFG;
    fwi.uCount = 0;
    fwi.dwTimeout = 0;
    FlashWindowEx(&fwi);
  }
  return true;
}

void HostTray::HandleTaskbarCreated(HWND hwnd, bool shutting_down) {
  // Explorer restarted and cleared prior tray entries; re-add when tray mode is active.
  icon_added_ = false;
  if (enabled_ && !shutting_down) {
    EnsureIcon(hwnd, true, nullptr);
  } else {
    for_balloon_only_ = false;
  }
}

void HostTray::ShowMenu(HWND hwnd,
                        const std::function<void()>& on_restore,
                        const std::function<void()>& on_quit) {
  if (hwnd == nullptr) return;
  ScopedMenu menu(CreatePopupMenu());
  if (menu.menu == nullptr) return;
  AppendMenuW(menu.menu, MF_STRING, kTrayMenuOpen, open_label_.c_str());
  if (!quit_label_.empty()) {
    AppendMenuW(menu.menu, MF_STRING, kTrayMenuQuit, quit_label_.c_str());
  }
  POINT at{};
  if (!GetCursorPos(&at)) return;
  // The menu closes when the user clicks elsewhere only if the window is foreground.
  SetForegroundWindow(hwnd);
  const UINT chosen = static_cast<UINT>(TrackPopupMenu(
      menu.menu, TPM_RETURNCMD | TPM_NONOTIFY | TPM_RIGHTBUTTON, at.x, at.y, 0,
      hwnd, nullptr));
  PostMessageW(hwnd, WM_NULL, 0, 0);
  if (chosen == kTrayMenuOpen && on_restore) {
    on_restore();
  } else if (chosen == kTrayMenuQuit && on_quit) {
    on_quit();
  }
}

bool HostTray::HandleCallbackMessage(HWND hwnd,
                                     LPARAM lparam,
                                     const std::function<void()>& on_restore,
                                     const std::function<void()>& on_quit) {
  if ((lparam == NIN_BALLOONTIMEOUT || lparam == NIN_BALLOONHIDE ||
       lparam == NIN_BALLOONUSERCLICK) &&
      for_balloon_only_ && !enabled_) {
    EnsureIcon(hwnd, false, nullptr);
    for_balloon_only_ = false;
  }
  if (lparam == NIN_BALLOONTIMEOUT || lparam == NIN_BALLOONHIDE) {
    last_notification_thread_id_.clear();
    return true;
  }
  if (lparam == NIN_BALLOONUSERCLICK) {
    last_notification_thread_id_.clear();
    if (on_restore) on_restore();
    return true;
  }
  if (lparam == WM_RBUTTONUP && enabled_) {
    ShowMenu(hwnd, on_restore, on_quit);
    return true;
  }
  if (lparam == WM_LBUTTONUP || lparam == WM_LBUTTONDBLCLK ||
      lparam == WM_RBUTTONUP) {
    if (on_restore) on_restore();
    return true;
  }
  return false;
}

void HostTray::RecordPlacement(int x, int y, int w, int h, bool maximized) {
  hidden_maximized_ = maximized;
  if (w >= 420 && h >= 480) {
    placement_.length = sizeof(WINDOWPLACEMENT);
    placement_.rcNormalPosition = {x, y, x + w, y + h};
    placement_.showCmd = maximized ? SW_SHOWMAXIMIZED : SW_SHOWNORMAL;
    has_placement_ = true;
  }
}

void HostTray::HideWithPlacement(HWND hwnd) {
  if (hwnd == nullptr) return;
  WINDOWPLACEMENT wp{};
  wp.length = sizeof(WINDOWPLACEMENT);
  if (GetWindowPlacement(hwnd, &wp)) {
    placement_ = wp;
    hidden_maximized_ =
        (wp.showCmd == SW_SHOWMAXIMIZED) || (IsZoomed(hwnd) != FALSE);
    has_placement_ = true;
  }
  ShowWindow(hwnd, SW_HIDE);
}

void HostTray::RestoreWindow(HWND hwnd,
                             bool pending_maximized,
                             const std::function<void()>& on_redraw) {
  if (hwnd == nullptr) return;
  if (!IsWindowVisible(hwnd)) {
    if (has_placement_) {
      WINDOWPLACEMENT wp = placement_;
      wp.length = sizeof(WINDOWPLACEMENT);
      wp.showCmd = hidden_maximized_ ? SW_SHOWMAXIMIZED : SW_SHOWNORMAL;
      SetWindowPlacement(hwnd, &wp);
      ShowWindow(hwnd, static_cast<int>(wp.showCmd));
    } else {
      const int cmd = (pending_maximized || IsZoomed(hwnd))
                          ? SW_SHOWMAXIMIZED
                          : (IsIconic(hwnd) ? SW_RESTORE : SW_SHOW);
      ShowWindow(hwnd, cmd);
    }
  } else if (IsIconic(hwnd)) {
    ShowWindow(hwnd, SW_RESTORE);
  } else {
    ShowWindow(hwnd, SW_SHOW);
  }
  SetForegroundWindow(hwnd);
  BringWindowToTop(hwnd);
  UpdateWindow(hwnd);
  if (on_redraw) on_redraw();
}

void HostTray::Cleanup(HWND hwnd) {
  EnsureIcon(hwnd, false, nullptr);
}
