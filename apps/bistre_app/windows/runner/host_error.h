#ifndef RUNNER_HOST_ERROR_H_
#define RUNNER_HOST_ERROR_H_

#include <windows.h>
#include <objbase.h>

#include <flutter/encodable_value.h>
#include <flutter/method_result.h>

#include <cstdint>
#include <optional>
#include <string>
#include <vector>

// Structured error propagated across the `bistre/desktop_host` MethodChannel.
// Messages follow `<Failure>: <Cause>. <Fix>`.
struct HostError {
  std::string code;
  std::string message;
  std::optional<HRESULT> hresult;
  std::optional<DWORD> win32_error;
};

// Formats an HRESULT as `0xXXXXXXXX` uppercase hex.
std::string FormatHResultHex(HRESULT hr);

// Formats a Win32 error code as decimal and hex (for example `5 (0x00000005)`).
std::string FormatWin32Code(DWORD err);

// Builds a `<Failure>: <Cause>. <Fix>` error without an OS code.
HostError MakeHostError(std::string code,
                        const std::string& failure,
                        const std::string& cause,
                        const std::string& fix);

// Builds a `<Failure>: <Action> failed (Win32 error ...). <Fix>` error.
HostError MakeWin32Error(std::string code,
                         const std::string& failure,
                         const std::string& action,
                         DWORD err,
                         const std::string& fix);

// Builds a `<Failure>: <Action> failed (HRESULT 0x...). <Fix>` error.
HostError MakeHResultError(std::string code,
                           const std::string& failure,
                           const std::string& action,
                           HRESULT hr,
                           const std::string& fix);

// Sends `error` through `result->Error(...)` with optional `hresultHex` and
// `win32Error` fields in the details map.
void ReplyHostError(flutter::MethodResult<flutter::EncodableValue>& result,
                    const HostError& error);

// Shared `EncodableMap` argument readers.
std::string GetStringArg(const flutter::EncodableMap& args,
                         const char* key,
                         const std::string& fallback = "");
int64_t GetIntArg(const flutter::EncodableMap& args,
                  const char* key,
                  int64_t fallback = 0);
bool GetBoolArg(const flutter::EncodableMap& args,
                const char* key,
                bool fallback = false);
const std::vector<uint8_t>* GetBytesArg(const flutter::EncodableMap& args,
                                        const char* key);

// RAII guards for Win32 and COM resources.
template <typename T>
struct ScopedComPtr {
  T* ptr = nullptr;
  ScopedComPtr() = default;
  explicit ScopedComPtr(T* p) : ptr(p) {}
  ~ScopedComPtr() { Reset(); }
  void Reset(T* next = nullptr) {
    if (ptr != nullptr) {
      ptr->Release();
    }
    ptr = next;
  }
  T* ReleaseOwnership() {
    T* out = ptr;
    ptr = nullptr;
    return out;
  }
  ScopedComPtr(const ScopedComPtr&) = delete;
  ScopedComPtr& operator=(const ScopedComPtr&) = delete;
};

struct ScopedCoTaskMem {
  PWSTR ptr = nullptr;
  ~ScopedCoTaskMem() {
    if (ptr != nullptr) {
      CoTaskMemFree(ptr);
    }
  }
  ScopedCoTaskMem() = default;
  ScopedCoTaskMem(const ScopedCoTaskMem&) = delete;
  ScopedCoTaskMem& operator=(const ScopedCoTaskMem&) = delete;
};

struct ScopedRegKey {
  HKEY key = nullptr;
  ~ScopedRegKey() {
    if (key != nullptr) {
      RegCloseKey(key);
    }
  }
  ScopedRegKey() = default;
  ScopedRegKey(const ScopedRegKey&) = delete;
  ScopedRegKey& operator=(const ScopedRegKey&) = delete;
};

struct ScopedMenu {
  HMENU menu = nullptr;
  explicit ScopedMenu(HMENU m = nullptr) : menu(m) {}
  ~ScopedMenu() {
    if (menu != nullptr) {
      DestroyMenu(menu);
    }
  }
  ScopedMenu(const ScopedMenu&) = delete;
  ScopedMenu& operator=(const ScopedMenu&) = delete;
};

struct ScopedGlobalMem {
  HGLOBAL handle = nullptr;
  explicit ScopedGlobalMem(HGLOBAL h = nullptr) : handle(h) {}
  ScopedGlobalMem(ScopedGlobalMem&& other) noexcept : handle(other.handle) {
    other.handle = nullptr;
  }
  ScopedGlobalMem& operator=(ScopedGlobalMem&& other) noexcept {
    if (this != &other) {
      if (handle != nullptr) {
        GlobalFree(handle);
      }
      handle = other.handle;
      other.handle = nullptr;
    }
    return *this;
  }
  ~ScopedGlobalMem() {
    if (handle != nullptr) {
      GlobalFree(handle);
    }
  }
  HGLOBAL ReleaseOwnership() {
    HGLOBAL out = handle;
    handle = nullptr;
    return out;
  }
  ScopedGlobalMem(const ScopedGlobalMem&) = delete;
  ScopedGlobalMem& operator=(const ScopedGlobalMem&) = delete;
};

struct ScopedClipboard {
  bool opened = false;
  explicit ScopedClipboard(HWND owner) : opened(OpenClipboard(owner) != FALSE) {}
  ~ScopedClipboard() {
    if (opened) {
      CloseClipboard();
    }
  }
  ScopedClipboard(const ScopedClipboard&) = delete;
  ScopedClipboard& operator=(const ScopedClipboard&) = delete;
};

#endif  // RUNNER_HOST_ERROR_H_
