#!/usr/bin/env bash
# Prune unused Flutter SDK artifacts while preserving empty directory stubs required by
# EngineCachedArtifact.isUpToDateInner so subsequent flutter build/test runs never re-download engines.
# Usage: prune-flutter-sdk.sh <linux|windows|android|all>
set -euo pipefail

target="${1:-all}"
rm -f cache.tar
[ -n "${FLUTTER_ROOT:-}" ] && [ -d "$FLUTTER_ROOT" ] || exit 0

empty_dir_if_present() {
  local dir="$1"
  if [ -d "$dir" ]; then
    rm -rf "$dir"
    mkdir -p "$dir"
  fi
}

# Keep $FLUTTER_ROOT/.git intact: Flutter bin/internal/shared.sh requires it.
rm -rf \
  "${FLUTTER_ROOT:?}/bin/cache/flutter_web_sdk" \
  "${FLUTTER_ROOT:?}/examples" \
  "${FLUTTER_ROOT:?}/dev" \
  "${FLUTTER_ROOT:?}/docs" \
  "${FLUTTER_ROOT:?}/engine"

dart_sdk="${FLUTTER_ROOT}/bin/cache/dart-sdk"
devtools="${dart_sdk}/bin/resources/devtools"
if [ -d "$devtools" ]; then
  # Keep version.json: Cache.devToolsVersion reads it during `flutter --version`.
  find "$devtools" -mindepth 1 -maxdepth 1 ! -name version.json -exec rm -rf {} +
fi
rm -rf "${dart_sdk}/bin/resources/dartdoc"
dart_snaps="${dart_sdk}/bin/snapshots"
rm -f \
  "${dart_snaps}/dartdevc.dart.snapshot" \
  "${dart_snaps}/dartdevc_aot.dart.snapshot" \
  "${dart_snaps}/dart2js_aot.dart.snapshot" \
  "${dart_snaps}/dart2wasm_product.snapshot"
rm -rf "${dart_sdk}/bin/utils"/wasm-opt*

eng="${FLUTTER_ROOT}/bin/cache/artifacts/engine"
[ -d "$eng" ] || exit 0

case "$target" in
  linux)
    rm -rf "${FLUTTER_ROOT}/bin/cache/artifacts/gradle_wrapper" \
      "${eng}"/android-* "${eng}"/ios-* "${eng}"/darwin-* "${eng}"/windows-*
    empty_dir_if_present "${eng}/linux-x64-profile"
    ;;
  windows)
    rm -rf "${FLUTTER_ROOT}/bin/cache/artifacts/gradle_wrapper" \
      "${FLUTTER_ROOT}/bin/mingit" \
      "${eng}"/android-* "${eng}"/ios-* "${eng}"/darwin-* "${eng}"/linux-* \
      "${eng}"/windows-arm64*
    rm -f "${eng}/windows-x64/flutter_windows.dll.pdb" "${eng}/windows-x64/flutter_windows.dll"
    rm -f "${dart_snaps}"/analysis_server*.snapshot
    empty_dir_if_present "${eng}/windows-x64-profile"
    ;;
  android)
    rm -rf "${eng}"/ios-* "${eng}"/darwin-* "${eng}"/windows-* \
      "${eng}/linux-x64-profile" "${eng}/linux-x64-release"
    rm -f "${dart_snaps}"/analysis_server*.snapshot
    for d in android-arm-profile android-arm-release android-arm64-profile android-x64-profile android-x64-release; do
      if [ -d "${eng:?}/${d}" ]; then
        had_linux_sub=false
        [ -d "${eng:?}/${d}/linux-x64" ] && had_linux_sub=true
        rm -rf "${eng:?}/${d:?}"
        mkdir -p "${eng:?}/${d}"
        [ "$had_linux_sub" = true ] && mkdir -p "${eng:?}/${d}/linux-x64"
      fi
    done
    empty_dir_if_present "${eng}/android-arm"
    empty_dir_if_present "${eng}/android-x64"
    ;;
  all)
    rm -rf "${eng}"/ios-* "${eng}"/darwin-*
    ;;
  *)
    echo "ERROR: unsupported setup-flutter target '${target}'" >&2
    exit 2
    ;;
esac
