#!/usr/bin/env bash
# Single-source desktop release build and Linux ELF guard shared by ci.yml and release.yml.
# Usage:
#   build-desktop-release.sh rust --platform <linux|windows> [--ci-fast [--daemon-only] [--with-tool|--only-tool]] [--glibc231] [--check-symbols]
#   build-desktop-release.sh flutter --platform <linux|windows>
#   build-desktop-release.sh verify-elf
set -euo pipefail

GEN_SNAPSHOT_OPTS="--inlining_size_threshold=0,--inlining_small_leaf_size_threshold=0,--inlining_callee_size_threshold=0,--inlining_depth_threshold=1,--inline_getters_setters_smaller_than=4,--inlining_callee_call_sites_threshold=0,--enable_multiple_entrypoints=false,--no-inline-alloc"

LINUX_CFLAGS="-Oz -ffunction-sections -fdata-sections -fno-unwind-tables -fno-asynchronous-unwind-tables"
WIN_CFLAGS="/O1 /Os /Gy /Gw"

resolve_sqlite_flags() {
  local base="${LIBSQLITE3_FLAGS:-}"
  if [ -z "$base" ] && [ -f ".cargo/config.toml" ]; then
    base="$(sed -nE 's/^[[:space:]]*LIBSQLITE3_FLAGS[[:space:]]*=[[:space:]]*"([^"]*)"/\1/p' .cargo/config.toml | head -n 1 || true)"
  fi
  case " ${base} " in
    *" -DSQLITE_OMIT_EXPLAIN "*) printf '%s' "$base" ;;
    *) printf '%s' "${base:+${base} }-DSQLITE_OMIT_EXPLAIN" ;;
  esac
}

LINUX_RUSTFLAGS_COMMON="-Z location-detail=none -Z fmt-debug=none -Z merge-functions=aliases -C llvm-args=-inlinehint-threshold=5 -C force-unwind-tables=no -C link-arg=-Wl,--gc-sections -C link-arg=-Wl,--as-needed -C link-arg=-Wl,--exclude-libs,ALL -C link-arg=-Wl,--icf=all -C link-arg=-Wl,--no-eh-frame-hdr -C link-arg=-Wl,-O2"
WIN_RUSTFLAGS_COMMON="-Z location-detail=none -Z fmt-debug=none -Z merge-functions=aliases -C llvm-args=-inlinehint-threshold=5 -C link-arg=/OPT:REF -C link-arg=/OPT:ICF -C link-arg=/DEBUG:NONE"

check_daemon_symbols() {
  local bin="$1"
  local label pattern hits
  for spec in \
    "serde::__private::de::Content|serde(_core)?::__private::de::.*Content|ContentDeserializer|ContentVisitor" \
    "serde_json::read::SliceRead Deserializer|Deserializer<serde_json::read::SliceRead>|SliceRead> as serde" \
    "derived deserialize_struct|deserialize_struct" \
    "backtrace_rs/gimli/addr2line/rustc_demangle|backtrace_rs|gimli|addr2line|rustc_demangle"; do
    label="${spec%%|*}"
    pattern="${spec#*|}"
    hits="$(nm -C "$bin" | grep -E "$pattern" || true)"
    if [ -n "$hits" ]; then
      echo "ERROR: ${label} symbols found in release bistre-daemon:" >&2
      printf '%s\n' "$hits" | head -n 20 >&2
      exit 1
    fi
  done
}

seed_ffi_target_dir() {
  local src_base="$1" dst_base="$2" triple="$3"
  rm -rf "$dst_base"
  mkdir -p "$dst_base"
  local rel_dir src_dir dst_dir sub
  for rel_dir in "${triple}/release-daemon" "release-daemon"; do
    src_dir="${src_base}/${rel_dir}"
    [ -d "$src_dir" ] || continue
    dst_dir="${dst_base}/${rel_dir}"
    mkdir -p "$dst_dir"
    # Copy .fingerprint metadata so concurrent Cargo runs never mutate shared inodes.
    if [ -d "${src_dir}/.fingerprint" ]; then
      cp -a "${src_dir}/.fingerprint" "${dst_dir}/.fingerprint"
    fi
    # Hardlink precompiled deps/build artifacts, falling back to copy if unsupported.
    for sub in deps build; do
      if [ -d "${src_dir}/${sub}" ]; then
        cp -al "${src_dir}/${sub}" "${dst_dir}/${sub}" 2>/dev/null || cp -a "${src_dir}/${sub}" "${dst_dir}/${sub}"
      fi
    done
  done
}

resolve_cpu_count() {
  local cpus
  cpus="$(nproc 2>/dev/null || printf '%s' "${NUMBER_OF_PROCESSORS:-4}")"
  if ! [[ "$cpus" =~ ^[0-9]+$ ]] || [ "$cpus" -lt 1 ]; then
    cpus=4
  fi
  printf '%s' "$cpus"
}

resolve_cargo_build_jobs() {
  local role="${1:?}"
  if [ -n "${CARGO_BUILD_JOBS:-}" ]; then
    printf '%s' "$CARGO_BUILD_JOBS"
    return 0
  fi
  local cpus jobs
  cpus="$(resolve_cpu_count)"
  case "$role" in
    fast)
      # Saturate available cores during --ci-fast (Flutter finishes long before Rust).
      jobs="$cpus"
      ;;
    daemon)
      # Weight shipping fat-LTO towards bistre-daemon (6-7x heavier than bistre-ffi).
      jobs=$(( cpus > 2 ? cpus - 1 : 1 ))
      ;;
    ffi)
      jobs=$(( cpus / 4 ))
      [ "$jobs" -lt 1 ] && jobs=1
      ;;
    *)
      echo "ERROR: unknown job role '${role}'" >&2
      exit 2
      ;;
  esac
  printf '%s' "$jobs"
}

build_rust() {
  local platform="" ci_fast=false daemon_only=false with_tool=false only_tool=false glibc231=false check_symbols=false
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --platform) platform="${2:?}"; shift 2 ;;
      --ci-fast) ci_fast=true; shift ;;
      --daemon-only) daemon_only=true; shift ;;
      --with-tool) with_tool=true; shift ;;
      --only-tool) only_tool=true; shift ;;
      --glibc231) glibc231=true; shift ;;
      --check-symbols) check_symbols=true; shift ;;
      *) echo "ERROR: unknown option '$1'" >&2; exit 2 ;;
    esac
  done

  mkdir -p target/release
  if [ "$ci_fast" = true ]; then
    local fast_jobs
    fast_jobs="$(resolve_cargo_build_jobs fast)"
    local pkgs=()
    if [ "$only_tool" = true ]; then
      pkgs=(-p bistre-tool)
    else
      pkgs=(-p bistre-daemon)
      if [ "$daemon_only" != true ]; then
        pkgs+=(-p bistre-ffi)
      fi
      if [ "$with_tool" = true ]; then
        pkgs+=(-p bistre-tool)
      fi
    fi
    local ext="" ffi_file=""
    if [ "$platform" = "linux" ]; then
      ffi_file="libbistre_ffi.so"
    elif [ "$platform" = "windows" ]; then
      ext=".exe"
      ffi_file="bistre_ffi.dll"
    else
      echo "ERROR: --platform must be linux or windows (got '${platform}')" >&2
      exit 2
    fi
    # Fast CI release build: prebuilt sysroot std, opt-level=0 (deps O2), lto=off, cgu=256, single Cargo pass.
    CARGO_BUILD_JOBS="$fast_jobs" cargo build --locked --profile release-ci "${pkgs[@]}"
    if [ "$only_tool" != true ]; then
      cp -f "target/release-ci/bistre-daemon${ext}" "target/release/bistre-daemon${ext}"
      [ "$daemon_only" = true ] || cp -f "target/release-ci/${ffi_file}" "target/release/${ffi_file}"
    fi
    if [ "$with_tool" = true ] || [ "$only_tool" = true ]; then
      cp -f "target/release-ci/bistre-tool${ext}" "target/release/bistre-tool${ext}"
    fi
    return 0
  fi

  local base_flags="${RUSTFLAGS:-}"
  local sqlite_flags
  sqlite_flags="$(resolve_sqlite_flags)"
  local daemon_jobs ffi_jobs
  daemon_jobs="$(resolve_cargo_build_jobs daemon)"
  ffi_jobs="$(resolve_cargo_build_jobs ffi)"
  local base_target_dir="${CARGO_TARGET_DIR:-target}"
  local ffi_target_dir="${base_target_dir}-ffi"
  local par_dir
  par_dir="$(mktemp -d)"

  if [ "$platform" = "linux" ]; then
    local triple="x86_64-unknown-linux-gnu"
    local extra="${LINUX_RUSTFLAGS_COMMON}"
    if [ "$glibc231" != true ]; then
      extra="${extra} -C link-arg=-Wl,-z,pack-relative-relocs"
    fi
    local rf="${base_flags:+${base_flags} }${extra}"
    local strip_env=()
    if [ "$check_symbols" = true ]; then
      strip_env=(CARGO_PROFILE_RELEASE_DAEMON_STRIP=none)
    fi
    local common_env=(
      RUSTC_BOOTSTRAP=1
      CARGO_PROFILE_RELEASE_DAEMON_PANIC=immediate-abort
      ${strip_env[@]+"${strip_env[@]}"}
      "LIBSQLITE3_FLAGS=${sqlite_flags}"
      "CFLAGS_x86_64_unknown_linux_gnu=${LINUX_CFLAGS}"
      "RUSTFLAGS=${rf}"
    )
    seed_ffi_target_dir "$base_target_dir" "$ffi_target_dir" "$triple"
    env "${common_env[@]}" "CARGO_BUILD_JOBS=${daemon_jobs}" \
      cargo build --locked --profile release-daemon --target "$triple" \
        -Z checksum-freshness -Z panic-immediate-abort -Z build-std=std,panic_abort -Z build-std-features=optimize_for_size \
        -p bistre-daemon >"${par_dir}/daemon.log" 2>&1 &
    local pid_daemon=$!
    # Emit cdylib only in an isolated seeded target dir so both fat-LTO links run in parallel without Cargo lock contention.
    env "${common_env[@]}" "CARGO_BUILD_JOBS=${ffi_jobs}" "CARGO_TARGET_DIR=${ffi_target_dir}" \
      cargo rustc --locked --profile release-daemon --target "$triple" \
        -Z checksum-freshness -Z panic-immediate-abort -Z build-std=std,panic_abort -Z build-std-features=optimize_for_size \
        -p bistre-ffi --lib --crate-type cdylib >"${par_dir}/ffi.log" 2>&1 &
    local pid_ffi=$!
    local rc_daemon=0 rc_ffi=0
    wait "$pid_daemon" || rc_daemon=$?
    wait "$pid_ffi" || rc_ffi=$?
    cat "${par_dir}/daemon.log"
    cat "${par_dir}/ffi.log"
    if [ "$rc_daemon" -ne 0 ] || [ "$rc_ffi" -ne 0 ]; then
      rm -rf "$par_dir" "$ffi_target_dir"
      [ "$rc_daemon" -eq 0 ] || exit "$rc_daemon"
      exit "$rc_ffi"
    fi
    cp -f "${ffi_target_dir}/${triple}/release-daemon/libbistre_ffi.so" target/release/libbistre_ffi.so
    rm -rf "$par_dir" "$ffi_target_dir"
    if [ "$check_symbols" = true ]; then
      check_daemon_symbols "${base_target_dir}/${triple}/release-daemon/bistre-daemon"
    fi
    cp -f "${base_target_dir}/${triple}/release-daemon/bistre-daemon" target/release/bistre-daemon
    if [ "$check_symbols" = true ]; then
      strip --strip-all target/release/bistre-daemon
      strip --strip-all target/release/libbistre_ffi.so
    fi
    objcopy -R .eh_frame -R .gcc_except_table target/release/bistre-daemon
    objcopy -R .eh_frame -R .gcc_except_table target/release/libbistre_ffi.so
  elif [ "$platform" = "windows" ]; then
    local triple="x86_64-pc-windows-msvc"
    local rf="${base_flags:+${base_flags} }${WIN_RUSTFLAGS_COMMON}"
    local common_env=(
      RUSTC_BOOTSTRAP=1
      CARGO_PROFILE_RELEASE_DAEMON_PANIC=immediate-abort
      "LIBSQLITE3_FLAGS=${sqlite_flags}"
      "CFLAGS_x86_64_pc_windows_msvc=${WIN_CFLAGS}"
      "RUSTFLAGS=${rf}"
    )
    seed_ffi_target_dir "$base_target_dir" "$ffi_target_dir" "$triple"
    env "${common_env[@]}" "CARGO_BUILD_JOBS=${daemon_jobs}" \
      cargo build --locked --profile release-daemon --target "$triple" \
        -Z checksum-freshness -Z panic-immediate-abort -Z build-std=std,panic_abort -Z build-std-features=optimize_for_size \
        -p bistre-daemon >"${par_dir}/daemon.log" 2>&1 &
    local pid_daemon=$!
    env "${common_env[@]}" "CARGO_BUILD_JOBS=${ffi_jobs}" "CARGO_TARGET_DIR=${ffi_target_dir}" \
      cargo rustc --locked --profile release-daemon --target "$triple" \
        -Z checksum-freshness -Z panic-immediate-abort -Z build-std=std,panic_abort -Z build-std-features=optimize_for_size \
        -p bistre-ffi --lib --crate-type cdylib >"${par_dir}/ffi.log" 2>&1 &
    local pid_ffi=$!
    local rc_daemon=0 rc_ffi=0
    wait "$pid_daemon" || rc_daemon=$?
    wait "$pid_ffi" || rc_ffi=$?
    cat "${par_dir}/daemon.log"
    cat "${par_dir}/ffi.log"
    if [ "$rc_daemon" -ne 0 ] || [ "$rc_ffi" -ne 0 ]; then
      rm -rf "$par_dir" "$ffi_target_dir"
      [ "$rc_daemon" -eq 0 ] || exit "$rc_daemon"
      exit "$rc_ffi"
    fi
    cp -f "${base_target_dir}/${triple}/release-daemon/bistre-daemon.exe" target/release/bistre-daemon.exe
    cp -f "${ffi_target_dir}/${triple}/release-daemon/bistre_ffi.dll" target/release/bistre_ffi.dll
    rm -rf "$par_dir" "$ffi_target_dir"
  else
    rm -rf "$par_dir"
    echo "ERROR: --platform must be linux or windows (got '${platform}')" >&2
    exit 2
  fi
}

build_flutter() {
  local platform=""
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --platform) platform="${2:?}"; shift 2 ;;
      *) echo "ERROR: unknown option '$1'" >&2; exit 2 ;;
    esac
  done
  local assets_dir
  if [ "$platform" = "linux" ]; then
    assets_dir="build/linux/x64/release/bundle/data/flutter_assets"
  elif [ "$platform" = "windows" ]; then
    assets_dir="build/windows/x64/runner/Release/data/flutter_assets"
    export CMAKE_BUILD_PARALLEL_LEVEL="${CMAKE_BUILD_PARALLEL_LEVEL:-2}"
  else
    echo "ERROR: --platform must be linux or windows (got '${platform}')" >&2
    exit 2
  fi
  (
    cd apps/bistre_app
    flutter build "$platform" --release --no-pub \
      --obfuscate --split-debug-info=build/debug-info \
      -t lib/main_desktop.dart \
      --dart-define="BISTRE_TARGET_PLATFORM=${platform}" \
      "--extra-gen-snapshot-options=${GEN_SNAPSHOT_OPTS}"
    rm -f "${assets_dir}/NOTICES.Z" \
          "${assets_dir}/shaders/ink_sparkle.frag" \
          "${assets_dir}/shaders/stretch_effect.frag"
  )
}

verify_elf() {
  local daemon_bin="target/release/bistre-daemon"
  local ffi_lib="target/release/libbistre_ffi.so"
  local rela_max_bytes=65536
  local bin sections rela_hex rela_bytes
  for bin in "$daemon_bin" "$ffi_lib"; do
    sections="$(readelf -SW "$bin")"
    if printf '%s\n' "$sections" | grep -Eq '\.(eh_frame|gcc_except_table)\b'; then
      echo "ERROR: ${bin} still contains .eh_frame or .gcc_except_table unwind sections" >&2
      exit 1
    fi
    if ! printf '%s\n' "$sections" | grep -q '\.relr\.dyn'; then
      echo "ERROR: ${bin} missing .relr.dyn RELR section" >&2
      exit 1
    fi
    rela_hex="$(printf '%s\n' "$sections" | awk '{ for (i=1; i<=NF; i++) if ($i == ".rela.dyn") { print $(i+4); exit } }')"
    if [ -n "$rela_hex" ]; then
      rela_bytes="$((16#${rela_hex}))"
      if [ "$rela_bytes" -gt "$rela_max_bytes" ]; then
        echo "ERROR: ${bin} .rela.dyn ${rela_bytes} bytes exceeds RELR ceiling ${rela_max_bytes}" >&2
        exit 1
      fi
    fi
  done
  local omitted_sqlite fts5_hits
  omitted_sqlite="$(strings "$daemon_bin" | grep -E 'ENABLE_FTS3|ENABLE_FTS3_PARENTHESIS|ENABLE_RTREE|ENABLE_DBSTAT_VTAB|ENABLE_STAT4|ENABLE_LOAD_EXTENSION|fts3_tokenizer|rtreecheck' || true)"
  if [ -n "$omitted_sqlite" ]; then
    echo "ERROR: omitted SQLite extension strings found in bistre-daemon:" >&2
    printf '%s\n' "$omitted_sqlite" | head -n 5 >&2
    exit 1
  fi
  fts5_hits="$(strings "$daemon_bin" | grep -Fxc 'fts5_source_id' || true)"
  if [ "${fts5_hits:-0}" -eq 0 ]; then
    echo "ERROR: FTS5 runtime marker (fts5_source_id) missing from bistre-daemon" >&2
    exit 1
  fi
  echo "OK: Linux release ELF RELR, unwind, and SQLite FTS5 checks passed."
}

mode="${1:-}"
shift || true
case "$mode" in
  rust) build_rust "$@" ;;
  flutter) build_flutter "$@" ;;
  verify-elf) verify_elf ;;
  *)
    echo "Usage: $0 <rust|flutter|verify-elf> [args...]" >&2
    exit 2
    ;;
esac
