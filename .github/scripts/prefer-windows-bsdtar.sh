#!/usr/bin/env bash
# Forces @actions/cache on Windows runners to select native Windows bsdtar
# (C:\Windows\System32\tar.exe) instead of MSYS2 tar.exe without prepending
# C:\Windows\System32 to PATH (which would shadow GNU find/sort in bash steps).
set -euo pipefail

to_posix() {
  if command -v cygpath >/dev/null 2>&1; then
    cygpath -u "$1"
  else
    printf '%s' "$1"
  fi
}

system_tar="${BISTRE_WIN_SYSTEM_TAR:-$(to_posix "${SYSTEMDRIVE:-C:}\\Windows\\System32\\tar.exe")}"
git_tar="${BISTRE_WIN_GIT_TAR:-$(to_posix "${PROGRAMFILES:-C:\\Program Files}\\Git\\usr\\bin\\tar.exe")}"

if [ ! -f "$system_tar" ]; then
  exit 0
fi

# @actions/cache checks $PROGRAMFILES\Git\usr\bin\tar.exe on disk before PATH.
if [ -f "$git_tar" ]; then
  mv -f "$git_tar" "${git_tar}.msys2-disabled"
fi

shim_dir="${RUNNER_TEMP:?RUNNER_TEMP must be set}/bistre-shims"
github_path="${GITHUB_PATH:?GITHUB_PATH must be set}"
mkdir -p "$shim_dir"
cp -f "$system_tar" "${shim_dir}/tar.exe"
chmod +x "${shim_dir}/tar.exe"

path_entry="$shim_dir"
if command -v cygpath >/dev/null 2>&1; then
  path_entry="$(cygpath -w "$shim_dir")"
fi
if ! grep -Fqx "$path_entry" "$github_path" 2>/dev/null; then
  printf '%s\n' "$path_entry" >> "$github_path"
fi
