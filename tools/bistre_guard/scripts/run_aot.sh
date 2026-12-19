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

DART_VER="$(dart --version 2>&1 | tr '\r\n' ' ')"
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
  find tools/bistre_guard/lib tools/bistre_guard/bin tools/bistre_i18n/lib tools/bistre_i18n/bin \
    -type f -name '*.dart' 2>/dev/null | LC_ALL=C sort | while IFS= read -r f; do
      printf 'FILE:%s\n' "$f"
      cat "$f"
      printf '\n'
    done
} | sha_cmd | cut -c1-16)"

BIN_PATH="${CACHE_DIR}/${TOOL}-${HASH}"

if [ ! -x "$BIN_PATH" ]; then
  TMP_PATH="${CACHE_DIR}/${TOOL}-${HASH}.$$.tmp"
  if dart compile exe "$ENTRY" -o "$TMP_PATH" >/dev/null; then
    chmod 0755 "$TMP_PATH"
    mv -f "$TMP_PATH" "$BIN_PATH" || rm -f "$TMP_PATH"
    find "$CACHE_DIR" -maxdepth 1 -type f -name "${TOOL}-*" ! -name "${TOOL}-${HASH}" ! -name '*.tmp' -delete 2>/dev/null || true
  else
    rm -f "$TMP_PATH"
    exec dart run "$ENTRY" "$@"
  fi
fi

exec "$BIN_PATH" "$@"
