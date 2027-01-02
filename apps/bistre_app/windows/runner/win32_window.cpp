#include "win32_window.h"

#include <dwmapi.h>
#include <flutter_windows.h>

#include "resource.h"

namespace {

/// Window attribute that enables dark mode window decorations.
///
/// Redefined in case the developer's machine has a Windows SDK older than
/// version 10.0.22000.0.
/// See: https://docs.microsoft.com/windows/win32/api/dwmapi/ne-dwmapi-dwmwindowattribute
#ifndef DWMWA_USE_IMMERSIVE_DARK_MODE
#define DWMWA_USE_IMMERSIVE_DARK_MODE 20
#endif
#ifndef DWMWA_WINDOW_CORNER_PREFERENCE
#define DWMWA_WINDOW_CORNER_PREFERENCE 33
#endif
#ifndef DWMWA_BORDER_COLOR
#define DWMWA_BORDER_COLOR 34
#endif
#ifndef DWMWA_CAPTION_COLOR
#define DWMWA_CAPTION_COLOR 35
#endif
#ifndef DWMWA_TEXT_COLOR
#define DWMWA_TEXT_COLOR 36
#endif
#ifndef DWMWCP_ROUND
#define DWMWCP_ROUND 2
#endif

constexpr const wchar_t kWindowClassName[] = L"FLUTTER_RUNNER_WIN32_WINDOW";

/// Registry key for app theme preference.
///
/// A value of 0 indicates apps should use dark mode. A non-zero or missing
/// value indicates apps should use light mode.
constexpr const wchar_t kGetPreferredBrightnessRegKey[] =
  L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize";
constexpr const wchar_t kGetPreferredBrightnessRegValue[] = L"AppsUseLightTheme";

// The number of Win32Window objects that currently exist.
static int g_active_window_count = 0;

using EnableNonClientDpiScaling = BOOL __stdcall(HWND hwnd);

// Scale helper to convert logical scaler values to physical using passed in
// scale factor
int Scale(int source, double scale_factor) {
  return static_cast<int>(source * scale_factor);
}

struct ScopedModuleHandle {
  HMODULE handle = nullptr;
  explicit ScopedModuleHandle(HMODULE h) : handle(h) {}
  ~ScopedModuleHandle() {
    if (handle != nullptr) {
      FreeLibrary(handle);
    }
  }
  ScopedModuleHandle(const ScopedModuleHandle&) = delete;
  ScopedModuleHandle& operator=(const ScopedModuleHandle&) = delete;
};

// Dynamically loads the |EnableNonClientDpiScaling| from the User32 module.
// This API is only needed for PerMonitor V1 awareness mode.
void EnableFullDpiSupportIfAvailable(HWND hwnd) {
  ScopedModuleHandle user32_module(
      LoadLibraryExW(L"user32.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32));
  if (user32_module.handle == nullptr) {
    return;
  }
  auto enable_non_client_dpi_scaling =
      reinterpret_cast<EnableNonClientDpiScaling*>(
          GetProcAddress(user32_module.handle, "EnableNonClientDpiScaling"));
  if (enable_non_client_dpi_scaling != nullptr) {
    enable_non_client_dpi_scaling(hwnd);
  }
}

}  // namespace

// Manages the Win32Window's window class registration.
class WindowClassRegistrar {
 public:
  ~WindowClassRegistrar() = default;

  // Returns the singleton registrar instance.
  static WindowClassRegistrar* GetInstance() {
    if (!instance_) {
      instance_ = new WindowClassRegistrar();
    }
    return instance_;
  }

  // Returns the name of the window class, registering the class if it hasn't
  // previously been registered.
  const wchar_t* GetWindowClass();

  // Unregisters the window class. Should only be called if there are no
  // instances of the window.
  void UnregisterWindowClass();

 private:
  WindowClassRegistrar() = default;

  static WindowClassRegistrar* instance_;

  bool class_registered_ = false;
  HICON large_icon_ = nullptr;
  HICON small_icon_ = nullptr;
  bool owns_large_icon_ = false;
  bool owns_small_icon_ = false;
};

WindowClassRegistrar* WindowClassRegistrar::instance_ = nullptr;

const wchar_t* WindowClassRegistrar::GetWindowClass() {
  if (!class_registered_) {
    HINSTANCE instance = GetModuleHandle(nullptr);
    large_icon_ = static_cast<HICON>(LoadImageW(
        instance, MAKEINTRESOURCEW(IDI_APP_ICON), IMAGE_ICON,
        GetSystemMetrics(SM_CXICON), GetSystemMetrics(SM_CYICON),
        LR_DEFAULTCOLOR));
    if (large_icon_ != nullptr) {
      owns_large_icon_ = true;
    } else {
      large_icon_ = LoadIconW(instance, MAKEINTRESOURCEW(IDI_APP_ICON));
      owns_large_icon_ = false;
    }
    small_icon_ = static_cast<HICON>(LoadImageW(
        instance, MAKEINTRESOURCEW(IDI_APP_ICON), IMAGE_ICON,
        GetSystemMetrics(SM_CXSMICON), GetSystemMetrics(SM_CYSMICON),
        LR_DEFAULTCOLOR));
    if (small_icon_ != nullptr) {
      owns_small_icon_ = true;
    } else {
      small_icon_ = large_icon_;
      owns_small_icon_ = false;
    }

    WNDCLASSEXW window_class{};
    window_class.cbSize = sizeof(WNDCLASSEXW);
    window_class.hCursor = LoadCursor(nullptr, IDC_ARROW);
    window_class.lpszClassName = kWindowClassName;
    // Omit CS_HREDRAW | CS_VREDRAW so Win32 never invalidates the whole host HWND with
    // GDI erases on resize while Flutter/ANGLE owns the child swapchain.
    window_class.style = 0;
    window_class.cbClsExtra = 0;
    window_class.cbWndExtra = 0;
    window_class.hInstance = instance;
    window_class.hIcon = large_icon_;
    window_class.hIconSm = small_icon_;
    window_class.hbrBackground = 0;
    window_class.lpszMenuName = nullptr;
    window_class.lpfnWndProc = Win32Window::WndProc;
    RegisterClassExW(&window_class);
    class_registered_ = true;
  }
  return kWindowClassName;
}

void WindowClassRegistrar::UnregisterWindowClass() {
  UnregisterClass(kWindowClassName, nullptr);
  if (owns_small_icon_ && small_icon_ != nullptr) {
    DestroyIcon(small_icon_);
  }
  if (owns_large_icon_ && large_icon_ != nullptr) {
    DestroyIcon(large_icon_);
  }
  small_icon_ = nullptr;
  large_icon_ = nullptr;
  owns_small_icon_ = false;
  owns_large_icon_ = false;
  class_registered_ = false;
}

Win32Window::Win32Window() {
  ++g_active_window_count;
}

Win32Window::~Win32Window() {
  --g_active_window_count;
  Destroy();
}

bool Win32Window::Create(const std::wstring& title,
                         const Point& origin,
                         const Size& size) {
  if (window_handle_ != nullptr) {
    Destroy();
  }
  on_destroy_called_ = false;
  window_visible_ = false;

  const wchar_t* window_class =
      WindowClassRegistrar::GetInstance()->GetWindowClass();

  const POINT target_point = {static_cast<LONG>(origin.x),
                              static_cast<LONG>(origin.y)};
  HMONITOR monitor = MonitorFromPoint(target_point, MONITOR_DEFAULTTONEAREST);
  UINT dpi = FlutterDesktopGetDpiForMonitor(monitor);
  double scale_factor = dpi / 96.0;

  HWND window = CreateWindow(
      window_class, title.c_str(),
      WS_OVERLAPPEDWINDOW | WS_CLIPCHILDREN | WS_CLIPSIBLINGS,
      Scale(origin.x, scale_factor), Scale(origin.y, scale_factor),
      Scale(size.width, scale_factor), Scale(size.height, scale_factor),
      nullptr, nullptr, GetModuleHandle(nullptr), this);

  if (!window) {
    return false;
  }

  UpdateTheme(window);

  return OnCreate();
}

bool Win32Window::Show() {
  return ShowWithCmd(SW_SHOWNORMAL);
}

bool Win32Window::ShowWithCmd(int show_cmd) {
  if (!window_handle_) {
    return false;
  }
  const bool result = ShowWindow(window_handle_, show_cmd) != FALSE;
  window_visible_ = true;
  UpdateWindow(window_handle_);
  return result;
}

void Win32Window::SetCanvasBackgroundColor(COLORREF canvas_bgr) {
  if (bg_brush_ != nullptr && bg_color_ == canvas_bgr) {
    return;
  }
  if (bg_brush_ != nullptr) {
    DeleteObject(bg_brush_);
    bg_brush_ = nullptr;
  }
  bg_color_ = canvas_bgr;
  bg_brush_ = CreateSolidBrush(canvas_bgr);
}

// static
LRESULT CALLBACK Win32Window::WndProc(HWND const window,
                                      UINT const message,
                                      WPARAM const wparam,
                                      LPARAM const lparam) noexcept {
  if (message == WM_NCCREATE) {
    auto window_struct = reinterpret_cast<CREATESTRUCT*>(lparam);
    SetWindowLongPtr(window, GWLP_USERDATA,
                     reinterpret_cast<LONG_PTR>(window_struct->lpCreateParams));

    auto that = static_cast<Win32Window*>(window_struct->lpCreateParams);
    EnableFullDpiSupportIfAvailable(window);
    that->window_handle_ = window;
  } else if (Win32Window* that = GetThisFromHandle(window)) {
    return that->MessageHandler(window, message, wparam, lparam);
  }

  return DefWindowProc(window, message, wparam, lparam);
}

LRESULT
Win32Window::MessageHandler(HWND hwnd,
                            UINT const message,
                            WPARAM const wparam,
                            LPARAM const lparam) noexcept {
  switch (message) {
    case WM_DESTROY:
      if (!on_destroy_called_) {
        on_destroy_called_ = true;
        OnDestroy();
      }
      window_handle_ = nullptr;
      Destroy();
      if (quit_on_close_) {
        PostQuitMessage(0);
      }
      return 0;

    case WM_DPICHANGED: {
      auto newRectSize = reinterpret_cast<RECT*>(lparam);
      LONG newWidth = newRectSize->right - newRectSize->left;
      LONG newHeight = newRectSize->bottom - newRectSize->top;

      SetWindowPos(hwnd, nullptr, newRectSize->left, newRectSize->top, newWidth,
                   newHeight, SWP_NOZORDER | SWP_NOACTIVATE);

      return 0;
    }
    case WM_SIZE: {
      if (wparam == SIZE_MINIMIZED) {
        // Keep child Direct3D surface intact during minimize so Windows 11 DWM
        // plays its native glide animation without black-frame collapse.
        return DefWindowProc(hwnd, message, wparam, lparam);
      }
      RECT rect = GetClientArea();
      if (child_content_ != nullptr) {
        // Resize the child Flutter surface without triggering a redundant GDI erase/repaint
        // so ANGLE presents cleanly in sync with DWM composition.
        SetWindowPos(child_content_, nullptr, rect.left, rect.top,
                     rect.right - rect.left, rect.bottom - rect.top,
                     SWP_NOZORDER | SWP_NOACTIVATE | SWP_NOREDRAW);
      }
      return 0;
    }

    case WM_GETMINMAXINFO: {
      auto* mmi = reinterpret_cast<MINMAXINFO*>(lparam);
      UINT dpi = GetDpiForWindow(hwnd);
      double scale = dpi > 0 ? dpi / 96.0 : 1.0;
      mmi->ptMinTrackSize.x = Scale(420, scale);
      mmi->ptMinTrackSize.y = Scale(480, scale);
      return 0;
    }

    case WM_ERASEBKGND: {
      if (child_content_ != nullptr && window_visible_) {
        // Flutter owns the entire client area once visible; skip GDI FillRect to avoid
        // tearing/flashing over the hardware swapchain.
        return 1;
      }
      HDC hdc = reinterpret_cast<HDC>(wparam);
      if (hdc != nullptr && bg_brush_ != nullptr) {
        RECT rect{};
        GetClientRect(hwnd, &rect);
        FillRect(hdc, &rect, bg_brush_);
        return 1;
      }
      break;
    }

    case WM_ACTIVATE:
      if (LOWORD(wparam) != WA_INACTIVE && child_content_ != nullptr) {
        SetFocus(child_content_);
      }
      return 0;

    case WM_DWMCOLORIZATIONCOLORCHANGED:
    case WM_SYSCOLORCHANGE:
    case WM_THEMECHANGED:
      // Windows resets the frame on an accent/contrast change; re-apply or respect High Contrast.
      if (has_app_theme_) {
        ApplyBistreTheme(app_is_dark_, app_caption_, app_text_, app_border_);
      } else {
        UpdateTheme(hwnd);
      }
      return 0;
  }

  // Pass `hwnd` rather than `window_handle_` so post-WM_DESTROY messages (such as
  // WM_NCDESTROY after `window_handle_` is cleared) never pass nullptr.
  return DefWindowProc(hwnd, message, wparam, lparam);
}

void Win32Window::Destroy() {
  if (window_handle_ != nullptr && !on_destroy_called_) {
    on_destroy_called_ = true;
    OnDestroy();
  }

  if (window_handle_) {
    DestroyWindow(window_handle_);
    window_handle_ = nullptr;
  }
  if (bg_brush_ != nullptr) {
    DeleteObject(bg_brush_);
    bg_brush_ = nullptr;
  }
  if (g_active_window_count == 0) {
    WindowClassRegistrar::GetInstance()->UnregisterWindowClass();
  }
}

Win32Window* Win32Window::GetThisFromHandle(HWND const window) noexcept {
  return reinterpret_cast<Win32Window*>(
      GetWindowLongPtr(window, GWLP_USERDATA));
}

void Win32Window::SetChildContent(HWND content) {
  child_content_ = content;
  SetParent(content, window_handle_);
  LONG_PTR style = GetWindowLongPtr(content, GWL_STYLE);
  SetWindowLongPtr(content, GWL_STYLE, style | WS_CLIPSIBLINGS);
  RECT frame = GetClientArea();

  SetWindowPos(content, nullptr, frame.left, frame.top,
               frame.right - frame.left, frame.bottom - frame.top,
               SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED | SWP_NOREDRAW);

  SetFocus(child_content_);
}

RECT Win32Window::GetClientArea() {
  RECT frame{};
  if (window_handle_ != nullptr) {
    GetClientRect(window_handle_, &frame);
  }
  return frame;
}

HWND Win32Window::GetHandle() {
  return window_handle_;
}

void Win32Window::SetQuitOnClose(bool quit_on_close) {
  quit_on_close_ = quit_on_close;
}

bool Win32Window::OnCreate() {
  // No-op; provided for subclasses.
  return true;
}

void Win32Window::OnDestroy() {
  // No-op; provided for subclasses.
}

void Win32Window::ApplyBistreTheme(bool is_dark,
                                   COLORREF caption_bgr,
                                   COLORREF text_bgr,
                                   COLORREF border_bgr) {
  has_app_theme_ = true;
  app_is_dark_ = is_dark;
  app_caption_ = caption_bgr;
  app_text_ = text_bgr;
  app_border_ = border_bgr;
  SetCanvasBackgroundColor(caption_bgr);
  if (!window_handle_) {
    return;
  }
  BOOL dark_val = is_dark ? TRUE : FALSE;
  if (FAILED(DwmSetWindowAttribute(window_handle_,
                                   DWMWA_USE_IMMERSIVE_DARK_MODE, &dark_val,
                                   sizeof(dark_val)))) {
    // Fallback for Windows 10 1903-1909 undocumented attribute ID 19.
    constexpr DWORD kDwmwaUseImmersiveDarkModeBefore20H1 = 19;
    DwmSetWindowAttribute(window_handle_, kDwmwaUseImmersiveDarkModeBefore20H1,
                          &dark_val, sizeof(dark_val));
  }
  int corner_pref = DWMWCP_ROUND;
  DwmSetWindowAttribute(window_handle_, DWMWA_WINDOW_CORNER_PREFERENCE,
                        &corner_pref, sizeof(corner_pref));
  HIGHCONTRASTW hc{};
  hc.cbSize = sizeof(hc);
  const bool high_contrast =
      SystemParametersInfoW(SPI_GETHIGHCONTRAST, sizeof(hc), &hc, 0) != FALSE &&
      (hc.dwFlags & HCF_HIGHCONTRASTON) != 0;
  if (high_contrast) {
    COLORREF def_color = DWMWA_COLOR_DEFAULT;
    DwmSetWindowAttribute(window_handle_, DWMWA_CAPTION_COLOR, &def_color,
                          sizeof(def_color));
    DwmSetWindowAttribute(window_handle_, DWMWA_TEXT_COLOR, &def_color,
                          sizeof(def_color));
    DwmSetWindowAttribute(window_handle_, DWMWA_BORDER_COLOR, &def_color,
                          sizeof(def_color));
    return;
  }
  DwmSetWindowAttribute(window_handle_, DWMWA_CAPTION_COLOR, &caption_bgr,
                        sizeof(caption_bgr));
  DwmSetWindowAttribute(window_handle_, DWMWA_TEXT_COLOR, &text_bgr,
                        sizeof(text_bgr));
  DwmSetWindowAttribute(window_handle_, DWMWA_BORDER_COLOR, &border_bgr,
                        sizeof(border_bgr));
}

void Win32Window::UpdateTheme(HWND const window) {
  DWORD light_mode = 1;
  DWORD light_mode_size = sizeof(light_mode);
  LSTATUS result = RegGetValue(HKEY_CURRENT_USER, kGetPreferredBrightnessRegKey,
                               kGetPreferredBrightnessRegValue,
                               RRF_RT_REG_DWORD, nullptr, &light_mode,
                               &light_mode_size);

  BOOL enable_dark_mode = (result == ERROR_SUCCESS) && (light_mode == 0);
  DwmSetWindowAttribute(window, DWMWA_USE_IMMERSIVE_DARK_MODE,
                        &enable_dark_mode, sizeof(enable_dark_mode));
  int corner_pref = DWMWCP_ROUND;
  DwmSetWindowAttribute(window, DWMWA_WINDOW_CORNER_PREFERENCE, &corner_pref,
                        sizeof(corner_pref));
  // Apply matching Sepia Day/Night initial caption tint before first Flutter frame so
  // the window never flashes an untinted legacy accent bar or white canvas on launch.
  COLORREF caption = enable_dark_mode ? RGB(0x19, 0x12, 0x0D) : RGB(0xF6, 0xEF, 0xE2);
  COLORREF text = enable_dark_mode ? RGB(0xF2, 0xE6, 0xD3) : RGB(0x24, 0x16, 0x0E);
  COLORREF border = enable_dark_mode ? RGB(0x3D, 0x2F, 0x24) : RGB(0xD8, 0xC8, 0xB2);
  SetCanvasBackgroundColor(caption);
  DwmSetWindowAttribute(window, DWMWA_CAPTION_COLOR, &caption, sizeof(caption));
  DwmSetWindowAttribute(window, DWMWA_TEXT_COLOR, &text, sizeof(text));
  DwmSetWindowAttribute(window, DWMWA_BORDER_COLOR, &border, sizeof(border));
}
