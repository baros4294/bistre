#include "host_dialogs.h"

#include <shobjidl.h>

#include "utils.h"

namespace {

std::optional<std::string> RunFileDialog(REFCLSID clsid,
                                         HWND owner,
                                         DWORD extra_opts,
                                         const std::wstring& title,
                                         const std::wstring& default_name,
                                         const std::wstring& filter_label,
                                         const std::wstring& filter_spec,
                                         bool reject_unc) {
  IFileDialog* dialog = nullptr;
  HRESULT hr = CoCreateInstance(clsid, nullptr, CLSCTX_INPROC_SERVER,
                                IID_PPV_ARGS(&dialog));
  if (FAILED(hr) || dialog == nullptr) {
    return std::nullopt;
  }

  DWORD opts = 0;
  if (SUCCEEDED(dialog->GetOptions(&opts))) {
    dialog->SetOptions(opts | extra_opts);
  }
  if (!title.empty()) {
    dialog->SetTitle(title.c_str());
  }
  if (!default_name.empty()) {
    dialog->SetFileName(default_name.c_str());
  }
  if (!filter_label.empty() && !filter_spec.empty()) {
    COMDLG_FILTERSPEC spec[2] = {
        {filter_label.c_str(), filter_spec.c_str()},
        {L"All files", L"*.*"},
    };
    dialog->SetFileTypes(2, spec);
    dialog->SetFileTypeIndex(1);
  }

  std::optional<std::string> selected;
  if (SUCCEEDED(dialog->Show(owner))) {
    IShellItem* item = nullptr;
    if (SUCCEEDED(dialog->GetResult(&item)) && item != nullptr) {
      PWSTR psz_path = nullptr;
      if (SUCCEEDED(item->GetDisplayName(SIGDN_FILESYSPATH, &psz_path)) &&
          psz_path != nullptr) {
        std::wstring wpath(psz_path);
        const bool is_unc =
            wpath.size() > 1 && (wpath[0] == L'\\' || wpath[0] == L'/') &&
            (wpath[1] == L'\\' || wpath[1] == L'/');
        if ((!reject_unc || !is_unc) && !wpath.empty()) {
          selected = WideToUtf8(wpath);
        }
        CoTaskMemFree(psz_path);
      }
      item->Release();
    }
  }
  dialog->Release();
  return selected;
}

}  // namespace

std::optional<std::string> ShowOpenFileDialog(HWND owner,
                                              const std::wstring& title,
                                              const std::wstring& filter_label,
                                              const std::wstring& filter_spec) {
  return RunFileDialog(CLSID_FileOpenDialog, owner,
                       FOS_FILEMUSTEXIST | FOS_PATHMUSTEXIST, title, L"",
                       filter_label, filter_spec, /*reject_unc=*/false);
}

std::optional<std::string> ShowSaveFileDialog(HWND owner,
                                              const std::wstring& title,
                                              const std::wstring& default_name,
                                              const std::wstring& filter_label,
                                              const std::wstring& filter_spec) {
  return RunFileDialog(CLSID_FileSaveDialog, owner,
                       FOS_OVERWRITEPROMPT | FOS_PATHMUSTEXIST, title,
                       default_name, filter_label, filter_spec,
                       /*reject_unc=*/false);
}

std::optional<std::string> ShowPickFolderDialog(HWND owner,
                                                const std::wstring& title) {
  return RunFileDialog(CLSID_FileOpenDialog, owner,
                       FOS_PICKFOLDERS | FOS_PATHMUSTEXIST | FOS_FORCEFILESYSTEM,
                       title, L"", L"", L"", /*reject_unc=*/true);
}
