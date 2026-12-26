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
  - `./target/release/bistre-tool check --with-fmt` (validates Rust AST/text hygiene including em dashes, banned vague phrasing, and credentials, version sync, `analysis_options.yaml` excludes, i18n, Flutter test shard registration, dead `AppSettings` fields, `AGENTS.md` size/line budget, `workflow-doc-sync`, and doc links/`just` recipes/repo paths/retired-identifier bans across `AGENTS.md`, `SOUL.md`, `README.md`, `CONTRIBUTING.md`, `SECURITY.md`, `THIRD_PARTY_NOTICES.md`, `docs/*.md`, and `.agents/skills/*/SKILL.md`)
  - `./target/release/bistre-tool ffi-isolation`
  - `just check`, `just i18n-check`, `just lint-rust`
- **Rust tests**:
  - `cargo test --locked -p bistre-protocol -p bistre-crypto -p bistre-storage -p bistre-ipc-client -p bistre-daemon -p bistre-ffi`
  - `cargo test --locked -p bistre-ffi --features in-process-engine`
  - `cargo test --locked -p bistre-core --lib`
  - `cargo nextest run -p <crate> <name>` (for targeted iteration)
- **Flutter analysis and tests**:
  - `dart analyze --fatal-infos --fatal-warnings apps/bistre_app tools/bistre_lints`
  - `cd apps/bistre_app && BISTRE_EXCLUDE_FFI=1 BISTRE_SKIP_NATIVE_HOOK=1 flutter test --no-pub --exclude-tags ffi test/shards/`
  - `just test-goldens` for visual and golden PNG checks (every UI/UX PR must attach actual screenshots and updated Linux gallery goldens via `just test-goldens` / `sync-goldens.yml`)
- **Combined gates**: `just check` (fast formatting + `bistre-tool` check), `just check-all` (`check` + `lint` + `test`), `just check-full` (`check-all` + `test-goldens`).
- **Doc and guard balance**: Docs (`SOUL.md`, `AGENTS.md`, `docs/*.md`, `.agents/skills/*`) explain the architecture, invariants, and why they exist so contributors do not play whack-a-mole against opaque failures. Guards (`tools/bistre-tool`, `tools/bistre_lints`, `.github/scripts/`) enforce high-signal, non-noisy invariants with actionable error messages pointing back to the owning doc or rule rather than brittle one-off regex checks.

## CI Tiers

`.github/scripts/ci_planner.py` scopes CI work by changed paths:

1. **Pull requests (fast Linux gates)**: `guard-and-lint`, `dart-lint`, `workflow-security`, `rust-lint` + doctests, 2-shard `rust-test` (`--profile ci-fast`, `PROPTEST_CASES=8`, plus a `heavy-tests` `--no-run` compile gate for `bistre-core` and `bistre-storage`), 2-shard `flutter-test`, `flutter-goldens`, `ffi-roundtrip` when FFI/bridge files change, `android-apk-verify` when `apps/bistre_app/android/`, `.github/scripts/gradle-maven-mirror.init.gradle.kts`, or `.github/workflows/ci.yml` files change, `android-emulator-perf` in PR regression ratchet mode (`ceil(main_best * 1.05)` capped at `1250 ms`, median of 5 cold starts after ART `speed-profile` compilation, plus optional `<= 150 ms` delta above bare `ColoredBox` floor) when `android/**`, `apps/bistre_app/android/**`, `crates/bistre-ffi/**`, `apps/bistre_app/lib/**`, `Cargo.lock`, or shared engine crates feeding into `bistre-ffi` change, and `rust-bench-stress` (Linux Callgrind Ir +3% cap with cached `mold`/`valgrind` `.deb`s and `rust-callgrind-v1-ubuntu-24.04`) when `crates/bistre-core/`, `crates/bistre-storage/`, `crates/bistre-protocol/`, or `.guard/callgrind_baseline.json` changes.
2. **Push to `main`**: Plans from `before..sha` and adds 4-shard Windows `rust-test`, Windows `rust-lint` (Windows-specific Clippy targets only; OS-agnostic `cargo fmt`, `cargo deny`, crate-boundary, and `ffi-isolation` checks run once on `ubuntu-24.04`), `android-emulator-perf` in headless x86_64 SwiftShader CI gate mode (`cold_start_hard_fail_ms = 1250`, median of 5 cold starts) when Android-impacting paths change, and `packaging-validate` (including AppStream metainfo validation via `appstreamcli validate --no-net packaging/linux/dev.bistre.bistre_app.metainfo.xml`).
3. **Nightly schedule, `merge_group`, and `main` `workflow_dispatch`**: Full matrices (`--profile ci`, `flutter-desktop` with `rust-desktop-release-v1-*` dependency caching, parallel Rust/Flutter release builds staging sibling `bistre-daemon` into Linux and Windows release and profile bundles, and hard-fail `bistre-tool perf` chat-ready and private/RSS memory gates, `android-apk-verify` with cached `bistre-tool` and `-x compileFlutterBuildDebug -x copyFlutterAssetsDebug` for Kotlin JVM unit tests, `android-emulator-perf` overlapping `--prepare-only` image/AVD setup with APK compilation before ART `speed-profile` compilation and 5-run cold-start/PSS measurement, and `rust-bench-stress` running both Callgrind Ir and bounded-memory cgroup stress while refreshing `rust-callgrind-v1-ubuntu-24.04`) gated under `ci-gate`.
   - **Android cold-start gates (headless SwiftShader CI vs `arm64-v8a` hardware targets)**: On headless x86_64 SwiftShader CI (`main` and scheduled/`merge_group`/manual `main` runs), `android-emulator-perf` enforces a `<= 1250 ms` SwiftShader ceiling (`cold_start_hard_fail_ms = 1250`, median of 5 cold starts after ART `speed-profile` compilation) and refreshes the cached `main_best` baseline for path-filtered PR regression ratchets (`ceil(main_best * 1.05)` capped at `1250 ms`, plus `<= 150 ms` above bare `ColoredBox` floor when measured), allowing `v3.0.0` to ship on green `main` CI at `2026-12-27T04:24:55Z` while guarding against real regressions. Physical/GPU-backed `arm64-v8a` hardware targets remain `<= 900 ms` hard target and `350 ms` stretch target. Every `android-emulator-perf` run captures the Impeller Run 1 (post-`pm clear`) vs Run 2 (retained `code_cache`) cold-start and logcat comparison alongside the phase-timestamp bottleneck breakdown (`process_start -> ffi_dlopen -> dart_isolate_ready -> first_frame`, including per-phase deltas in ms) in stdout, the GitHub Actions step summary, and the `android-perf.json` artifact.
4. **Release pipeline (`release.yml`)**: `v3.0.0` release promotion ships on green `main` CI (including the headless x86_64 SwiftShader `<= 1250 ms` cold-start gate, `cold_start_hard_fail_ms = 1250`; physical/GPU-backed `arm64-v8a` hardware targets remain `<= 900 ms` hard / `350 ms` stretch) at `2026-12-27T04:24:55Z`. Stage 1 runs `build-release-tools` (`ota_manifest` + `bistre-tool` artifact) in parallel with `build-desktop-and-attest` (Flutter SDK caching, Windows `rust-desktop-release-v1-windows-2025` / Linux `release-linux-glibc231-v1` dependency caches, and parallel Rust/Flutter release builds) and `build-android` (Flutter SDK + `bistre-tool` cache). Downstream `sign-android` and `prepare-ota-manifest` reuse the Stage 1 `release-tools-linux-x64` artifact without reinstalling Rust or recompiling tools.
5. **Automation**: `sync-goldens.yml` refreshes golden PNGs; `automerge.yml` serializes verified allowlisted bot PR squash-merges on `main` (`concurrency.group: automerge-main`, `cancel-in-progress: false`) after `ci-gate` passes, retries transient `Base branch was modified` merge errors up to 3 times, prefers `secrets.STITCH_AUTOMERGE_TOKEN` (whose merge triggers `push` to `main` directly), and falls back to `github.token` with an explicit `ci.yml` dispatch on `main` when unset.

## FFI Bridge, Versioning, and Release Packaging

- **Direct `dart:ffi` bridge**: `crates/bistre-ffi/src/c_abi.rs` exports the C ABI consumed by `apps/bistre_app/lib/bridge/`; keep both sides in sync when changing FFI signatures and verify with `ffi-roundtrip` in CI.
- **Versioning**: Workspace version (`Cargo.toml`) and Flutter version (`apps/bistre_app/pubspec.yaml`, currently `2.8.0+32`) stay synchronized via `bistre-tool check` and are managed with `just version` / `just bump <part>` on explicit release steps.
- **OTA and distribution**: Desktop and direct Android builds verify signed OTA manifests with `minisign-verify` before staging updates; store flavors disable self-update. Linux packaging ships desktop/AppStream metadata under `packaging/linux/`.
