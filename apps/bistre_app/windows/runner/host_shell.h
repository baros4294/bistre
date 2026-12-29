#ifndef RUNNER_HOST_SHELL_H_
#define RUNNER_HOST_SHELL_H_

#include <flutter/encodable_value.h>
#include <windows.h>

#include <functional>
#include <string>

#include "host_error.h"

class HostTray;

// Toggles the HKCU Run auto-start entry for the current Bistre executable.
bool SetWindowsAutoStartEntry(bool enable, HostError* out_error);

// Opens an existing local directory in Windows Explorer (rejects UNC and device paths).
bool OpenLocalFolder(HWND owner, const std::wstring& path, HostError* out_err);

// Opens an existing non-executable local file in its default Windows app.
bool OpenLocalFile(HWND owner, const std::wstring& path, HostError* out_err);

// Opens a clean http:// or https:// URL in the default browser.
bool OpenWebLink(HWND owner, const std::wstring& url, HostError* out_err);

// Reads the window's normal bounds and maximized flag into a Flutter map.
bool ReadWindowBoundsMap(HWND hwnd,
                         flutter::EncodableMap* out_map,
                         HostError* out_error = nullptr);

// Clamps and applies saved window bounds onto the nearest monitor work area.
bool ApplyWindowBounds(HWND hwnd,
                       bool has_shown,
                       bool* pending_maximized,
                       HostTray* tray,
                       const std::function<void()>& force_redraw,
                       const flutter::EncodableMap& args,
                       HostError* out_err);

#endif  // RUNNER_HOST_SHELL_H_
