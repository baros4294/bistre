set shell := ["bash", "-euo", "pipefail", "-c"]
set windows-shell := ["powershell.exe", "-NoLogo", "-Command"]

# Build/refresh the AOT bistre_guard binary and syn bistre-lint-ast binary only when stale
[unix]
_ensure-guard:
  @mkdir -p .bistre-local/bin
  @BIN=".bistre-local/bin/bistre_guard"; \
  if [ ! -x "$BIN" ] || [ -n "$(find tools/bistre_guard/lib tools/bistre_guard/bin tools/bistre_i18n/lib pubspec.lock -type f -newer "$BIN" 2>/dev/null | head -n 1)" ]; then \
    dart compile exe tools/bistre_guard/bin/bistre_guard.dart -o "$BIN" >/dev/null; \
  fi
  @AST="target/debug/bistre-lint-ast"; \
  if [ ! -x "$AST" ] || [ -n "$(find tools/bistre-lint-ast/src tools/bistre-lint-ast/Cargo.toml -type f -newer "$AST" 2>/dev/null | head -n 1)" ]; then \
    cargo build --locked -p bistre-lint-ast >/dev/null; \
  fi

[windows]
_ensure-guard:
  @$null = New-Item -ItemType Directory -Force -Path ".bistre-local/bin"; \
  $bin = ".bistre-local/bin/bistre_guard.exe"; \
  $needBin = -not (Test-Path $bin); \
  if (-not $needBin) { \
    $binTime = (Get-Item $bin).LastWriteTimeUtc; \
    $newest = Get-ChildItem -File -Recurse tools/bistre_guard/lib, tools/bistre_guard/bin, tools/bistre_i18n/lib | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1; \
    if ($newest -and $newest.LastWriteTimeUtc -gt $binTime) { $needBin = $true } \
    elseif ((Test-Path pubspec.lock) -and (Get-Item pubspec.lock).LastWriteTimeUtc -gt $binTime) { $needBin = $true } \
  }; \
  if ($needBin) { dart compile exe tools/bistre_guard/bin/bistre_guard.dart -o $bin | Out-Null; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE } }; \
  $ast = "target/debug/bistre-lint-ast.exe"; \
  $needAst = -not (Test-Path $ast); \
  if (-not $needAst) { \
    $astTime = (Get-Item $ast).LastWriteTimeUtc; \
    $newestRs = Get-ChildItem -File -Recurse tools/bistre-lint-ast/src, tools/bistre-lint-ast/Cargo.toml | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1; \
    if ($newestRs -and $newestRs.LastWriteTimeUtc -gt $astTime) { $needAst = $true } \
  }; \
  if ($needAst) { cargo build --locked -p bistre-lint-ast | Out-Null; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE } }

[unix]
_guard *args: _ensure-guard
  @.bistre-local/bin/bistre_guard {{args}}

[windows]
_guard *args: _ensure-guard
  @& ".bistre-local/bin/bistre_guard.exe" {{args}}

# Format Rust and Dart codebases
fmt:
  cargo fmt --all
  dart format apps/bistre_app/lib apps/bistre_app/test apps/bistre_app/hook tools/bistre_lints tools/bistre_i18n tools/bistre_guard

# Check formatting without modifying files
fmt-check:
  cargo fmt --all -- --check
  dart format --output=none --set-exit-if-changed apps/bistre_app/lib apps/bistre_app/test apps/bistre_app/hook tools/bistre_lints tools/bistre_i18n tools/bistre_guard

# Print the app version (Cargo.toml = pubspec.yaml)
version:
  dart run tools/bistre_guard/bin/bistre_version.dart show

# Raise the app version: patch, minor, major, or an exact X.Y.Z above the current one
bump part="patch":
  dart run tools/bistre_guard/bin/bistre_version.dart bump {{part}}

# Run unified AOT guard (policy lock, syn AST, i18n, ratchets, hygiene, doc-sync, version-parity, CI security)
[unix]
guard *flags: _ensure-guard
  @.bistre-local/bin/bistre_guard {{flags}}

[windows]
guard *flags: _ensure-guard
  @& ".bistre-local/bin/bistre_guard.exe" {{flags}}

# Verify .guard/policy.lock.json hashes and ratchets
policy-verify *flags:
  @just _guard policy-verify {{flags}}

# Interactively update .guard/policy.lock.json (requires human TTY; zero env-var bypass)
policy-rehash:
  @just _guard policy-rehash

# Scan for unused public Rust items, Dart files/classes, and L10nKey entries (`just dead-code --strict` fails on any hit)
dead-code *flags:
  @just _guard dead-code {{flags}}

# Run Rust Clippy, supply-chain deny, and boundary checks (single-run lock + storage budget)
lint-rust:
  @just _guard locked cargo clippy --locked --workspace --all-targets -- -D warnings
  cargo deny --locked check

# Run Dart static analysis (strict --fatal-infos --fatal-warnings + all 13 bistre_lints rules across apps/ and tools/)
lint-dart:
  flutter analyze --fatal-infos --fatal-warnings apps/bistre_app
  dart analyze --fatal-infos --fatal-warnings tools/bistre_lints tools/bistre_i18n tools/bistre_guard

# Validate ICU localization catalogs, Rust DiagnosticKey parity, and generated assets
i18n-check *flags:
  @just _guard i18n-check {{flags}}

# Regenerate typed Dart i18n keys and bundled locale assets
i18n-gen:
  @just _guard i18n-gen

# Regenerate flutter_rust_bridge v2 bindings
codegen-frb:
  flutter_rust_bridge_codegen generate --config-file apps/bistre_app/flutter_rust_bridge.yaml

# Run all Rust unit, integration, and doc tests, then smoke-test the daemon binary
test-rust:
  @just _guard locked cargo nextest run --locked --workspace
  @just _guard locked cargo test --doc --locked --workspace
  @just _guard smoke

# Run Dart workspace tooling unit tests
test-tools:
  dart test tools/bistre_lints tools/bistre_i18n tools/bistre_guard

# Run Flutter widget, a11y, RTL, contrast, and live Rust FRB v2 tests
[unix]
[working-directory: 'apps/bistre_app']
test-flutter: _ensure-guard
  ../../.bistre-local/bin/bistre_guard locked flutter test

[windows]
[working-directory: 'apps/bistre_app']
test-flutter: _ensure-guard
  & "..\..\.bistre-local\bin\bistre_guard.exe" locked flutter test

# Render the UI gallery from scratch into apps/bistre_app/build/ui_gallery/ (stale PNGs are removed first)
[unix]
[working-directory: 'apps/bistre_app']
ui-gallery: _ensure-guard
  ../../.bistre-local/bin/bistre_guard clean-gallery
  ../../.bistre-local/bin/bistre_guard locked flutter test --tags gallery --dart-define=BISTRE_CAPTURE_GALLERY=1

[windows]
[working-directory: 'apps/bistre_app']
ui-gallery: _ensure-guard
  & "..\..\.bistre-local\bin\bistre_guard.exe" clean-gallery
  & "..\..\.bistre-local\bin\bistre_guard.exe" locked flutter test --tags gallery --dart-define=BISTRE_CAPTURE_GALLERY=1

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
