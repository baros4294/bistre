#!/usr/bin/env bash
set -euo pipefail

if [ $# -lt 1 ]; then
  echo "Usage: run_aot.sh <bistre_guard|bistre_i18n|bistre_version> [args...]" >&2
  exit 64
fi

TOOL="$1"
shift

case "$TOOL" in
  bistre_guard)   ENTRY="tools/bistre_guard/bin/bistre_guard.dart" ;;
  bistre_i18n)    ENTRY="tools/bistre_i18n/bin/bistre_i18n.dart" ;;
  bistre_version) ENTRY="tools/bistre_guard/bin/bistre_version.dart" ;;
  *)
    echo "ERROR: unknown AOT tool '$TOOL'" >&2
    exit 64
    ;;
esac

CACHE_DIR=".dart_tool/bistre_tools"
mkdir -p "$CACHE_DIR"

EXT=""
FIND_CMD="find"
SORT_CMD="sort"
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*)
    EXT=".exe"
    [ -x /usr/bin/find ] && FIND_CMD="/usr/bin/find"
    [ -x /usr/bin/sort ] && SORT_CMD="/usr/bin/sort"
    ;;
esac

DART_VER="$(dart --version </dev/null 2>&1 | tr '\r\n' ' ')"
OS_ARCH="$(uname -s)/$(uname -m)"

sha_cmd() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum | cut -d' ' -f1
  else
    shasum -a 256 | cut -d' ' -f1
  fi
}

HASH="$({
  printf 'TOOL:%s\nSDK:%s\nARCH:%s\n' "$TOOL" "$DART_VER" "$OS_ARCH"
  for f in pubspec.lock tools/bistre_guard/pubspec.yaml tools/bistre_i18n/pubspec.yaml; do
    if [ -f "$f" ]; then
      printf 'FILE:%s\n' "$f"
      cat "$f"
      printf '\n'
    fi
  done
  "$FIND_CMD" tools/bistre_guard/lib tools/bistre_guard/bin tools/bistre_i18n/lib tools/bistre_i18n/bin \
    -type f -name '*.dart' 2>/dev/null | LC_ALL=C "$SORT_CMD" | while IFS= read -r f; do
      printf 'FILE:%s\n' "$f"
      cat "$f"
      printf '\n'
    done
} | sha_cmd | cut -c1-16)"

BIN_PATH="${CACHE_DIR}/${TOOL}-${HASH}${EXT}"

if [ ! -x "$BIN_PATH" ]; then
  TMP_PATH="${CACHE_DIR}/${TOOL}-${HASH}.$$.tmp${EXT}"
  if dart compile exe "$ENTRY" -o "$TMP_PATH" </dev/null >/dev/null; then
    chmod 0755 "$TMP_PATH"
    if ! mv -f "$TMP_PATH" "$BIN_PATH" 2>/dev/null; then
      rm -f "$TMP_PATH"
      if [ ! -x "$BIN_PATH" ]; then
        exec dart run "$ENTRY" "$@"
      fi
    fi
    "$FIND_CMD" "$CACHE_DIR" -maxdepth 1 -type f -name "${TOOL}-*" ! -name "${TOOL}-${HASH}${EXT}" ! -name '*.tmp*' -delete 2>/dev/null || true
  else
    rm -f "$TMP_PATH"
    exec dart run "$ENTRY" "$@"
  fi
fi

exec "$BIN_PATH" "$@"
