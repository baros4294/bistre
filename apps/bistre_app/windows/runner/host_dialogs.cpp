#include "host_dialogs.h"

#include <shobjidl.h>

#include "utils.h"

namespace {

FileDialogResult RunFileDialog(REFCLSID clsid,
                               HWND owner,
                               DWORD extra_opts,
                               const std::wstring& title,
                               const std::wstring& default_name,
                               const std::wstring& filter_label,
                               const std::wstring& filter_spec,
                               bool reject_unc) {
  FileDialogResult out;
  ScopedComPtr<IFileDialog> dialog;
  HRESULT hr = CoCreateInstance(clsid, nullptr, CLSCTX_INPROC_SERVER,
                                IID_PPV_ARGS(&dialog.ptr));
  if (FAILED(hr) || dialog.ptr == nullptr) {
    out.error = MakeHResultError(
        "FILE_DIALOG_FAILED", "File dialog failed",
        "CoCreateInstance(IFileDialog)", FAILED(hr) ? hr : E_POINTER,
        "Verify Windows Shell COM initialization and retry.");
    return out;
  }

  DWORD opts = 0;
  hr = dialog.ptr->GetOptions(&opts);
  if (FAILED(hr)) {
    out.error = MakeHResultError("FILE_DIALOG_FAILED", "File dialog failed",
                                 "IFileDialog::GetOptions", hr,
                                 "Retry opening the file dialog.");
    return out;
  }
  hr = dialog.ptr->SetOptions(opts | extra_opts);
  if (FAILED(hr)) {
    out.error = MakeHResultError("FILE_DIALOG_FAILED", "File dialog failed",
                                 "IFileDialog::SetOptions", hr,
                                 "Retry opening the file dialog.");
    return out;
  }
  if (!title.empty()) {
    hr = dialog.ptr->SetTitle(title.c_str());
    if (FAILED(hr)) {
      out.error = MakeHResultError("FILE_DIALOG_FAILED", "File dialog failed",
                                   "IFileDialog::SetTitle", hr,
                                   "Retry with a valid dialog title.");
      return out;
    }
  }
  if (!default_name.empty()) {
    hr = dialog.ptr->SetFileName(default_name.c_str());
    if (FAILED(hr)) {
      out.error = MakeHResultError("FILE_DIALOG_FAILED", "File dialog failed",
                                   "IFileDialog::SetFileName", hr,
                                   "Retry with a valid default file name.");
      return out;
    }
  }
  if (!filter_label.empty() && !filter_spec.empty()) {
    COMDLG_FILTERSPEC spec[2] = {
        {filter_label.c_str(), filter_spec.c_str()},
        {L"All files", L"*.*"},
    };
    hr = dialog.ptr->SetFileTypes(2, spec);
    if (SUCCEEDED(hr)) {
      hr = dialog.ptr->SetFileTypeIndex(1);
    }
    if (FAILED(hr)) {
      out.error = MakeHResultError("FILE_DIALOG_FAILED", "File dialog failed",
                                   "IFileDialog::SetFileTypes", hr,
                                   "Check the requested file filter syntax.");
      return out;
    }
  }

  hr = dialog.ptr->Show(owner);
  if (hr == HRESULT_FROM_WIN32(ERROR_CANCELLED)) {
    return out;
  }
  if (FAILED(hr)) {
    out.error = MakeHResultError("FILE_DIALOG_FAILED", "File dialog failed",
                                 "IFileDialog::Show", hr,
                                 "Ensure the host window is active and retry.");
    return out;
  }

  ScopedComPtr<IShellItem> item;
  hr = dialog.ptr->GetResult(&item.ptr);
  if (FAILED(hr) || item.ptr == nullptr) {
    out.error = MakeHResultError(
        "FILE_DIALOG_FAILED", "File dialog failed", "IFileDialog::GetResult",
        FAILED(hr) ? hr : E_POINTER, "Select a local item and retry.");
    return out;
  }

  ScopedCoTaskMem psz_path;
  hr = item.ptr->GetDisplayName(SIGDN_FILESYSPATH, &psz_path.ptr);
  if (FAILED(hr) || psz_path.ptr == nullptr) {
    out.error = MakeHResultError(
        "FILE_DIALOG_FAILED", "File dialog failed",
        "IShellItem::GetDisplayName", FAILED(hr) ? hr : E_POINTER,
        "Choose a path on a local filesystem.");
    return out;
  }

  std::wstring wpath(psz_path.ptr);
  if (wpath.empty()) {
    out.error = MakeHostError("FILE_DIALOG_FAILED", "File dialog failed",
                              "Windows returned an empty filesystem path",
                              "Select a valid local file or folder.");
    return out;
  }
  if (reject_unc && IsBlockedWindowsDeviceOrUncPath(wpath)) {
    out.error = MakeHostError(
        "FILE_DIALOG_BLOCKED_PATH", "Folder selection rejected",
        "UNC network shares and Windows device paths are blocked",
        "Choose a folder on a local drive.");
    return out;
  }
  out.path = WideToUtf8(wpath);
  return out;
}

}  // namespace

FileDialogResult ShowOpenFileDialog(HWND owner,
                                    const std::wstring& title,
                                    const std::wstring& filter_label,
                                    const std::wstring& filter_spec) {
  return RunFileDialog(CLSID_FileOpenDialog, owner,
                       FOS_FILEMUSTEXIST | FOS_PATHMUSTEXIST, title, L"",
                       filter_label, filter_spec, /*reject_unc=*/false);
}

FileDialogResult ShowSaveFileDialog(HWND owner,
                                    const std::wstring& title,
                                    const std::wstring& default_name,
                                    const std::wstring& filter_label,
                                    const std::wstring& filter_spec) {
  return RunFileDialog(CLSID_FileSaveDialog, owner,
                       FOS_OVERWRITEPROMPT | FOS_PATHMUSTEXIST, title,
                       default_name, filter_label, filter_spec,
                       /*reject_unc=*/false);
}

FileDialogResult ShowPickFolderDialog(HWND owner, const std::wstring& title) {
  return RunFileDialog(CLSID_FileOpenDialog, owner,
                       FOS_PICKFOLDERS | FOS_PATHMUSTEXIST | FOS_FORCEFILESYSTEM,
                       title, L"", L"", L"", /*reject_unc=*/true);
}
