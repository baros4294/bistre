set shell := ["bash", "-euo", "pipefail", "-c"]
set windows-shell := ["pwsh", "-NoLogo", "-NoProfile", "-NonInteractive", "-Command"]

# Build/refresh the syn bistre-lint-ast binary (release for <50ms scans) only when stale
[unix]
_ensure-ast:
  @AST="target/release/bistre-lint-ast"; \
  if [ ! -x "$AST" ] || [ -n "$(find tools/bistre-lint-ast/src tools/bistre-lint-ast/Cargo.toml -type f -newer "$AST" 2>/dev/null | head -n 1)" ]; then \
    cargo build --locked --release -p bistre-lint-ast >/dev/null; \
  fi

[windows]
_ensure-ast:
  @$ast = "target/release/bistre-lint-ast.exe"; \
  $needAst = -not (Test-Path $ast); \
  if (-not $needAst) { \
    $astTime = (Get-Item $ast).LastWriteTimeUtc; \
    $newestRs = Get-ChildItem -File -Recurse tools/bistre-lint-ast/src, tools/bistre-lint-ast/Cargo.toml | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1; \
    if ($newestRs -and $newestRs.LastWriteTimeUtc -gt $astTime) { $needAst = $true } \
  }; \
  if ($needAst) { cargo build --locked --release -p bistre-lint-ast | Out-Null; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE } }

# Invoke hash-cached AOT bistre_guard in .dart_tool/bistre_tools/ (with Windows lock fallback)
[unix]
_guard *args: _ensure-ast
  @bash tools/bistre_guard/scripts/run_aot.sh bistre_guard {{args}}

[windows]
_guard *args: _ensure-ast
  @& pwsh -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File tools/bistre_guard/scripts/run_aot.ps1 bistre_guard {{args}}

# Invoke hash-cached AOT bistre_i18n in .dart_tool/bistre_tools/
[unix]
_i18n *args:
  @bash tools/bistre_guard/scripts/run_aot.sh bistre_i18n {{args}}

[windows]
_i18n *args:
  @& pwsh -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File tools/bistre_guard/scripts/run_aot.ps1 bistre_i18n {{args}}

# Fast deterministic gate (formatting + guards + Dart/Flutter analysis + dead-code --strict)
[group('verify')]
check-fast:
  @just _guard check-fast

# Run fast verification suite (parallel static gates + concurrent Rust fast tests & 4-shard Flutter tests)
[group('verify')]
check-all:
  @just _guard check-all

# Run exhaustive verification suite (includes Rust doctests and heavy fuzz/proptest/stress/bench binaries)
[group('verify')]
check-full:
  @just _guard check-full

# Run unified repository guards (native Rust engine: policy lock, syn AST, i18n, ratchets, shard coverage, docs, CI, formatting)
[group('verify')]
[unix]
guard *flags: _ensure-ast
  @target/release/bistre-lint-ast --guard --with-fmt {{flags}}

[group('verify')]
[windows]
guard *flags: _ensure-ast
  @& target/release/bistre-lint-ast.exe --guard --with-fmt {{flags}}

# Scan for unused public Rust items, Dart files/classes, and L10nKey entries (`--strict` fails on any hit)
[group('verify')]
dead-code *flags:
  @just _guard dead-code {{flags}}

# Print recipes affected by unverified changes (`--run` executes them and updates the ledger)
[group('verify')]
affected *flags:
  @just _guard affected {{flags}}

# Show cache-budget warnings and files changed since the last green verification run
[group('verify')]
status:
  @just _guard status

# Verify Markdown plan and architecture docs reference only existing repo paths and justfile recipes
[group('verify')]
verify-plan *paths:
  @just _guard verify-plan {{paths}}

# Run all Rust unit, integration, in-process FFI, and doc tests, plus daemon health smoke check
[group('test')]
test-rust:
  @just _guard step --locked --no-prune --title cargo-nextest --repro-recipe test-rust --verbose-arg --status-level --verbose-arg pass --verbose-arg --show-progress --verbose-arg counter --cmd cargo nextest run --locked --workspace
  @just _guard step --locked --no-prune --title cargo-nextest-ffi --repro-recipe test-rust --verbose-arg --status-level --verbose-arg pass --verbose-arg --show-progress --verbose-arg counter --cmd cargo nextest run --locked -p bistre-ffi --features in-process-engine
  @just _guard step --locked --no-prune --title cargo-doctest --repro-recipe test-rust --cmd cargo test --doc --locked --workspace
  @just _guard smoke

# Run all 60 non-gallery Flutter test suites across 4 parallel shards (reports slow-suite outliers)
[group('test')]
test-flutter *flags:
  @just _guard run-flutter-tests --locked --no-prune {{flags}}

# Run Dart workspace tooling unit tests (bistre_lints, bistre_i18n, bistre_guard)
[group('test')]
test-tools:
  @just _guard step --title test-tools --repro-recipe test-tools --cmd dart test tools/bistre_lints tools/bistre_i18n tools/bistre_guard

# Run all Dart tooling tests and parallel Flutter test shards
[group('test')]
test-dart: test-tools test-flutter

# Run Android Kotlin/Robolectric unit tests (bootstraps Gradle wrapper if absent)
[group('test')]
[unix]
[working-directory: 'apps/bistre_app']
test-android:
  @export BISTRE_ALLOW_DEBUG_SIGNING=1; \
  mkdir -p .dart_tool; \
  printf '{"skip_native":true}\n' > .dart_tool/bistre_hook_mode.json; \
  trap 'rm -f .dart_tool/bistre_hook_mode.json' EXIT; \
  if [ ! -x android/gradlew ] || [ ! -f android/gradle/wrapper/gradle-wrapper.jar ] || [ ! -f android/local.properties ]; then \
    flutter build apk --config-only; \
  fi; \
  cd android && ./gradlew testDebugUnitTest -Ptarget-platform=android-arm64

# Run Android Kotlin/Robolectric unit tests (bootstraps Gradle wrapper if absent)
[group('test')]
[windows]
[working-directory: 'apps/bistre_app']
test-android:
  @$env:BISTRE_ALLOW_DEBUG_SIGNING = "1"; \
  New-Item -ItemType Directory -Force -Path '.dart_tool' | Out-Null; \
  Set-Content -NoNewline -Encoding Ascii -Path '.dart_tool/bistre_hook_mode.json' -Value '{"skip_native":true}'; \
  try { \
    if (-not (Test-Path 'android/gradlew.bat') -or -not (Test-Path 'android/gradle/wrapper/gradle-wrapper.jar') -or -not (Test-Path 'android/local.properties')) { \
      flutter build apk --config-only; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE } \
    }; \
    Push-Location android; \
    try { & .\gradlew.bat testDebugUnitTest -Ptarget-platform=android-arm64; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE } } finally { Pop-Location } \
  } finally { Remove-Item -Force -ErrorAction SilentlyContinue '.dart_tool/bistre_hook_mode.json' }

# Compare committed 1:1 Linux golden baselines via the gallery preset
[group('test')]
[unix]
[working-directory: 'apps/bistre_app']
test-goldens:
  @BISTRE_GOLDENS=compare flutter test -P gallery test/gallery_test.dart

# Compare committed 1:1 Linux golden baselines via the gallery preset
[group('test')]
[windows]
[working-directory: 'apps/bistre_app']
test-goldens:
  @$env:BISTRE_GOLDENS = "compare"; flutter test -P gallery test/gallery_test.dart

# Download Linux golden baselines from the latest (or specified) CI run into test/goldens/linux/
[group('test')]
[unix]
sync-goldens run_id='':
  @set -euo pipefail; \
  id="{{run_id}}"; \
  if [ -z "$id" ]; then \
    id="$(gh run list --workflow ci.yml --limit 10 --json databaseId --jq '.[].databaseId' | while read -r r; do \
      if gh api "repos/{owner}/{repo}/actions/runs/$r/artifacts" --jq '.artifacts[].name' 2>/dev/null | grep -qx 'ui-gallery-linux'; then echo "$r"; break; fi; \
    done)"; \
  fi; \
  if [ -z "$id" ]; then echo "ERROR: no recent ci.yml run has a ui-gallery-linux artifact (trigger: gh workflow run sync-goldens.yml)" >&2; exit 1; fi; \
  tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT; \
  gh run download "$id" -n ui-gallery-linux -D "$tmp"; \
  count="$(find "$tmp" -maxdepth 1 -name '*.png' | wc -l | tr -d ' ')"; \
  if [ "$count" -eq 0 ] || [ "$count" -gt 96 ]; then echo "ERROR: expected 1..96 PNGs in ui-gallery-linux, found $count" >&2; exit 1; fi; \
  rm -f apps/bistre_app/test/goldens/linux/*.png; \
  cp "$tmp"/*.png apps/bistre_app/test/goldens/linux/; \
  echo "Synced $count Linux golden PNG(s) from CI run $id into apps/bistre_app/test/goldens/linux/."

# Download Linux golden baselines from the latest (or specified) CI run into test/goldens/linux/
[group('test')]
[windows]
sync-goldens run_id='':
  @$id = "{{run_id}}"; \
  if (-not $id) { \
    $runs = (gh run list --workflow ci.yml --limit 10 --json databaseId --jq '.[].databaseId') -split "`r?`n" | Where-Object { $_ }; \
    foreach ($r in $runs) { \
      $arts = (gh api "repos/{owner}/{repo}/actions/runs/$r/artifacts" --jq '.artifacts[].name' 2>$null) -split "`r?`n"; \
      if ($arts -contains 'ui-gallery-linux') { $id = $r; break } \
    } \
  }; \
  if (-not $id) { Write-Error "No recent ci.yml run has a ui-gallery-linux artifact (trigger: gh workflow run sync-goldens.yml)"; exit 1 }; \
  $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("bistre_goldens_" + [System.Guid]::NewGuid().ToString("N")); \
  New-Item -ItemType Directory -Path $tmp | Out-Null; \
  try { \
    gh run download $id -n ui-gallery-linux -D $tmp; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }; \
    $pngs = Get-ChildItem -File -Filter '*.png' $tmp; \
    if ($pngs.Count -eq 0 -or $pngs.Count -gt 96) { Write-Error "Expected 1..96 PNGs in ui-gallery-linux, found $($pngs.Count)"; exit 1 }; \
    Remove-Item -Force -ErrorAction SilentlyContinue 'apps/bistre_app/test/goldens/linux/*.png'; \
    Copy-Item -Path (Join-Path $tmp '*.png') -Destination 'apps/bistre_app/test/goldens/linux/' -Force; \
    Write-Output "Synced $($pngs.Count) Linux golden PNG(s) from CI run $id into apps/bistre_app/test/goldens/linux/." \
  } finally { Remove-Item -Recurse -Force -ErrorAction SilentlyContinue $tmp }

# Render and compare the UI gallery from scratch into apps/bistre_app/build/ui_gallery/
[group('test')]
[unix]
[working-directory: 'apps/bistre_app']
ui-gallery:
  @cd ../.. && bash tools/bistre_guard/scripts/run_aot.sh bistre_guard clean-gallery
  @BISTRE_GOLDENS=compare BISTRE_CAPTURE_GALLERY=1 flutter test -P gallery test/gallery_test.dart

# Render and compare the UI gallery from scratch into apps/bistre_app/build/ui_gallery/
[group('test')]
[windows]
[working-directory: 'apps/bistre_app']
ui-gallery:
  @Push-Location ../..; & pwsh -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File tools/bistre_guard/scripts/run_aot.ps1 bistre_guard clean-gallery; $ec = $LASTEXITCODE; Pop-Location; if ($ec -ne 0) { exit $ec }
  @$env:BISTRE_GOLDENS = "compare"; $env:BISTRE_CAPTURE_GALLERY = "1"; flutter test -P gallery test/gallery_test.dart

# Run repeatable performance probes (streaming frame budget + 300-chat desktop cold start & idle RSS)
[group('test')]
perf *flags:
  @just _guard perf --rss-report-only {{flags}}

# Run Rust Clippy complexity gates, desktop FFI dependency isolation, and cargo-deny supply-chain check
[group('lint')]
lint-rust:
  @just _guard clippy-check --no-prune
  @just _guard clippy-check --no-prune -p bistre-ffi --features in-process-engine
  @just _guard ffi-isolation
  @just _guard step --title cargo-deny --repro-recipe lint-rust --cmd cargo deny --locked check

# Run strict Dart and Flutter static analysis in one workspace pass (--fatal-infos --fatal-warnings + all bistre_lints rules)
[group('lint')]
lint-dart:
  @just _guard step --title dart-analyze --repro-recipe lint-dart --cmd dart analyze --fatal-infos --fatal-warnings apps/bistre_app tools/bistre_lints tools/bistre_i18n tools/bistre_guard

# Format all Rust and Dart source files in place
[group('lint')]
fmt:
  @cargo fmt --all
  @dart format apps/bistre_app/lib apps/bistre_app/test apps/bistre_app/hook tools/bistre_lints tools/bistre_i18n tools/bistre_guard

# Verify Rust and Dart formatting without modifying files
[group('lint')]
fmt-check:
  @just _guard step --title cargo-fmt --repro-recipe fmt --cmd cargo fmt --all --check
  @just _guard step --title dart-format --repro-recipe fmt --cmd dart format --output=none --set-exit-if-changed apps/bistre_app/lib apps/bistre_app/test apps/bistre_app/hook tools/bistre_lints tools/bistre_i18n tools/bistre_guard

# Cross-check pure-Rust unix and android crate arms without C cross-compilers
[group('lint')]
[unix]
check-cross-targets:
  @installed="$(rustup target list --installed)"; \
  for t in x86_64-unknown-linux-gnu aarch64-linux-android; do \
    if ! printf '%s\n' "$installed" | grep -qx "$t"; then \
      echo "ERROR: missing rustup target '$t'. Install with: rustup target add x86_64-unknown-linux-gnu aarch64-linux-android" >&2; \
      exit 1; \
    fi; \
  done
  @just _guard clippy-check --no-prune --target x86_64-unknown-linux-gnu -p bistre-protocol -p bistre-crypto -p bistre-ipc-client -p bistre-lint-ast
  @just _guard clippy-check --no-prune --target aarch64-linux-android -p bistre-protocol -p bistre-crypto -p bistre-ipc-client

# Cross-check pure-Rust unix and android crate arms without C cross-compilers
[group('lint')]
[windows]
check-cross-targets:
  @$installed = & rustup target list --installed; \
  foreach ($t in @('x86_64-unknown-linux-gnu', 'aarch64-linux-android')) { \
    if ($installed -notcontains $t) { \
      [Console]::Error.WriteLine("ERROR: missing rustup target '$t'. Install with: rustup target add x86_64-unknown-linux-gnu aarch64-linux-android"); \
      exit 1 \
    } \
  }
  @just _guard clippy-check --no-prune --target x86_64-unknown-linux-gnu -p bistre-protocol -p bistre-crypto -p bistre-ipc-client -p bistre-lint-ast
  @just _guard clippy-check --no-prune --target aarch64-linux-android -p bistre-protocol -p bistre-crypto -p bistre-ipc-client

# Validate ICU localization catalogs, Rust DiagnosticKey parity, and generated Dart/JSON assets
[group('i18n')]
[unix]
i18n-check *flags: _ensure-ast
  @target/release/bistre-lint-ast --guard --i18n-check {{flags}}

[group('i18n')]
[windows]
i18n-check *flags: _ensure-ast
  @& target/release/bistre-lint-ast.exe --guard --i18n-check {{flags}}

# Regenerate typed Dart L10nKey enum and bundled locale assets from l10n/catalog/
[group('i18n')]
i18n-gen:
  @just _i18n gen

# Build desktop Rust daemon (`--profile release-daemon` on `--release`) and IPC-only FFI library (`--profile release-ffi`)
[group('build')]
[unix]
build-desktop-rust *flags:
  @args=({{flags}}); is_rel=0; extra=(); \
  for a in "${args[@]}"; do \
    if [ "$a" = "--release" ]; then is_rel=1; else extra+=("$a"); fi; \
  done; \
  if [ "$is_rel" -eq 1 ]; then \
    CFLAGS="-Oz -fno-unwind-tables -fno-asynchronous-unwind-tables -DSQLITE_OMIT_LOAD_EXTENSION -DSQLITE_OMIT_DEPRECATED -DSQLITE_OMIT_UTF16 -DSQLITE_OMIT_TRACE -DSQLITE_OMIT_PROGRESS_CALLBACK -DSQLITE_OMIT_TCL_VARIABLE -USQLITE_ENABLE_FTS3 -USQLITE_ENABLE_FTS3_PARENTHESIS -USQLITE_ENABLE_RTREE -USQLITE_ENABLE_DBSTAT_VTAB -USQLITE_ENABLE_STAT4 -USQLITE_SOUNDEX -USQLITE_ENABLE_JSON1 -DSQLITE_OMIT_JSON -DSQLITE_OMIT_COMPLETE -DSQLITE_OMIT_GET_TABLE -DSQLITE_OMIT_SHARED_CACHE -DSQLITE_OMIT_DESERIALIZE -DSQLITE_OMIT_AUTHORIZATION ${CFLAGS:-}" \
    RUSTFLAGS="${RUSTFLAGS:-} -C force-unwind-tables=no -C link-arg=-Wl,--gc-sections -C link-arg=-Wl,--no-eh-frame-hdr" \
      cargo build --locked --profile release-daemon -p bistre-daemon "${extra[@]}"; \
    mkdir -p target/release; \
    cp -f target/release-daemon/bistre-daemon target/release/bistre-daemon; \
    cargo build --locked --profile release-ffi -p bistre-ffi "${extra[@]}"; \
    cp -f target/release-ffi/libbistre_ffi.so target/release/libbistre_ffi.so; \
  else \
    cargo build --locked -p bistre-daemon -p bistre-ffi "${args[@]}"; \
  fi

[group('build')]
[windows]
build-desktop-rust *flags:
  @$raw = "{{flags}}"; \
  $tokens = if ([string]::IsNullOrWhiteSpace($raw)) { @() } else { $raw -split '\s+' }; \
  $isRel = $tokens -contains '--release'; \
  if ($isRel) { \
    $extra = @($tokens | Where-Object { $_ -ne '--release' }); \
    $prevCflags = $env:CFLAGS; \
    $env:CFLAGS = "/O1 -DSQLITE_OMIT_LOAD_EXTENSION -DSQLITE_OMIT_DEPRECATED -DSQLITE_OMIT_UTF16 -DSQLITE_OMIT_TRACE -DSQLITE_OMIT_PROGRESS_CALLBACK -DSQLITE_OMIT_TCL_VARIABLE /USQLITE_ENABLE_FTS3 /USQLITE_ENABLE_FTS3_PARENTHESIS /USQLITE_ENABLE_RTREE /USQLITE_ENABLE_DBSTAT_VTAB /USQLITE_ENABLE_STAT4 /USQLITE_SOUNDEX /USQLITE_ENABLE_JSON1 -DSQLITE_OMIT_JSON -DSQLITE_OMIT_COMPLETE -DSQLITE_OMIT_GET_TABLE -DSQLITE_OMIT_SHARED_CACHE -DSQLITE_OMIT_DESERIALIZE -DSQLITE_OMIT_AUTHORIZATION $prevCflags".Trim(); \
    try { \
      cargo build --locked --profile release-daemon -p bistre-daemon @extra; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }; \
    } finally { $env:CFLAGS = $prevCflags }; \
    New-Item -ItemType Directory -Force -Path target/release | Out-Null; \
    Copy-Item -Force target/release-daemon/bistre-daemon.exe target/release/bistre-daemon.exe; \
    cargo build --locked --profile release-ffi -p bistre-ffi @extra; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }; \
    Copy-Item -Force target/release-ffi/bistre_ffi.dll target/release/bistre_ffi.dll; \
  } else { \
    cargo build --locked -p bistre-daemon -p bistre-ffi @tokens; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }; \
  }

# Regenerate flutter_rust_bridge v2 bindings
[group('build')]
codegen-frb:
  @flutter_rust_bridge_codegen generate --config-file apps/bistre_app/flutter_rust_bridge.yaml

# Verify Android 16 KiB ELF PT_LOAD alignment of a .so, directory of .so files, or APK
[group('build')]
verify-16kb path:
  @just _guard verify-elf "{{path}}"

# Report workspace build-cache usage against Spec 11 storage budgets
[group('workspace')]
disk:
  @just _guard disk

# Non-destructively prune stale Cargo incremental/build units, orphaned deps, and oversized logs
[group('workspace')]
prune:
  @just _guard prune

# Print the unified application version (Cargo.toml = pubspec.yaml)
[group('workspace')]
[unix]
version:
  @bash tools/bistre_guard/scripts/run_aot.sh bistre_version show

# Print the unified application version (Cargo.toml = pubspec.yaml)
[group('workspace')]
[windows]
version:
  @& pwsh -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File tools/bistre_guard/scripts/run_aot.ps1 bistre_version show

# Raise the app version (patch, minor, major, or exact X.Y.Z above current)
[group('workspace')]
[unix]
bump part="patch":
  @bash tools/bistre_guard/scripts/run_aot.sh bistre_version bump {{part}}

# Raise the app version (patch, minor, major, or exact X.Y.Z above current)
[group('workspace')]
[windows]
bump part="patch":
  @& pwsh -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File tools/bistre_guard/scripts/run_aot.ps1 bistre_version bump {{part}}

# Configure git hooks (pre-commit staged-blob guard + pre-push full verification)
[group('workspace')]
install-hooks:
  @git config core.hooksPath .githooks

# Verify .guard/policy.lock.json SHA-256 hashes and numeric ratchets
[group('policy')]
[unix]
policy-verify *flags: _ensure-ast
  @target/release/bistre-lint-ast --guard --policy-verify {{flags}}

[group('policy')]
[windows]
policy-verify *flags: _ensure-ast
  @& target/release/bistre-lint-ast.exe --guard --policy-verify {{flags}}

# Deterministically update .guard/policy.lock.json (non-interactive; --yes / --non-interactive accepted)
[group('policy')]
[unix]
policy-rehash *flags: _ensure-ast
  @target/release/bistre-lint-ast --policy-rehash {{flags}}

[group('policy')]
[windows]
policy-rehash *flags: _ensure-ast
  @& target/release/bistre-lint-ast.exe --policy-rehash {{flags}}
