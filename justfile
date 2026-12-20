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

# Format Rust and Dart codebases
fmt:
  cargo fmt --all
  dart format apps/bistre_app/lib apps/bistre_app/test apps/bistre_app/hook tools/bistre_lints tools/bistre_i18n tools/bistre_guard

# Check formatting without modifying files
fmt-check:
  cargo fmt --all -- --check
  dart format --output=none --set-exit-if-changed apps/bistre_app/lib apps/bistre_app/test apps/bistre_app/hook tools/bistre_lints tools/bistre_i18n tools/bistre_guard

# Print the app version (Cargo.toml = pubspec.yaml)
[unix]
version:
  @bash tools/bistre_guard/scripts/run_aot.sh bistre_version show

[windows]
version:
  @& pwsh -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File tools/bistre_guard/scripts/run_aot.ps1 bistre_version show

# Raise the app version: patch, minor, major, or an exact X.Y.Z above the current one
[unix]
bump part="patch":
  @bash tools/bistre_guard/scripts/run_aot.sh bistre_version bump {{part}}

[windows]
bump part="patch":
  @& pwsh -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File tools/bistre_guard/scripts/run_aot.ps1 bistre_version bump {{part}}

# Run unified hash-cached AOT guard (policy lock, syn AST, i18n, SLOC/ratchets, test hygiene, anti-perf, doc-sync, CI security, formatting)
guard *flags:
  @just _guard --with-fmt {{flags}}

# Verify .guard/policy.lock.json hashes and ratchets
policy-verify *flags:
  @just _guard policy-verify {{flags}}

# Interactively update .guard/policy.lock.json (requires human TTY; zero env-var bypass)
policy-rehash:
  @just _guard policy-rehash

# Scan for unused public Rust items, Dart files/classes, and L10nKey entries (`just dead-code --strict` fails on any hit)
dead-code *flags:
  @just _guard dead-code {{flags}}

# Run Rust Clippy (default workspace + feature-flagged in-process FFI), FFI isolation, and supply-chain deny
lint-rust:
  @just _guard clippy-check --no-prune
  @just _guard clippy-check --no-prune -p bistre-ffi --features in-process-engine
  @just _guard ffi-isolation
  cargo deny --locked check

# Cross-check pure-Rust #[cfg(unix)] and #[cfg(android)] crate arms from any host without C cross-compilers.
# C-sys crates (`bistre-storage` rusqlite/cc, `bistre-core` and `bistre-daemon` ring/blake3/cc,
# `bistre-ffi` dart-sys/cc) require native Linux/Android C toolchains and are checked in CI.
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

# Verify Markdown plan/architecture documents reference only existing repo paths and justfile recipes (A-062)
verify-plan *paths:
  @just _guard verify-plan {{paths}}

# Run Dart static analysis (strict --fatal-infos --fatal-warnings + all bistre_lints rules across apps/ and tools/)
lint-dart:
  flutter analyze --fatal-infos --fatal-warnings apps/bistre_app
  dart analyze --fatal-infos --fatal-warnings tools/bistre_lints tools/bistre_i18n tools/bistre_guard

# Validate ICU localization catalogs, Rust DiagnosticKey parity, and generated assets (hash-cached AOT)
i18n-check:
  @just _i18n check

# Regenerate typed Dart i18n keys and bundled locale assets (hash-cached AOT)
i18n-gen:
  @just _i18n gen

# Regenerate flutter_rust_bridge v2 bindings
codegen-frb:
  flutter_rust_bridge_codegen generate --config-file apps/bistre_app/flutter_rust_bridge.yaml

# Build desktop Rust daemon and IPC-only FFI library in one unified Cargo invocation
build-desktop-rust *flags:
  cargo build --locked -p bistre-daemon -p bistre-ffi {{flags}}

# Run all Rust unit, integration, and doc tests, then smoke-test the daemon binary
test-rust:
  @just _guard locked --no-prune cargo nextest run --locked --workspace
  @just _guard locked --no-prune cargo nextest run --locked -p bistre-ffi --features in-process-engine
  @just _guard locked --no-prune cargo test --doc --locked --workspace
  @just _guard smoke

# Run Dart workspace tooling unit tests
test-tools:
  dart test tools/bistre_lints tools/bistre_i18n tools/bistre_guard

# Run Flutter non-gallery domain unit, widget, a11y, RTL, and contrast tests in a single isolate
[unix]
[working-directory: 'apps/bistre_app']
test-flutter:
  @cd ../.. && bash tools/bistre_guard/scripts/run_aot.sh bistre_guard locked --no-prune bash -c "cd apps/bistre_app && flutter test test/all_tests_runner.dart"

[windows]
[working-directory: 'apps/bistre_app']
test-flutter:
  @Push-Location ../..; & pwsh -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File tools/bistre_guard/scripts/run_aot.ps1 bistre_guard locked --no-prune pwsh -NoLogo -NoProfile -NonInteractive -Command 'Set-Location apps/bistre_app; flutter test test/all_tests_runner.dart; exit $LASTEXITCODE'; $ec = $LASTEXITCODE; Pop-Location; exit $ec

# Compare committed 1:1 Linux golden baselines via the gallery preset
[unix]
[working-directory: 'apps/bistre_app']
test-goldens:
  BISTRE_GOLDENS=compare flutter test -P gallery test/gallery_test.dart

[windows]
[working-directory: 'apps/bistre_app']
test-goldens:
  $env:BISTRE_GOLDENS = "compare"; flutter test -P gallery test/gallery_test.dart

# Render and compare the UI gallery from scratch into apps/bistre_app/build/ui_gallery/
[unix]
[working-directory: 'apps/bistre_app']
ui-gallery:
  @cd ../.. && bash tools/bistre_guard/scripts/run_aot.sh bistre_guard clean-gallery
  BISTRE_GOLDENS=compare BISTRE_CAPTURE_GALLERY=1 flutter test -P gallery test/gallery_test.dart

[windows]
[working-directory: 'apps/bistre_app']
ui-gallery:
  @Push-Location ../..; & pwsh -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File tools/bistre_guard/scripts/run_aot.ps1 bistre_guard clean-gallery; $ec = $LASTEXITCODE; Pop-Location; if ($ec -ne 0) { exit $ec }
  $env:BISTRE_GOLDENS = "compare"; $env:BISTRE_CAPTURE_GALLERY = "1"; flutter test -P gallery test/gallery_test.dart

# Run all Dart & Flutter tests (cross-platform safe on Windows PowerShell and Linux bash)
test-dart: test-tools test-flutter

# Verify Android 16KB ELF PT_LOAD alignment of a .so, a directory of .so files, or an APK (pure Dart, no llvm-readelf)
verify-16kb path:
  @just _guard verify-elf "{{path}}"

# Report workspace build-cache usage against Spec 11 storage budgets
disk:
  @just _guard disk

# Non-destructively prune stale Cargo incremental/build units, orphaned deps, and oversized logs (never cargo clean)
prune:
  @just _guard prune

# Show storage warnings and files changed since the last green verification run
status:
  @just _guard status

# Print the recipes affected by unverified changes (`just affected --run` runs them and records the ledger)
affected *flags:
  @just _guard affected {{flags}}

# Repeatable perf harness: streaming frame probe + 300-chat desktop cold start & idle RSS (`--android` adds adb probes)
perf *flags:
  @just _guard perf --rss-report-only {{flags}}

# Install the repository git hooks (pre-commit staged-blob guard + pre-push full verification)
install-hooks:
  git config core.hooksPath .githooks

# Fast deterministic gate (fmt-check + unified guard + lint-dart + dead-code --strict)
check-fast:
  @just _guard check-fast

# Run full local verification suite (parallel fast gates, then locked Rust/Flutter tests) and record ledger + receipt
check-all:
  @just _guard check-all
