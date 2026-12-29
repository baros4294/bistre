set shell := ["bash", "-euo", "pipefail", "-c"]

# List available recipes.
default:
    @just --list

# Build the consolidated bistre-tool binary (release).
tool-build:
    cargo build --release -p bistre-tool

# Fast local check: bistre-tool checks + Rust/Dart formatting.
check: tool-build
    ./target/release/bistre-tool check --with-fmt
    dart format --output=none --set-exit-if-changed apps/bistre_app/lib apps/bistre_app/test tools/bistre_lints

# Full local verification: check + lint + fast tests.
check-all: check lint test

# Complete pre-merge verification including Flutter gallery goldens.
check-full: check-all test-goldens

# Lint both Rust and Dart workspaces.
lint: lint-rust lint-dart

# Lint Rust crates (clippy + desktop FFI isolation).
lint-rust: tool-build
    cargo clippy --workspace --all-targets -- -D warnings
    cargo clippy -p bistre-ffi --all-targets --features in-process-engine -- -D warnings
    ./target/release/bistre-tool ffi-isolation

# Lint Dart/Flutter app and custom lints package.
lint-dart:
    dart analyze --fatal-infos --fatal-warnings apps/bistre_app tools/bistre_lints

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

# Run fast Rust workspace tests (excludes heavy-tests benchmarks).
test-rust:
    cargo test --workspace --exclude bistre-tool

# Generate deterministic Flutter test shard files under apps/bistre_app/test/shards/.
generate-flutter-shards: tool-build
    ./target/release/bistre-tool generate-flutter-shards

# Run Flutter unit and widget test shards (excludes native FFI tests).
test-flutter: generate-flutter-shards
    cd apps/bistre_app && flutter test --no-pub --exclude-tags ffi test/shards/

# Run developer tooling unit tests (bistre-tool + bistre_lints + Python CI/tool scripts).
test-tools:
    cargo test -p bistre-tool
    dart test tools/bistre_lints
    python3 -B -m unittest discover -s .github/scripts -p "test_*.py" -v
    python3 -B -m unittest discover -s tools -p "test_*.py" -v

# Run Flutter UI gallery golden tests.
test-goldens:
    cd apps/bistre_app && BISTRE_CAPTURE_GALLERY=1 BISTRE_GOLDENS=compare flutter test --no-pub -P gallery test/gallery_test.dart

# Capture, encode at CRF 1, and audit 1080p60 H.264 MP4 walkthroughs and static hero PNGs
# under apps/bistre_app/build/demo_mp4/. Publish all 4 assembled assets to the orphan `assets`
# branch (`demos/bistre-demo-desktop.png`, `demos/bistre-demo-mobile.png`,
# `demos/bistre-demo-60fps.mp4`, and `demos/bistre-demo-mobile-60fps.mp4`) to keep `main` lightweight.
demo-mp4 *flags:
    cd apps/bistre_app && BISTRE_CAPTURE_DEMO=1 flutter test --no-pub --timeout=none test/demo_capture.dart
    python3 tools/assemble_demo_mp4.py {{ if flags == "" { "--all" } else { flags } }}

# Run desktop binary size and performance ratchets through bistre-tool.
perf *flags: tool-build
    ./target/release/bistre-tool size-check
    ./target/release/bistre-tool perf {{flags}}

# Run the 3-scenario deterministic UI frame-jank trace (widget test).
perf-ui:
    cd apps/bistre_app && flutter test --no-pub -P perf test/perf/ui_frame_jank_trace_test.dart

# Validate localization catalogs and generated assets.
i18n: i18n-check

# Validate localization catalogs and generated assets.
i18n-check: tool-build
    ./target/release/bistre-tool i18n-check

# Regenerate l10n_keys.g.dart and compact locale assets.
i18n-gen: tool-build
    ./target/release/bistre-tool i18n-gen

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
install-hooks:
    git config core.hooksPath .githooks
    chmod +x .githooks/pre-commit .githooks/pre-push
    @echo "Installed git hooks from .githooks/"
