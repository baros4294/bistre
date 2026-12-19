#include "utils.h"

#include <flutter_windows.h>
#include <io.h>
#include <stdio.h>
#include <windows.h>

#include <cwchar>
#include <iostream>

namespace {

bool IsAsciiAlpha(wchar_t c) {
  return (c >= L'A' && c <= L'Z') || (c >= L'a' && c <= L'z');
}

bool IsAsciiSpace(wchar_t c) {
  return c == L' ' || c == L'\t' || c == L'\r' || c == L'\n';
}

bool HasNormalizedSegment(const std::wstring& norm, const wchar_t* target) {
  const size_t tlen = std::wcslen(target);
  size_t pos = 0;
  while (pos < norm.size()) {
    const size_t slash = norm.find(L'/', pos);
    const size_t seg_end = (slash == std::wstring::npos) ? norm.size() : slash;
    if (seg_end - pos == tlen && norm.compare(pos, tlen, target) == 0) {
      return true;
    }
    if (slash == std::wstring::npos) break;
    pos = slash + 1;
  }
  return false;
}

bool HasNormalizedSegmentPair(const std::wstring& norm, const wchar_t* first,
                              const wchar_t* second) {
  const size_t flen = std::wcslen(first);
  const size_t slen = std::wcslen(second);
  size_t pos = 0;
  bool prev_matched = false;
  while (pos < norm.size()) {
    const size_t slash = norm.find(L'/', pos);
    const size_t seg_end = (slash == std::wstring::npos) ? norm.size() : slash;
    const size_t len = seg_end - pos;
    if (prev_matched && len == slen && norm.compare(pos, slen, second) == 0) {
      return true;
    }
    prev_matched = (len == flen && norm.compare(pos, flen, first) == 0);
    if (slash == std::wstring::npos) break;
    pos = slash + 1;
  }
  return false;
}

bool IsBlockedWindowsDeviceOrUncPath(const std::wstring& path) {
  if (path.empty() || path.find(L'\0') != std::wstring::npos) return true;
  size_t start = 0;
  while (start < path.size() && IsAsciiSpace(path[start])) {
    ++start;
  }
  if (start >= path.size()) return true;

  // Reject NTFS Alternate Data Streams (`doc.pdf::$DATA`, `evil.exe:safe.txt`)
  // and any colon outside a valid leading drive specifier (`[A-Za-z]:\` or `[A-Za-z]:/`).
  const bool has_drive_prefix =
      path.size() >= 3 && IsAsciiAlpha(path[0]) && path[1] == L':' &&
      (path[2] == L'\\' || path[2] == L'/');
  if (path.find(L':', has_drive_prefix ? 2 : 0) != std::wstring::npos) {
    return true;
  }

  std::wstring norm;
  norm.reserve(path.size() - start);
  for (size_t i = start; i < path.size(); ++i) {
    wchar_t c = path[i];
    if (c == L'\\') {
      c = L'/';
    } else if (c >= L'A' && c <= L'Z') {
      c = static_cast<wchar_t>(c - L'A' + L'a');
    }
    norm.push_back(c);
  }

  // Reject UNC (`\\server\share`, `//server/share`, mixed slashes) and Win32/NT
  // device namespaces (`\\?\`, `\\.\`, `\??\`, `\Global??\`, `GLOBALROOT`, `Global\UNC`).
  if (norm.size() >= 2 && norm[0] == L'/' && norm[1] == L'/') return true;
  if (norm == L"/??" || norm.rfind(L"/??/", 0) == 0) return true;
  if (norm == L"/?" || norm.rfind(L"/?/", 0) == 0) return true;
  if (norm == L"/global??" || norm.rfind(L"/global??/", 0) == 0) return true;
  if (HasNormalizedSegment(norm, L"globalroot")) return true;
  if (HasNormalizedSegmentPair(norm, L"global", L"unc")) return true;
  return false;
}

}  // namespace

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
  if (IsBlockedWindowsDeviceOrUncPath(path)) return true;
  size_t end = path.size();
  while (end > 0 && (path[end - 1] == L'.' || IsAsciiSpace(path[end - 1]))) {
    --end;
  }
  if (end == 0) return true;
  const size_t sep = path.find_last_of(L"\\/", end - 1);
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
      L".exe",     L".com",     L".bat",     L".cmd",     L".ps1",
      L".psm1",    L".vbs",     L".vbe",     L".js",      L".jse",
      L".wsf",     L".wsh",     L".msi",     L".msp",     L".scr",
      L".pif",     L".cpl",     L".hta",     L".jar",     L".lnk",
      L".url",     L".reg",     L".inf",     L".dll",     L".sys",
      L".drv",     L".msc",     L".sh",      L".appimage", L".desktop",
      L".command", L".pkg",     L".dmg",     L".apk",     L".msix",
      L".appx",    L".py",      L".rb",      L".pl",      L".scf",
      L".svg",     L".chm",     L".iso",     L".vhd",     L".vhdx",
      L".html",    L".htm",     L".xlsm",    L".bash",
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
