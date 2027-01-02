set shell := ["bash", "-euo", "pipefail", "-c"]
set windows-shell := ["pwsh", "-NoLogo", "-NoProfile", "-Command"]

# List available recipes.
default:
    @just --list

# Build the consolidated bistre-tool binary when missing or stale (LTO off for fast local builds).
[unix]
tool-build:
    bin="./target/release/bistre-tool"; if [ ! -x "$bin" ] || [ -n "$(find tools/bistre-tool/src tools/bistre-tool/Cargo.toml Cargo.lock -newer "$bin" -print -quit 2>/dev/null)" ]; then CARGO_PROFILE_RELEASE_LTO=off cargo build --release -p bistre-tool; fi

# Build the consolidated bistre-tool binary when missing or stale (LTO off for fast local builds).
[windows]
tool-build:
    $bin = 'target/release/bistre-tool.exe'; $stale = -not (Test-Path $bin); if (-not $stale) { $binTime = (Get-Item $bin).LastWriteTimeUtc; $stale = @(Get-ChildItem -Path tools/bistre-tool/src -Recurse -File -Filter *.rs; Get-Item tools/bistre-tool/Cargo.toml,Cargo.lock) | Where-Object { $_.LastWriteTimeUtc -gt $binTime } | Select-Object -First 1 }; if ($stale) { $env:CARGO_PROFILE_RELEASE_LTO='off'; cargo build --release -p bistre-tool; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE } }

# Fast local check: bistre-tool checks + Rust/Dart formatting in parallel.
[unix]
check: tool-build
    ./target/release/bistre-tool check --with-fmt & pid_tool=$!; dart format --output=none --set-exit-if-changed apps/bistre_app/lib apps/bistre_app/test tools/bistre_lints & pid_dart=$!; rc=0; wait "$pid_tool" || rc=$?; wait "$pid_dart" || rc=$?; exit "$rc"

# Fast local check: bistre-tool checks + Rust/Dart formatting in parallel.
[windows]
check: tool-build
    $jTool = Start-Job -ScriptBlock { param($d) Set-Location $d; & ./target/release/bistre-tool.exe check --with-fmt; $LASTEXITCODE } -ArgumentList $PWD.Path; $jDart = Start-Job -ScriptBlock { param($d) Set-Location $d; dart format --output=none --set-exit-if-changed apps/bistre_app/lib apps/bistre_app/test tools/bistre_lints; $LASTEXITCODE } -ArgumentList $PWD.Path; $rTool = Receive-Job -Job $jTool -Wait -AutoRemoveJob; $rDart = Receive-Job -Job $jDart -Wait -AutoRemoveJob; $ecTool = @($rTool)[-1]; $ecDart = @($rDart)[-1]; if ($rTool.Count -gt 1) { $rTool[0..($rTool.Count - 2)] }; if ($rDart.Count -gt 1) { $rDart[0..($rDart.Count - 2)] }; if ($ecTool -ne 0) { exit $ecTool }; if ($ecDart -ne 0) { exit $ecDart }

# Full local verification: check + lint + fast tests + SSD-safe generational prune.
check-all: check lint test prune

# Generational prune of stale Cargo/Flutter/temp artifacts while keeping warm build caches.
prune *flags: tool-build
    ./target/release/bistre-tool prune {{flags}}

# Complete pre-merge verification including Flutter gallery goldens.
check-full: check-all test-goldens

# Lint both Rust and Dart workspaces.
lint: lint-rust lint-dart

# Lint Rust crates (clippy + unified FFI in-process clippy + desktop FFI isolation).
lint-rust: tool-build
    cargo clippy --workspace --all-targets -- -D warnings
    cargo clippy -p bistre-ffi --features in-process-engine --all-targets -- -D warnings
    ./target/release/bistre-tool ffi-isolation

# Lint Dart/Flutter app and run the standalone AOT bistre_lints CLI.
[unix]
lint-dart:
    if [ ! -f tools/bistre_lints/.dart_tool/package_config.json ] || [ tools/bistre_lints/pubspec.lock -nt tools/bistre_lints/.dart_tool/package_config.json ]; then (cd tools/bistre_lints && (dart pub get --enforce-lockfile --offline || dart pub get --enforce-lockfile)); fi
    dart analyze --fatal-infos --fatal-warnings analysis_options.yaml apps/bistre_app tools/bistre_lints
    bin="tools/bistre_lints/.dart_tool/bistre_lints"; if [ ! -x "$bin" ] || [ -n "$(find tools/bistre_lints/bin tools/bistre_lints/lib tools/bistre_lints/pubspec.yaml tools/bistre_lints/pubspec.lock -newer "$bin" -print -quit 2>/dev/null)" ]; then mkdir -p tools/bistre_lints/.dart_tool && dart compile exe tools/bistre_lints/bin/bistre_lints.dart -o "$bin"; fi; "$bin" apps/bistre_app tools/bistre_lints

# Lint Dart/Flutter app and run the standalone AOT bistre_lints CLI.
[windows]
lint-dart:
    $pkg = 'tools/bistre_lints/.dart_tool/package_config.json'; if (-not (Test-Path $pkg) -or ((Test-Path 'tools/bistre_lints/pubspec.lock') -and ((Get-Item 'tools/bistre_lints/pubspec.lock').LastWriteTimeUtc -gt (Get-Item $pkg).LastWriteTimeUtc))) { Push-Location tools/bistre_lints; try { dart pub get --enforce-lockfile --offline; if ($LASTEXITCODE -ne 0) { dart pub get --enforce-lockfile }; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE } } finally { Pop-Location } }
    dart analyze --fatal-infos --fatal-warnings analysis_options.yaml apps/bistre_app tools/bistre_lints
    $bin = 'tools/bistre_lints/.dart_tool/bistre_lints.exe'; $stale = -not (Test-Path $bin); if (-not $stale) { $binTime = (Get-Item $bin).LastWriteTimeUtc; $stale = @(Get-ChildItem -Path tools/bistre_lints/bin,tools/bistre_lints/lib -Recurse -File -Filter *.dart; Get-Item tools/bistre_lints/pubspec.yaml,tools/bistre_lints/pubspec.lock) | Where-Object { $_.LastWriteTimeUtc -gt $binTime } | Select-Object -First 1 }; if ($stale) { New-Item -ItemType Directory -Force tools/bistre_lints/.dart_tool | Out-Null; dart compile exe tools/bistre_lints/bin/bistre_lints.dart -o $bin; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE } }; & $bin apps/bistre_app tools/bistre_lints

# Format all Rust and Dart sources in place.
fmt:
    cargo fmt --all
    dart format apps/bistre_app/lib apps/bistre_app/test tools/bistre_lints

# Verify Rust and Dart formatting without modifying files.
fmt-check:
    cargo fmt --all -- --check
    dart format --output=none --set-exit-if-changed apps/bistre_app/lib apps/bistre_app/test tools/bistre_lints

# Run fast Rust, Flutter, and tooling unit tests.
test: test-rust test-flutter test-tools

# Run fast Rust workspace tests (prefers cargo-nextest --profile fast, reuses bistre-core for FFI).
[unix]
test-rust:
    if command -v cargo-nextest >/dev/null 2>&1; then cargo nextest run --profile fast --workspace --exclude bistre-tool && cargo nextest run --profile fast --workspace --exclude bistre-tool --features bistre-ffi/in-process-engine -E 'package(bistre-ffi)'; else cargo test --workspace --exclude bistre-tool && cargo test -p bistre-ffi --features "in-process-engine,bistre-core/default"; fi

# Run fast Rust workspace tests (prefers cargo-nextest --profile fast, reuses bistre-core for FFI).
[windows]
test-rust:
    if (Get-Command cargo-nextest -ErrorAction SilentlyContinue) { cargo nextest run --profile fast --workspace --exclude bistre-tool; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }; cargo nextest run --profile fast --workspace --exclude bistre-tool --features bistre-ffi/in-process-engine -E 'package(bistre-ffi)' } else { cargo test --workspace --exclude bistre-tool; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }; cargo test -p bistre-ffi --features "in-process-engine,bistre-core/default" }

# Run Flutter unit and UI guard tests (excludes native FFI tests).
[unix]
[working-directory: 'apps/bistre_app']
test-flutter:
    flutter test --no-pub -j 4 --exclude-tags ffi

# Run Flutter unit and UI guard tests (excludes native FFI tests).
[windows]
[working-directory: 'apps/bistre_app']
test-flutter:
    flutter test --no-pub -j 4 --exclude-tags ffi

# Run developer tooling unit tests (bistre-tool + bistre_lints + Python CI/tool scripts).
[unix]
test-tools:
    cargo test -p bistre-tool
    if [ ! -f tools/bistre_lints/.dart_tool/package_config.json ] || [ tools/bistre_lints/pubspec.lock -nt tools/bistre_lints/.dart_tool/package_config.json ]; then (cd tools/bistre_lints && (dart pub get --enforce-lockfile --offline || dart pub get --enforce-lockfile)); fi
    cd tools/bistre_lints && dart test
    python3 -B -m unittest discover -s .github/scripts -p "test_*.py" -v
    python3 -B -m unittest discover -s tools -p "test_*.py" -v

# Run developer tooling unit tests (bistre-tool + bistre_lints + Python CI/tool scripts).
[windows]
test-tools:
    cargo test -p bistre-tool
    $pkg = 'tools/bistre_lints/.dart_tool/package_config.json'; if (-not (Test-Path $pkg) -or ((Test-Path 'tools/bistre_lints/pubspec.lock') -and ((Get-Item 'tools/bistre_lints/pubspec.lock').LastWriteTimeUtc -gt (Get-Item $pkg).LastWriteTimeUtc))) { Push-Location tools/bistre_lints; try { dart pub get --enforce-lockfile --offline; if ($LASTEXITCODE -ne 0) { dart pub get --enforce-lockfile }; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE } } finally { Pop-Location } }
    Push-Location tools/bistre_lints; try { dart test; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE } } finally { Pop-Location }
    $py = if (Get-Command python -ErrorAction SilentlyContinue) { 'python' } elseif (Get-Command python3 -ErrorAction SilentlyContinue) { 'python3' } else { 'py' }; & $py -B -m unittest discover -s .github/scripts -p "test_*.py" -v
    $py = if (Get-Command python -ErrorAction SilentlyContinue) { 'python' } elseif (Get-Command python3 -ErrorAction SilentlyContinue) { 'python3' } else { 'py' }; & $py -B -m unittest discover -s tools -p "test_*.py" -v

# Run Flutter UI gallery golden tests across all 4 parallel shards.
[unix]
[working-directory: 'apps/bistre_app']
test-goldens:
    BISTRE_CAPTURE_GALLERY=1 BISTRE_GOLDENS=compare flutter test --no-pub -P gallery -j 4

# Run Flutter UI gallery golden tests across all 4 parallel shards.
[windows]
[working-directory: 'apps/bistre_app']
test-goldens:
    $env:BISTRE_CAPTURE_GALLERY='1'; $env:BISTRE_GOLDENS='compare'; flutter test --no-pub -P gallery -j 4

# Capture via direct raw-RGBA ffmpeg pipe at balanced CRF 18 and audit 1080p60 H.264 MP4 walkthroughs
# and static hero PNGs under apps/bistre_app/build/demo_mp4/. Publish all 4 assembled assets
# to the orphan `assets` branch (`demos/bistre-demo-desktop.png`, `demos/bistre-demo-mobile.png`,
# `demos/bistre-demo-60fps.mp4`, and `demos/bistre-demo-mobile-60fps.mp4`) to keep `main` lightweight.
[unix]
demo-mp4 *flags:
    cd apps/bistre_app && BISTRE_CAPTURE_DEMO=1 flutter test --no-pub --timeout=none -P demo -j 2 test/demo_capture_desktop_test.dart test/demo_capture_mobile_test.dart
    python3 -B tools/assemble_demo_mp4.py {{ if flags == "" { "--all --audit-only" } else { flags } }}

# Capture via direct raw-RGBA ffmpeg pipe at balanced CRF 18 and audit 1080p60 H.264 MP4 walkthroughs and hero PNGs.
[windows]
demo-mp4 *flags:
    Set-Location apps/bistre_app; $env:BISTRE_CAPTURE_DEMO='1'; flutter test --no-pub --timeout=none -P demo -j 2 test/demo_capture_desktop_test.dart test/demo_capture_mobile_test.dart
    $py = if (Get-Command python -ErrorAction SilentlyContinue) { 'python' } elseif (Get-Command python3 -ErrorAction SilentlyContinue) { 'python3' } else { 'py' }; & $py -B tools/assemble_demo_mp4.py {{ if flags == "" { "--all --audit-only" } else { flags } }}

# Build shipping release-daemon and run desktop binary size and performance ratchets.
[unix]
perf *flags: tool-build
    bash .github/scripts/build-desktop-release.sh rust --platform linux --check-symbols
    bash .github/scripts/build-desktop-release.sh verify-elf
    ./target/release/bistre-tool size-check
    ./target/release/bistre-tool perf {{flags}}

# Build shipping release-daemon and run desktop binary size and performance ratchets.
[windows]
perf *flags: tool-build
    bash .github/scripts/build-desktop-release.sh rust --platform windows
    ./target/release/bistre-tool.exe size-check
    ./target/release/bistre-tool.exe perf {{flags}}

# Validate localization catalogs and generated assets.
alias i18n := i18n-check

# Validate localization catalogs and generated assets.
i18n-check: tool-build
    ./target/release/bistre-tool i18n-check

# Regenerate l10n_keys.g.dart and compact locale assets.
i18n-gen: tool-build
    ./target/release/bistre-tool i18n-gen

# Regenerate all platform brand icon assets from apps/bistre_app/assets/icons/bistre-icon.svg.
[unix]
sync-icons *flags:
    python3 -B tools/sync_brand_icons.py {{flags}}

# Regenerate all platform brand icon assets from apps/bistre_app/assets/icons/bistre-icon.svg.
[windows]
sync-icons *flags:
    $py = if (Get-Command python -ErrorAction SilentlyContinue) { 'python' } elseif (Get-Command python3 -ErrorAction SilentlyContinue) { 'python3' } else { 'py' }; & $py -B tools/sync_brand_icons.py {{flags}}

# Verify Android 15+ 16 KiB ELF PT_LOAD alignment on an APK, .so, or directory.
verify-16kb path: tool-build
    ./target/release/bistre-tool verify-elf "{{path}}"

# Print the current unified app version (Cargo.toml = pubspec.yaml).
version: tool-build
    ./target/release/bistre-tool version show

# Bump the unified app version (major, minor, patch, or explicit X.Y.Z[-pre]).
bump part: tool-build
    ./target/release/bistre-tool version bump "{{part}}"

# Configure git to use .githooks/.
[unix]
install-hooks:
    git config core.hooksPath .githooks
    chmod +x .githooks/pre-commit .githooks/pre-push
    @echo "Installed git hooks from .githooks/"

# Configure git to use .githooks/.
[windows]
install-hooks:
    git config core.hooksPath .githooks
    @echo "Installed git hooks from .githooks/"
