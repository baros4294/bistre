#ifndef RUNNER_HOST_CLIPBOARD_H_
#define RUNNER_HOST_CLIPBOARD_H_

#include <flutter/encodable_value.h>
#include <windows.h>

#include "host_error.h"

// Puts a picture from the Dart `copyPicture` call on the clipboard: straight RGBA pixels
// (`rgba`, `width`, `height`) as `CF_DIBV5` and, when given, the same picture as `PNG`
// bytes (`png`), which keeps transparency for apps that read it. Populates `out_error`
// with a structured error on failure.
bool CopyPictureToClipboard(HWND owner,
                            const flutter::EncodableMap& args,
                            HostError* out_error);

#endif  // RUNNER_HOST_CLIPBOARD_H_
