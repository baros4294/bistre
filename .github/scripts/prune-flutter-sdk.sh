#!/usr/bin/env bash
# Prune unused Flutter SDK artifacts and compact .git history while preserving empty directory
# stubs required by EngineCachedArtifact.isUpToDateInner and synchronized flutter_tools.stamp.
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

# Replace Flutter's ~350 MiB multi-year .git pack history with a valid 1-commit stable repo
# tracking bin/internal/engine.version, and sync bin/cache/flutter_tools.stamp to the new HEAD
# so shared.sh/shared.bat never rebuild flutter_tools.snapshot or delete flutter.version.json.
compact_flutter_git() {
  local version_file="${FLUTTER_ROOT}/bin/cache/flutter.version.json"
  local stamp_file="${FLUTTER_ROOT}/bin/cache/flutter_tools.stamp"
  local engine_file="${FLUTTER_ROOT}/bin/internal/engine.version"
  if [ ! -d "${FLUTTER_ROOT}/.git" ] || [ ! -s "$version_file" ] || [ ! -s "$stamp_file" ] || [ ! -s "$engine_file" ]; then
    return 0
  fi
  if ! compgen -G "${FLUTTER_ROOT}/.git/objects/pack/*.pack" >/dev/null; then
    return 0
  fi
  local old_rev
  old_rev="$(git -C "$FLUTTER_ROOT" rev-parse HEAD 2>/dev/null || true)"
  if ! [[ "$old_rev" =~ ^[0-9a-f]{40}$ ]] || ! grep -Fq "$old_rev" "$stamp_file"; then
    return 0
  fi
  local tmp_git="${FLUTTER_ROOT}/.git.compact.$$"
  rm -rf "$tmp_git"
  git init -q --bare -b stable "$tmp_git"
  git --git-dir="$tmp_git" config core.bare false
  git --git-dir="$tmp_git" config core.autocrlf false
  git --git-dir="$tmp_git" --work-tree="$FLUTTER_ROOT" add -f -- bin/internal/engine.version
  GIT_AUTHOR_NAME=bistre GIT_AUTHOR_EMAIL=ci@bistre.local GIT_AUTHOR_DATE="2026-01-01T00:00:00Z" \
    GIT_COMMITTER_NAME=bistre GIT_COMMITTER_EMAIL=ci@bistre.local GIT_COMMITTER_DATE="2026-01-01T00:00:00Z" \
    git --git-dir="$tmp_git" --work-tree="$FLUTTER_ROOT" commit -q -m "flutter-sdk-compact"
  local new_rev
  new_rev="$(git --git-dir="$tmp_git" rev-parse HEAD)"
  if ! [[ "$new_rev" =~ ^[0-9a-f]{40}$ ]]; then
    rm -rf "$tmp_git"
    return 0
  fi
  rm -rf "${FLUTTER_ROOT:?}/.git"
  mv "$tmp_git" "${FLUTTER_ROOT}/.git"
  local stamp_tmp="${stamp_file}.tmp.$$"
  sed "s/${old_rev}/${new_rev}/g" "$stamp_file" > "$stamp_tmp"
  mv -f "$stamp_tmp" "$stamp_file"
}

compact_flutter_git
rm -rf \
  "${FLUTTER_ROOT:?}/bin/cache/flutter_web_sdk" \
  "${FLUTTER_ROOT:?}/examples" \
  "${FLUTTER_ROOT:?}/dev" \
  "${FLUTTER_ROOT:?}/docs" \
  "${FLUTTER_ROOT:?}/engine" \
  "${FLUTTER_ROOT:?}/packages/flutter/test" \
  "${FLUTTER_ROOT:?}/packages/flutter_tools/test" \
  "${FLUTTER_ROOT:?}/packages/flutter/examples" \
  "${FLUTTER_ROOT:?}/packages/flutter/coverage"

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
