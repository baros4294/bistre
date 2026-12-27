#!/usr/bin/env bash
# Verify Spec 11 hard-fail budgets, zipalign, 16 KB ELF alignment, and permissions for an Android APK.
# Usage: verify-android-apk.sh <apk-path>
set -euo pipefail

apk="${1:?APK path required}"
: "${ANDROID_HOME:?}" "${ANDROID_BUILD_TOOLS:?}"

zipalign_bin="${ANDROID_HOME}/build-tools/${ANDROID_BUILD_TOOLS}/zipalign"
aapt2_bin="${ANDROID_HOME}/build-tools/${ANDROID_BUILD_TOOLS}/aapt2"
test -x "$zipalign_bin"
test -x "$aapt2_bin"
test -f "$apk"

# Hard-fail ratchets (stretch targets: APK <= 18.0 MiB, libapp.so <= 6.5 MiB).
max_apk_bytes=26214400
max_so_bytes=4194304
max_app_so_bytes=7548928

apk_bytes="$(stat -c %s "$apk")"
echo "APK size (${apk}): ${apk_bytes} bytes"
if [ "$apk_bytes" -gt "$max_apk_bytes" ]; then
  echo "ERROR: ${apk} exceeds 25.0 MiB hard-fail budget (${apk_bytes} bytes)"
  exit 1
fi

"$zipalign_bin" -c -P 16 4 "$apk"

tmp_so="$(mktemp -d)"
trap 'rm -rf "$tmp_so"' EXIT
unzip -q "$apk" 'lib/arm64-v8a/*.so' -d "$tmp_so"
ffi_so="${tmp_so}/lib/arm64-v8a/libbistre_ffi.so"
if [ ! -f "$ffi_so" ]; then
  echo "ERROR: libbistre_ffi.so missing from ${apk}"
  exit 1
fi
so_bytes="$(stat -c %s "$ffi_so")"
echo "libbistre_ffi.so size (${apk}): ${so_bytes} bytes"
if [ "$so_bytes" -gt "$max_so_bytes" ]; then
  echo "ERROR: libbistre_ffi.so exceeds 4.0 MiB hard-fail budget (${so_bytes} bytes)"
  exit 1
fi

app_so="${tmp_so}/lib/arm64-v8a/libapp.so"
if [ ! -f "$app_so" ]; then
  echo "ERROR: libapp.so missing from ${apk}"
  exit 1
fi
app_so_bytes="$(stat -c %s "$app_so")"
echo "libapp.so size (${apk}): ${app_so_bytes} bytes"
if [ "$app_so_bytes" -gt "$max_app_so_bytes" ]; then
  echo "ERROR: libapp.so exceeds 7.2 MiB hard-fail budget (${app_so_bytes} bytes)"
  exit 1
fi

apk_entries="$(unzip -Z1 "$apk")"
for stripped_asset in \
  "assets/flutter_assets/NOTICES.Z" \
  "assets/flutter_assets/shaders/ink_sparkle.frag" \
  "assets/flutter_assets/shaders/stretch_effect.frag"; do
  if printf '%s\n' "$apk_entries" | grep -Fxq "$stripped_asset"; then
    echo "ERROR: release APK must strip ${stripped_asset}"
    exit 1
  fi
done

if [ ! -x "./target/release/bistre-tool" ]; then
  cargo build --locked --release -p bistre-tool
fi
./target/release/bistre-tool verify-elf "$apk"

if ! "$aapt2_bin" dump permissions "$apk" | grep -q REQUEST_INSTALL_PACKAGES; then
  echo "ERROR: direct GitHub APK must declare REQUEST_INSTALL_PACKAGES"
  exit 1
fi
