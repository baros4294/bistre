#include "utils.h"

#include <flutter_windows.h>
#include <io.h>
#include <stdio.h>
#include <windows.h>

#include <iostream>

void CreateAndAttachConsole() {
  if (::AllocConsole()) {
    FILE *unused;
    if (freopen_s(&unused, "CONOUT$", "w", stdout)) {
      _dup2(_fileno(stdout), 1);
    }
    if (freopen_s(&unused, "CONOUT$", "w", stderr)) {
      _dup2(_fileno(stdout), 2);
    }
    std::ios::sync_with_stdio();
    FlutterDesktopResyncOutputStreams();
  }
}

std::vector<std::string> GetCommandLineArguments() {
  // Convert the UTF-16 command line arguments to UTF-8 for the Engine to use.
  int argc;
  wchar_t** argv = ::CommandLineToArgvW(::GetCommandLineW(), &argc);
  if (argv == nullptr) {
    return std::vector<std::string>();
  }

  std::vector<std::string> command_line_arguments;

  // Skip the first argument as it's the binary name.
  for (int i = 1; i < argc; i++) {
    command_line_arguments.push_back(WideToUtf8(argv[i]));
  }

  ::LocalFree(argv);

  return command_line_arguments;
}

std::wstring Utf8ToWide(const std::string& utf8) {
  if (utf8.empty()) {
    return L"";
  }
  int len = MultiByteToWideChar(CP_UTF8, 0, utf8.c_str(),
                                static_cast<int>(utf8.size()), nullptr, 0);
  if (len <= 0) {
    return L"";
  }
  std::wstring out(static_cast<size_t>(len), L'\0');
  MultiByteToWideChar(CP_UTF8, 0, utf8.c_str(), static_cast<int>(utf8.size()),
                      out.data(), len);
  return out;
}

std::string WideToUtf8(const std::wstring& wide) {
  if (wide.empty()) {
    return "";
  }
  int len = WideCharToMultiByte(CP_UTF8, 0, wide.c_str(),
                                static_cast<int>(wide.size()), nullptr, 0,
                                nullptr, nullptr);
  if (len <= 0) {
    return "";
  }
  std::string out(static_cast<size_t>(len), '\0');
  WideCharToMultiByte(CP_UTF8, 0, wide.c_str(), static_cast<int>(wide.size()),
                      out.data(), len, nullptr, nullptr);
  return out;
}

std::string Base64EncodeBytes(const uint8_t* data, size_t len) {
  static constexpr char kTable[] =
      "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
  std::string out;
  out.reserve(((len + 2) / 3) * 4);
  for (size_t i = 0; i < len; i += 3) {
    const uint32_t b0 = data[i];
    const uint32_t b1 = (i + 1 < len) ? data[i + 1] : 0;
    const uint32_t b2 = (i + 2 < len) ? data[i + 2] : 0;
    const uint32_t triple = (b0 << 16) | (b1 << 8) | b2;
    out.push_back(kTable[(triple >> 18) & 0x3F]);
    out.push_back(kTable[(triple >> 12) & 0x3F]);
    out.push_back((i + 1 < len) ? kTable[(triple >> 6) & 0x3F] : '=');
    out.push_back((i + 2 < len) ? kTable[triple & 0x3F] : '=');
  }
  return out;
}

bool IsBlockedOpenExtension(const std::wstring& path) {
  size_t end = path.size();
  while (end > 0 && (path[end - 1] == L'.' || path[end - 1] == L' ' ||
                     path[end - 1] == L'\t')) {
    --end;
  }
  const size_t sep = path.find_last_of(L"\\/", end == 0 ? 0 : end - 1);
  const size_t name_start = (sep == std::wstring::npos) ? 0 : sep + 1;
  if (end <= name_start) return true;
  const size_t dot = path.rfind(L'.', end - 1);
  if (dot == std::wstring::npos || dot < name_start) return false;
  std::wstring ext;
  ext.reserve(end - dot);
  for (size_t i = dot; i < end; ++i) {
    wchar_t c = path[i];
    if (c >= L'A' && c <= L'Z') c = static_cast<wchar_t>(c - L'A' + L'a');
    ext.push_back(c);
  }
  static constexpr const wchar_t* kBlocked[] = {
      L".exe", L".bat", L".cmd", L".com", L".msi", L".msp", L".ps1",
      L".psm1", L".vbs", L".vbe", L".js", L".jse", L".wsf", L".wsh",
      L".scr", L".pif", L".lnk", L".url", L".reg", L".hta", L".cpl",
      L".msc", L".jar", L".dll", L".sys", L".drv", L".inf", L".sh",
      L".appimage", L".desktop", L".command", L".pkg", L".dmg", L".apk",
      L".msix", L".appx", L".py", L".rb", L".pl", L".scf", L".svg",
      L".chm",
  };
  for (const wchar_t* blocked : kBlocked) {
    if (ext == blocked) return true;
  }
  return false;
}

bool SetWindowsAutoStart(bool enable) {
  constexpr const wchar_t kAutoStartRegKey[] =
      L"Software\\Microsoft\\Windows\\CurrentVersion\\Run";
  constexpr const wchar_t kAutoStartValueName[] = L"Bistre";
  HKEY hkey = nullptr;
  if (RegOpenKeyExW(HKEY_CURRENT_USER, kAutoStartRegKey, 0, KEY_SET_VALUE,
                    &hkey) != ERROR_SUCCESS) {
    return false;
  }
  bool ok = false;
  if (enable) {
    wchar_t exe_path[MAX_PATH] = {};
    DWORD len = GetModuleFileNameW(nullptr, exe_path, MAX_PATH);
    if (len > 0 && len < MAX_PATH) {
      std::wstring quoted = std::wstring(L"\"") + exe_path + L"\"";
      ok = RegSetValueExW(
               hkey, kAutoStartValueName, 0, REG_SZ,
               reinterpret_cast<const BYTE*>(quoted.c_str()),
               static_cast<DWORD>((quoted.size() + 1) * sizeof(wchar_t))) ==
           ERROR_SUCCESS;
    }
  } else {
    LSTATUS st = RegDeleteValueW(hkey, kAutoStartValueName);
    ok = (st == ERROR_SUCCESS || st == ERROR_FILE_NOT_FOUND);
  }
  RegCloseKey(hkey);
  return ok;
}
