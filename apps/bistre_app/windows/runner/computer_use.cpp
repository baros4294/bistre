#include "computer_use.h"

#include <windows.h>

#include <algorithm>
#include <string>
#include <vector>

#include "host_error.h"
#include "screen_capture.h"
#include "utils.h"

namespace {

flutter::EncodableMap MakeFailureMap(const std::string& message) {
  flutter::EncodableMap out;
  out[flutter::EncodableValue("ok")] = flutter::EncodableValue(false);
  out[flutter::EncodableValue("outputText")] = flutter::EncodableValue(message);
  return out;
}

WORD MapVirtualKeyToken(const std::string& raw) {
  std::string k;
  k.reserve(raw.size());
  for (unsigned char c : raw) {
    k.push_back(static_cast<char>(c >= 'A' && c <= 'Z' ? c - 'A' + 'a' : c));
  }
  if (k == "ctrl" || k == "control") return VK_CONTROL;
  if (k == "shift") return VK_SHIFT;
  if (k == "alt" || k == "option") return VK_MENU;
  if (k == "win" || k == "meta" || k == "super" || k == "cmd") return VK_LWIN;
  if (k == "enter" || k == "return") return VK_RETURN;
  if (k == "esc" || k == "escape") return VK_ESCAPE;
  if (k == "tab") return VK_TAB;
  if (k == "backspace" || k == "bksp") return VK_BACK;
  if (k == "delete" || k == "del") return VK_DELETE;
  if (k == "space") return VK_SPACE;
  if (k == "up") return VK_UP;
  if (k == "down") return VK_DOWN;
  if (k == "left") return VK_LEFT;
  if (k == "right") return VK_RIGHT;
  if (k == "home") return VK_HOME;
  if (k == "end") return VK_END;
  if (k == "pageup" || k == "pgup") return VK_PRIOR;
  if (k == "pagedown" || k == "pgdn") return VK_NEXT;
  if (k.size() == 2 && k[0] == 'f' && k[1] >= '1' && k[1] <= '9') {
    return static_cast<WORD>(VK_F1 + (k[1] - '1'));
  }
  if (k == "f10") return VK_F10;
  if (k == "f11") return VK_F11;
  if (k == "f12") return VK_F12;
  if (k.size() == 1) {
    const char ch = k[0];
    if (ch >= 'a' && ch <= 'z') return static_cast<WORD>('A' + (ch - 'a'));
    if (ch >= '0' && ch <= '9') return static_cast<WORD>(ch);
  }
  return 0;
}

bool SendInputChecked(std::vector<INPUT>& seq, std::string* out_error) {
  if (seq.empty()) return true;
  const UINT expected = static_cast<UINT>(seq.size());
  const UINT sent = SendInput(expected, seq.data(), sizeof(INPUT));
  if (sent == expected) return true;
  const DWORD err = GetLastError();
  if (out_error != nullptr) {
    *out_error = MakeWin32Error(
                     "COMPUTER_USE_INPUT_FAILED", "Input injection failed",
                     "SendInput", err,
                     "Check that the target window is not elevated above Bistre.")
                     .message;
  }
  return false;
}

bool SendMouseMoveAbs(int64_t x, int64_t y, std::string* out_error) {
  const int vx = GetSystemMetrics(SM_XVIRTUALSCREEN);
  const int vy = GetSystemMetrics(SM_YVIRTUALSCREEN);
  const int vw = (std::max)(1, GetSystemMetrics(SM_CXVIRTUALSCREEN));
  const int vh = (std::max)(1, GetSystemMetrics(SM_CYVIRTUALSCREEN));
  std::vector<INPUT> seq(1);
  seq[0].type = INPUT_MOUSE;
  seq[0].mi.dwFlags =
      MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK;
  seq[0].mi.dx = static_cast<LONG>(((x - vx) * 65535) / vw);
  seq[0].mi.dy = static_cast<LONG>(((y - vy) * 65535) / vh);
  return SendInputChecked(seq, out_error);
}

}  // namespace

flutter::EncodableMap ExecuteWindowsComputerUse(
    const flutter::EncodableMap& args) {
  flutter::EncodableMap out;
  const std::string action = GetStringArg(args, "action");
  if (action == "screenshot") {
    const ScreenCaptureResult captured = CapturePrimaryScreenPngBase64();
    if (!captured.ok) {
      return MakeFailureMap(captured.error);
    }
    RecordScreenshotScale(captured.sw, captured.sh, captured.dw, captured.dh);
    out[flutter::EncodableValue("ok")] = flutter::EncodableValue(true);
    out[flutter::EncodableValue("outputText")] = flutter::EncodableValue(
        "Captured " + std::to_string(captured.dw) + "x" +
        std::to_string(captured.dh) + " screenshot.");
    out[flutter::EncodableValue("imageBase64")] =
        flutter::EncodableValue(captured.image_base64);
    return out;
  }

  if (action == "move" || action == "click" || action == "double_click" ||
      action == "right_click") {
    const int64_t x = GetIntArg(args, "x", 0);
    const int64_t y = GetIntArg(args, "y", 0);
    const auto [px, py] = RescaleScreenshotToPhysical(x, y);
    std::string err;
    if (!SendMouseMoveAbs(px, py, &err)) {
      return MakeFailureMap(err);
    }
    if (action != "move") {
      const DWORD down = (action == "right_click") ? MOUSEEVENTF_RIGHTDOWN
                                                   : MOUSEEVENTF_LEFTDOWN;
      const DWORD up = (action == "right_click") ? MOUSEEVENTF_RIGHTUP
                                                 : MOUSEEVENTF_LEFTUP;
      const int clicks = (action == "double_click") ? 2 : 1;
      std::vector<INPUT> seq;
      for (int i = 0; i < clicks; ++i) {
        INPUT d{};
        d.type = INPUT_MOUSE;
        d.mi.dwFlags = down;
        INPUT u{};
        u.type = INPUT_MOUSE;
        u.mi.dwFlags = up;
        seq.push_back(d);
        seq.push_back(u);
      }
      if (!SendInputChecked(seq, &err)) {
        return MakeFailureMap(err);
      }
    }
    out[flutter::EncodableValue("ok")] = flutter::EncodableValue(true);
    out[flutter::EncodableValue("outputText")] = flutter::EncodableValue(
        "Performed " + action + " at (" + std::to_string(x) + ", " +
        std::to_string(y) + ").");
    return out;
  }

  if (action == "scroll") {
    const int64_t x = GetIntArg(args, "x", 0);
    const int64_t y = GetIntArg(args, "y", 0);
    const int64_t dx = GetIntArg(args, "delta_x", 0);
    const int64_t dy = GetIntArg(args, "delta_y", 0);
    const auto [px, py] = RescaleScreenshotToPhysical(x, y);
    std::string err;
    if (!SendMouseMoveAbs(px, py, &err)) {
      return MakeFailureMap(err);
    }
    std::vector<INPUT> seq;
    if (dy != 0) {
      INPUT inp{};
      inp.type = INPUT_MOUSE;
      inp.mi.dwFlags = MOUSEEVENTF_WHEEL;
      inp.mi.mouseData = static_cast<DWORD>(static_cast<LONG>(-dy));
      seq.push_back(inp);
    }
    if (dx != 0) {
      INPUT inp{};
      inp.type = INPUT_MOUSE;
      inp.mi.dwFlags = MOUSEEVENTF_HWHEEL;
      inp.mi.mouseData = static_cast<DWORD>(static_cast<LONG>(dx));
      seq.push_back(inp);
    }
    if (!SendInputChecked(seq, &err)) {
      return MakeFailureMap(err);
    }
    out[flutter::EncodableValue("ok")] = flutter::EncodableValue(true);
    out[flutter::EncodableValue("outputText")] =
        flutter::EncodableValue("Scrolled.");
    return out;
  }

  if (action == "type") {
    const std::wstring wtext = Utf8ToWide(GetStringArg(args, "text"));
    std::vector<INPUT> seq;
    seq.reserve(wtext.size() * 2);
    for (wchar_t ch : wtext) {
      INPUT down{};
      down.type = INPUT_KEYBOARD;
      down.ki.wScan = static_cast<WORD>(ch);
      down.ki.dwFlags = KEYEVENTF_UNICODE;
      INPUT up = down;
      up.ki.dwFlags = KEYEVENTF_UNICODE | KEYEVENTF_KEYUP;
      seq.push_back(down);
      seq.push_back(up);
    }
    std::string err;
    if (!SendInputChecked(seq, &err)) {
      return MakeFailureMap(err);
    }
    out[flutter::EncodableValue("ok")] = flutter::EncodableValue(true);
    out[flutter::EncodableValue("outputText")] =
        flutter::EncodableValue("Typed text.");
    return out;
  }

  if (action == "key") {
    const std::string chord = GetStringArg(args, "key");
    std::vector<WORD> vks;
    size_t start = 0;
    while (start <= chord.size()) {
      size_t plus = chord.find('+', start);
      const std::string tok = (plus == std::string::npos)
                                  ? chord.substr(start)
                                  : chord.substr(start, plus - start);
      const WORD vk = MapVirtualKeyToken(tok);
      if (vk == 0) {
        return MakeFailureMap(
            MakeHostError("COMPUTER_USE_INVALID_KEY", "Key chord failed",
                          "Unknown key token `" + tok + "`",
                          "Use standard key names such as ctrl+c or enter.")
                .message);
      }
      vks.push_back(vk);
      if (plus == std::string::npos) break;
      start = plus + 1;
    }
    std::vector<INPUT> seq;
    for (WORD vk : vks) {
      INPUT down{};
      down.type = INPUT_KEYBOARD;
      down.ki.wVk = vk;
      seq.push_back(down);
    }
    for (auto it = vks.rbegin(); it != vks.rend(); ++it) {
      INPUT up{};
      up.type = INPUT_KEYBOARD;
      up.ki.wVk = *it;
      up.ki.dwFlags = KEYEVENTF_KEYUP;
      seq.push_back(up);
    }
    std::string err;
    if (!SendInputChecked(seq, &err)) {
      return MakeFailureMap(err);
    }
    out[flutter::EncodableValue("ok")] = flutter::EncodableValue(true);
    out[flutter::EncodableValue("outputText")] =
        flutter::EncodableValue("Sent key chord " + chord + ".");
    return out;
  }

  return MakeFailureMap(
      MakeHostError("COMPUTER_USE_UNSUPPORTED_ACTION",
                    "Computer-use action failed",
                    "Unsupported action `" + action + "`",
                    "Use screenshot, move, click, double_click, right_click, scroll, type, or key.")
          .message);
}
