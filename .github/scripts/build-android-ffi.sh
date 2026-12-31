#!/usr/bin/env bash
# Cross-compile `bistre-ffi` (`in-process-engine`) for Android using the pinned NDK toolchain,
# applying 16 KiB ELF LOAD alignment and SQLite size flags, and stage `libbistre_ffi.so` into
# `apps/bistre_app/android/app/src/main/jniLibs/<abi>/`.
# Usage: build-android-ffi.sh <arm64-v8a|x86_64> [--ci-fast]
set -euo pipefail

abi=""
ci_fast=false
while [ "$#" -gt 0 ]; do
  case "$1" in
    arm64-v8a|x86_64) abi="$1"; shift ;;
    --ci-fast) ci_fast=true; shift ;;
    *)
      echo "Usage: $0 <arm64-v8a|x86_64> [--ci-fast]" >&2
      exit 2
      ;;
  esac
done

case "$abi" in
  arm64-v8a)
    rust_target="aarch64-linux-android"
    clang_triple="aarch64-linux-android29"
    target_upper="AARCH64_LINUX_ANDROID"
    target_lower="aarch64_linux_android"
    ;;
  x86_64)
    rust_target="x86_64-linux-android"
    clang_triple="x86_64-linux-android29"
    target_upper="X86_64_LINUX_ANDROID"
    target_lower="x86_64_linux_android"
    ;;
  *)
    echo "Usage: $0 <arm64-v8a|x86_64> [--ci-fast]" >&2
    exit 2
    ;;
esac

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "${script_dir}/../.." && pwd)"
gradle_file="${repo_root}/apps/bistre_app/android/app/build.gradle.kts"

discover_ndk() {
  local candidate sdk_root pinned
  for candidate in "${ANDROID_NDK_HOME:-}" "${ANDROID_NDK_ROOT:-}"; do
    if [ -n "$candidate" ] && [ -d "$candidate" ]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done

  sdk_root="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
  if [ -z "$sdk_root" ] || [ ! -d "${sdk_root}/ndk" ]; then
    echo "ERROR: Android NDK not found (set ANDROID_NDK_HOME or ANDROID_HOME)." >&2
    return 1
  fi

  if [ -f "$gradle_file" ]; then
    pinned="$(sed -nE 's/^[[:space:]]*ndkVersion[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' "$gradle_file" | head -n 1)"
    if [ -n "$pinned" ] && [ -d "${sdk_root}/ndk/${pinned}" ]; then
      printf '%s\n' "${sdk_root}/ndk/${pinned}"
      return 0
    fi
  fi

  echo "ERROR: pinned Android NDK from ${gradle_file} not found under ${sdk_root}/ndk." >&2
  return 1
}

ndk_home="$(discover_ndk)"
case "$(uname -s)" in
  Linux*) host_tag="linux-x86_64" ;;
  Darwin*) host_tag="darwin-x86_64" ;;
  *)
    echo "ERROR: unsupported host OS for Android NDK build: $(uname -s)" >&2
    exit 1
    ;;
esac

llvm_bin="${ndk_home}/toolchains/llvm/prebuilt/${host_tag}/bin"
clang_bin="${llvm_bin}/${clang_triple}-clang"
ar_bin="${llvm_bin}/llvm-ar"
if [ ! -x "$clang_bin" ]; then
  echo "ERROR: Android NDK clang not found at ${clang_bin}" >&2
  exit 1
fi
if [ ! -x "$ar_bin" ]; then
  echo "ERROR: Android NDK llvm-ar not found at ${ar_bin}" >&2
  exit 1
fi

target_dir="${CARGO_TARGET_DIR:-${repo_root}/target}"
export ANDROID_NDK_HOME="$ndk_home"
export CARGO_TARGET_DIR="$target_dir"
export "CARGO_TARGET_${target_upper}_LINKER=${clang_bin}"
export "CC_${target_lower}=${clang_bin}"
export "AR_${target_lower}=${ar_bin}"

if [ "$ci_fast" = true ]; then
  # Fast CI Android build: prebuilt target std, opt-level=2, lto=off, cgu=16, keeping 16 KiB ELF alignment.
  fast_rustflags=(
    "-C" "link-arg=-Wl,--gc-sections"
    "-C" "link-arg=-Wl,--as-needed"
    "-C" "link-arg=-Wl,--exclude-libs,ALL"
    "-C" "link-arg=-Wl,-Bsymbolic"
    "-C" "link-arg=-Wl,--pack-dyn-relocs=relr"
    "-C" "link-arg=-Wl,-soname,libbistre_ffi.so"
    "-C" "link-arg=-Wl,-z,max-page-size=16384"
  )
  export "CARGO_TARGET_${target_upper}_RUSTFLAGS=${fast_rustflags[*]}"
  export CARGO_PROFILE_RELEASE_CI_STRIP="symbols"
  (
    cd "$repo_root"
    cargo rustc --locked --profile release-ci --target "$rust_target" \
      -p bistre-ffi --features in-process-engine --lib --crate-type cdylib
  )
  built_so="${target_dir}/${rust_target}/release-ci/libbistre_ffi.so"
else
  # Mirrors `.cargo/config.toml` [target.aarch64-linux-android] rustflags for 16 KiB ELF alignment
  # and binary size slimming, plus release-only size flags and path remapping.
  android_rustflags=(
    "-C" "force-unwind-tables=no"
    "-Z" "location-detail=none"
    "-Z" "fmt-debug=none"
    "-Z" "merge-functions=aliases"
    "-C" "llvm-args=-inlinehint-threshold=5"
    "-C" "link-arg=-Wl,--gc-sections"
    "-C" "link-arg=-Wl,--icf=all"
    "-C" "link-arg=-Wl,--no-eh-frame-hdr"
    "-C" "link-arg=-Wl,--exclude-libs,ALL"
    "-C" "link-arg=-Wl,-Bsymbolic"
    "-C" "link-arg=-Wl,--as-needed"
    "-C" "link-arg=-Wl,--pack-dyn-relocs=relr"
    "-C" "link-arg=-Wl,-O2"
    "-C" "link-arg=-Wl,-soname,libbistre_ffi.so"
    "-C" "link-arg=-Wl,-z,max-page-size=16384"
  )
  if [ "$abi" = "arm64-v8a" ]; then
    android_rustflags+=(
      "-C" "llvm-args=-enable-machine-outliner=always"
      "-C" "llvm-args=-machine-outliner-reruns=2"
    )
  fi
  if [[ "$repo_root" != *" "* ]]; then
    android_rustflags+=("--remap-path-prefix=${repo_root}=/bistre")
  fi

  # Size-focused C flags for the bundled SQLite amalgamation on Android.
  android_sqlite_cflags=(
    "-Oz"
    "-fomit-frame-pointer"
    "-ffunction-sections"
    "-fdata-sections"
    "-fvisibility=hidden"
    "-fno-unwind-tables"
    "-fno-asynchronous-unwind-tables"
    "-DSQLITE_OMIT_LOAD_EXTENSION"
    "-DSQLITE_OMIT_DEPRECATED"
    "-DSQLITE_OMIT_UTF16"
    "-DSQLITE_OMIT_TRACE"
    "-DSQLITE_OMIT_PROGRESS_CALLBACK"
    "-DSQLITE_OMIT_TCL_VARIABLE"
    "-USQLITE_ENABLE_FTS3"
    "-USQLITE_ENABLE_FTS3_PARENTHESIS"
    "-USQLITE_ENABLE_RTREE"
    "-USQLITE_ENABLE_DBSTAT_VTAB"
    "-USQLITE_ENABLE_STAT4"
    "-USQLITE_SOUNDEX"
    "-USQLITE_ENABLE_JSON1"
    "-USQLITE_ENABLE_COLUMN_METADATA"
    "-DSQLITE_OMIT_JSON"
    "-DSQLITE_OMIT_COMPLETE"
    "-DSQLITE_OMIT_GET_TABLE"
    "-DSQLITE_OMIT_SHARED_CACHE"
    "-DSQLITE_OMIT_DESERIALIZE"
    "-DSQLITE_OMIT_AUTHORIZATION"
    "-DSQLITE_OMIT_COMPILEOPTION_DIAGS"
    "-DSQLITE_OMIT_DECLTYPE"
    "-DSQLITE_OMIT_GENERATED_COLUMNS"
    "-DSQLITE_OMIT_AUTOVACUUM"
    "-DSQLITE_OMIT_BUILTIN_TEST"
    "-DSQLITE_OMIT_LOCALTIME"
    "-DSQLITE_OMIT_EXPLAIN"
    "-DSQLITE_MAX_MMAP_SIZE=0"
    "-DSQLITE_DEFAULT_MEMSTATUS=0"
    "-DSQLITE_OMIT_INTROSPECTION_PRAGMAS"
    "-DSQLITE_OMIT_SCHEMA_PRAGMAS"
    "-DSQLITE_OMIT_LOOKASIDE"
    "-DSQLITE_OMIT_XFER_OPT"
    "-DSQLITE_OMIT_QUICKBALANCE"
    "-DSQLITE_OMIT_TRUNCATE_OPTIMIZATION"
    "-DSQLITE_OMIT_BTREECOUNT"
    "-DSQLITE_OMIT_LIKE_OPTIMIZATION"
    "-DSQLITE_OMIT_OR_OPTIMIZATION"
    "-DSQLITE_OMIT_BETWEEN_OPTIMIZATION"
    "-DSQLITE_OMIT_CASE_SENSITIVE_LIKE_PRAGMA"
    "-DSQLITE_OMIT_HEX_INTEGER"
    "-DSQLITE_OMIT_BLOB_LITERAL"
    "-DSQLITE_UNTESTABLE"
    "-DSQLITE_LIKE_DOESNT_MATCH_BLOBS"
  )

  # Size-focused release profile overrides so shipping arm64-v8a libbistre_ffi.so stays under the
  # 4.0 MiB budget. `panic=immediate-abort` with `-Z build-std=std,panic_abort` and
  # `optimize_for_size` eliminates `std::backtrace_rs::symbolize::gimli` (~132 KiB) and panic
  # formatting machinery from the Android cdylib.
  export RUSTC_BOOTSTRAP="1"
  export CARGO_PROFILE_RELEASE_OPT_LEVEL="z"
  if [ "$abi" = "x86_64" ]; then
    export CARGO_PROFILE_RELEASE_LTO="thin"
    export CARGO_PROFILE_RELEASE_CODEGEN_UNITS="16"
  else
    export CARGO_PROFILE_RELEASE_LTO="fat"
    export CARGO_PROFILE_RELEASE_CODEGEN_UNITS="1"
  fi
  export CARGO_PROFILE_RELEASE_PANIC="immediate-abort"
  export CARGO_PROFILE_RELEASE_STRIP="symbols"
  export "CARGO_TARGET_${target_upper}_RUSTFLAGS=${android_rustflags[*]}"
  export "CFLAGS_${target_lower}=${android_sqlite_cflags[*]}"

  (
    cd "$repo_root"
    cargo rustc --locked --release --target "$rust_target" \
      -Z checksum-freshness -Z panic-immediate-abort -Z build-std=std,panic_abort \
      -Z build-std-features=optimize_for_size \
      -p bistre-ffi --features in-process-engine --lib --crate-type cdylib
  )
  built_so="${target_dir}/${rust_target}/release/libbistre_ffi.so"
fi

if [ ! -f "$built_so" ]; then
  echo "ERROR: expected compiled library at ${built_so}" >&2
  exit 1
fi

stage_dir="${repo_root}/apps/bistre_app/android/app/src/main/jniLibs/${abi}"
mkdir -p "$stage_dir"
cp -f "$built_so" "${stage_dir}/libbistre_ffi.so"
so_bytes="$(stat -c %s "${stage_dir}/libbistre_ffi.so")"
echo "Staged ${stage_dir}/libbistre_ffi.so (${so_bytes} bytes)"
