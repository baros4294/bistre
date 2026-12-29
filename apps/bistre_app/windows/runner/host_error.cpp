#include "host_error.h"

#include <cstdio>
#include <utility>

std::string FormatHResultHex(HRESULT hr) {
  char buf[16] = {};
  std::snprintf(buf, sizeof(buf), "0x%08lX", static_cast<unsigned long>(hr));
  return std::string(buf);
}

std::string FormatWin32Code(DWORD err) {
  char buf[32] = {};
  std::snprintf(buf, sizeof(buf), "%lu (0x%08lX)",
                static_cast<unsigned long>(err),
                static_cast<unsigned long>(err));
  return std::string(buf);
}

HostError MakeHostError(std::string code,
                        const std::string& failure,
                        const std::string& cause,
                        const std::string& fix) {
  HostError err;
  err.code = std::move(code);
  err.message = failure + ": " + cause + ". " + fix;
  return err;
}

HostError MakeWin32Error(std::string code,
                         const std::string& failure,
                         const std::string& action,
                         DWORD win32_err,
                         const std::string& fix) {
  HostError err;
  err.code = std::move(code);
  err.message = failure + ": " + action + " failed with Win32 error " +
                FormatWin32Code(win32_err) + ". " + fix;
  err.win32_error = win32_err;
  return err;
}

HostError MakeHResultError(std::string code,
                           const std::string& failure,
                           const std::string& action,
                           HRESULT hr,
                           const std::string& fix) {
  HostError err;
  err.code = std::move(code);
  err.message = failure + ": " + action + " failed with HRESULT " +
                FormatHResultHex(hr) + ". " + fix;
  err.hresult = hr;
  return err;
}

void ReplyHostError(flutter::MethodResult<flutter::EncodableValue>& result,
                    const HostError& error) {
  flutter::EncodableMap details;
  if (error.hresult.has_value()) {
    details[flutter::EncodableValue("hresultHex")] =
        flutter::EncodableValue(FormatHResultHex(*error.hresult));
  }
  if (error.win32_error.has_value()) {
    details[flutter::EncodableValue("win32Error")] =
        flutter::EncodableValue(static_cast<int64_t>(*error.win32_error));
  }
  if (details.empty()) {
    result.Error(error.code, error.message);
    return;
  }
  result.Error(error.code, error.message,
               flutter::EncodableValue(std::move(details)));
}

std::string GetStringArg(const flutter::EncodableMap& args,
                         const char* key,
                         const std::string& fallback) {
  const auto it = args.find(flutter::EncodableValue(key));
  if (it == args.end()) return fallback;
  if (const auto* s = std::get_if<std::string>(&it->second)) return *s;
  return fallback;
}

int64_t GetIntArg(const flutter::EncodableMap& args,
                  const char* key,
                  int64_t fallback) {
  const auto it = args.find(flutter::EncodableValue(key));
  if (it == args.end()) return fallback;
  if (const auto* v32 = std::get_if<int32_t>(&it->second)) return *v32;
  if (const auto* v64 = std::get_if<int64_t>(&it->second)) return *v64;
  if (const auto* vd = std::get_if<double>(&it->second)) {
    return static_cast<int64_t>(*vd);
  }
  return fallback;
}

bool GetBoolArg(const flutter::EncodableMap& args,
                const char* key,
                bool fallback) {
  const auto it = args.find(flutter::EncodableValue(key));
  if (it == args.end()) return fallback;
  if (const auto* b = std::get_if<bool>(&it->second)) return *b;
  return fallback;
}

const std::vector<uint8_t>* GetBytesArg(const flutter::EncodableMap& args,
                                        const char* key) {
  const auto it = args.find(flutter::EncodableValue(key));
  if (it == args.end()) return nullptr;
  return std::get_if<std::vector<uint8_t>>(&it->second);
}
