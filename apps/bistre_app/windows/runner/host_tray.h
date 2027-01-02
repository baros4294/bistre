#ifndef RUNNER_HOST_TRAY_H_
#define RUNNER_HOST_TRAY_H_

#include <windows.h>

#include <functional>
#include <string>

#include "host_error.h"

// Win32 callback message delivered to the host HWND for tray icon events.
constexpr UINT kTrayCallbackMsg = WM_APP + 42;

// Owns Bistre's Windows notification-area icon, balloon notifications, context menu,
// and hide/restore window placement state.
class HostTray {
 public:
  HostTray() = default;
  ~HostTray();
  HostTray(const HostTray&) = delete;
  HostTray& operator=(const HostTray&) = delete;

  bool is_enabled() const { return enabled_; }
  bool is_icon_added() const { return icon_added_; }

  bool SetEnabled(HWND hwnd, bool enabled, HostError* out_error = nullptr);
  void SetLabels(std::wstring open_label, std::wstring quit_label);

  bool ShowBalloon(HWND hwnd,
                   const std::wstring& title,
                   const std::wstring& body,
                   std::string thread_id,
                   bool play_sound,
                   bool critical,
                   HostError* out_error = nullptr);

  void HandleTaskbarCreated(HWND hwnd, bool shutting_down);
  bool HandleCallbackMessage(HWND hwnd,
                             LPARAM lparam,
                             const std::function<void()>& on_restore,
                             const std::function<void()>& on_quit);

  void RecordPlacement(int x, int y, int w, int h, bool maximized);
  void HideWithPlacement(HWND hwnd);
  void RestoreWindow(HWND hwnd,
                     bool pending_maximized,
                     const std::function<void()>& on_redraw);
  void Cleanup(HWND hwnd);

 private:
  bool EnsureIcon(HWND hwnd, bool enable, HostError* out_error);
  void ReleaseIcon();
  void ShowMenu(HWND hwnd,
                const std::function<void()>& on_restore,
                const std::function<void()>& on_quit);

  bool enabled_ = false;
  bool icon_added_ = false;
  HICON tray_icon_ = nullptr;
  bool owns_tray_icon_ = false;
  // The icon was added only to show a notification; it goes when the balloon closes.
  bool for_balloon_only_ = false;
  bool hidden_maximized_ = true;
  bool has_placement_ = false;
  WINDOWPLACEMENT placement_{};
  std::string last_notification_thread_id_;
  std::wstring open_label_ = L"Bistre";
  std::wstring quit_label_;
};

#endif  // RUNNER_HOST_TRAY_H_
