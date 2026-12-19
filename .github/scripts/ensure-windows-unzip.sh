#!/usr/bin/env bash
# Provides an `unzip` shim backed by preinstalled 7-Zip on windows-2025 runners where
# Git Bash omits `unzip` and `subosito/flutter-action` unpacks the Flutter SDK with `cache: false`.
set -euo pipefail

if command -v unzip >/dev/null 2>&1; then
  exit 0
fi

shim_dir="${RUNNER_TEMP}/bistre-shims"
mkdir -p "$shim_dir"
cat > "${shim_dir}/unzip" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
dest="."
archive=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -d)
      dest="$2"
      shift 2
      ;;
    -*)
      shift
      ;;
    *)
      if [[ -z "$archive" ]]; then
        archive="$1"
      fi
      shift
      ;;
  esac
done
if [[ -z "$archive" ]]; then
  echo "unzip shim: missing archive argument" >&2
  exit 2
fi
mkdir -p "$dest"
sevenz="$(command -v 7z || true)"
if [[ -z "$sevenz" && -x "/c/Program Files/7-Zip/7z.exe" ]]; then
  sevenz="/c/Program Files/7-Zip/7z.exe"
fi
if [[ -n "$sevenz" ]]; then
  win_dest="$(cygpath -w "$dest" 2>/dev/null || printf '%s' "$dest")"
  win_archive="$(cygpath -w "$archive" 2>/dev/null || printf '%s' "$archive")"
  exec "$sevenz" x -y -bb0 "-o${win_dest}" "$win_archive" >/dev/null
fi
win_dest="$(cygpath -w "$dest" 2>/dev/null || printf '%s' "$dest")"
win_archive="$(cygpath -w "$archive" 2>/dev/null || printf '%s' "$archive")"
exec powershell.exe -NoLogo -NoProfile -Command "Expand-Archive -LiteralPath '${win_archive}' -DestinationPath '${win_dest}' -Force"
EOF
chmod +x "${shim_dir}/unzip"
echo "$shim_dir" >> "$GITHUB_PATH"
