#ifndef RUNNER_HOST_DIALOGS_H_
#define RUNNER_HOST_DIALOGS_H_

#include <windows.h>

#include <optional>
#include <string>

#include "host_error.h"

struct FileDialogResult {
  std::optional<std::string> path;
  std::optional<HostError> error;
};

// System file dialogs owned by `owner`. Returns `path` when chosen, neither
// `path` nor `error` when the user cancels, and `error` on COM/Win32 failure.
FileDialogResult ShowOpenFileDialog(HWND owner,
                                    const std::wstring& title,
                                    const std::wstring& filter_label,
                                    const std::wstring& filter_spec);
FileDialogResult ShowSaveFileDialog(HWND owner,
                                    const std::wstring& title,
                                    const std::wstring& default_name,
                                    const std::wstring& filter_label,
                                    const std::wstring& filter_spec);
FileDialogResult ShowPickFolderDialog(HWND owner, const std::wstring& title);

#endif  // RUNNER_HOST_DIALOGS_H_
