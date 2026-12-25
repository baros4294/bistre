# CI, Quality Gates, and Release

Bistre enforces static guards, lints, dependency audits, and cross-platform tests through `justfile`, `tools/bistre-tool`, `tools/bistre_lints`, and GitHub Actions workflows under `.github/workflows/`.

## Local Verification Commands

- **Rust formatting and lints**:
  - `cargo fmt --all -- --check`
  - `cargo clippy --locked --workspace --all-targets -- -D warnings`
  - `cargo clippy --locked -p bistre-ffi --features in-process-engine --all-targets -- -D warnings`
  - `cargo deny --locked check`
- **Repository guards and FFI isolation**:
  - `cargo build --locked --release -p bistre-tool`
  - `./target/release/bistre-tool check --with-fmt`
  - `./target/release/bistre-tool ffi-isolation`
  - `just guard`, `just i18n-check`, `just dead-code --strict`
- **Rust tests**:
  - `cargo test --locked -p bistre-protocol -p bistre-crypto -p bistre-storage -p bistre-ipc-client -p bistre-daemon -p bistre-ffi`
  - `cargo test --locked -p bistre-ffi --features in-process-engine`
  - `cargo test --locked -p bistre-core --lib`
  - `cargo nextest run -p <crate> <name>` (for targeted iteration)
- **Flutter analysis and tests**:
  - `dart analyze --fatal-infos --fatal-warnings apps/bistre_app tools/bistre_lints`
  - `cd apps/bistre_app && BISTRE_EXCLUDE_FFI=1 BISTRE_SKIP_NATIVE_HOOK=1 flutter test --no-pub --exclude-tags ffi test/shards/`
  - `just ui-gallery` / `just test-goldens` for visual and golden PNG checks
- **Combined gates**: `just check-fast` (iteration), `just check-all` (parallel fast gate with `PROPTEST_CASES=8`), `just check-full`.

## CI Tiers

`.github/scripts/ci_planner.py` scopes CI work by changed paths:

1. **Pull requests (fast Linux gates)**: `guard-and-lint`, `guard-dart`, `dart-lint`, `workflow-security`, `rust-lint` + doctests, 4-shard `rust-test` (`--profile ci-fast`, `PROPTEST_CASES=8`), 2-shard `flutter-test`, `flutter-goldens`, and `ffi-roundtrip` when FFI/bridge files change.
2. **Push to `main`**: Plans from `before..sha` and adds 4-shard Windows `rust-test`, Windows `rust-lint`, and `packaging-validate` (including AppStream metainfo validation via `appstreamcli validate --no-net packaging/linux/dev.bistre.bistre_app.metainfo.xml`).
3. **Nightly schedule, `merge_group`, and `main` `workflow_dispatch`**: Full matrices (`--profile ci`, `flutter-desktop`, `android-apk-verify`, `android-emulator-perf`, `rust-bench-stress`) gated under `ci-gate`.
4. **Automation**: `sync-goldens.yml` refreshes golden PNGs; `stitch-automerge.yml` merges disjoint up-to-date PRs.

## Codegen, Policy, and Release Packaging

- **FRB codegen**: Run `just codegen-frb` after modifying `crates/bistre-ffi` public APIs so `apps/bistre_app/lib/bridge/frb_generated*.dart` stays in sync.
- **Policy and mutation manifest**: `python3 .github/scripts/mutants_manifest.py validate`, `just policy-rehash`, `just policy-verify`.
- **Versioning**: Workspace version (`Cargo.toml`) and Flutter version (`apps/bistre_app/pubspec.yaml`, currently `2.8.0+32`) stay synchronized and are only bumped on explicit release steps.
- **OTA and distribution**: Desktop and direct Android builds verify signed OTA manifests with `minisign-verify` before staging updates; store flavors disable self-update. Linux packaging ships desktop/AppStream metadata under `packaging/linux/`.
