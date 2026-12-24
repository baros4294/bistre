# Contributing to Bistre

Bistre is an MIT open-source project built around strict layer boundaries, zero telemetry, and mechanical verification gates. All participants are expected to uphold our [`CODE_OF_CONDUCT.md`](CODE_OF_CONDUCT.md).

## Before Opening a PR
1. Read [`AGENTS.md`](AGENTS.md) and the relevant spec in `docs/specs/`.
2. For any architectural change, add a numbered ADR in `docs/adr/` with live-verified sources, rejected alternatives, and verification gates, and index it in `AGENTS.md`.
3. Update all affected documentation (`docs/specs/*`, `docs/DESIGN.md`, `docs/adr/*`, `README.md`, `SECURITY.md`, `AGENTS.md`) in the same PR as code changes, including [`docs/specs/00-architecture.md`](docs/specs/00-architecture.md#6-implementation-status) whenever a feature's status changes.
4. Run all local checks (formatting, `bistre_guard`, Rust Clippy + `cargo-deny`, i18n check + Rust parity, Flutter + Dart analysis with `bistre_lints`, and all tests):
   ```bash
   just check-all
   ```
   Batch your edits before compiling, use `just affected --run` while iterating, inspect exact post-format file SLOC with `just guard --sloc <paths...>`, keep `target/` within its 4 GiB budget with `just disk` / `just prune` (preserves debug, host-triple release, active `deps/`, and Android caches; never `cargo clean`), and install the pre-commit hook once with `just install-hooks`. Heavy recipes hold a single-run lock, so never start two verification runs at once.
5. Keep functions and files focused without arbitrary file-line splitting: `just guard` bans adding new Dart `part of` files, ratchets `FolioController` LOC and `EngineClient` method counts, and enforces full-stack dead-code hygiene (`just dead-code --strict` runs inside `just check-all` across Rust, Dart, and L10n). Narrow visibility (`pub(crate)`/private) by default and never suppress `dead_code` or `unused_*`.
6. Never discard errors: Rust `let _ =`, `_ = expr;`, storage/vault/policy `.ok()` / `if let Ok(..)` / `.unwrap_or*()`, and Dart empty `catch`/`on`/`.catchError` fail `just guard` and `bistre_forbid_empty_catch`. `clippy.toml` bans `Result::unwrap_or_default`, raw `Mutex::lock`, raw `reqwest` builders outside `http_clients.rs`, raw process spawning outside `process_util.rs`, `std::thread::sleep`, and unbounded channels. Propagate with `?`, or log through named helpers (`bistre-core` `events::{emit, emit_logged, note_write}`, `FolioController._noteNonFatal`).
7. Write the regression test first and see it fail. Never add test retries, Rust `#[ignore]`, unconditional Dart `skip:`, or vacuous self-equality assertions (`just guard` rejects all four). Rust wire tests use `crates/bistre-core/src/tests/test_support.rs` (`MockServer`) and Flutter behaviour tests use `apps/bistre_app/test/support/shell_harness.dart` (`ShellHarness.pump` over `RecordingStubGateway`).
8. Never introduce Material/Cupertino UI libraries, third-party state frameworks, direct `dart:io` `Process`/`HttpClient`, hardcoded UI strings, bare `GestureDetector` taps (enforced by `bistre_forbid_bare_tap_gesture`), implicit layout animations or `Timer.periodic` animations in `lib/design/`, raw colors outside `bistre_theme.dart`, unconfigured typography / raw `fontSize` literals / raw `Text` in `lib/features/` (enforced by `bistre_forbid_unconfigured_typography`), physical left/right geometry, floating-point currency math, or FFI/SQLite layer violations (enforced by `bistre_lints`, `bistre_guard`, and `cargo deny`).
9. Keep documentation concise, accurate, and free of stale paths or contradictions; `just guard` checks doc path integrity and bounded sizes for `AGENTS.md` (<= 70 lines), and `just verify-plan` validates Markdown plan/architecture documents against existing repository paths and `justfile` recipes.
10. `just lint-rust` runs `cargo clippy` across both default workspace features and `-p bistre-ffi --features in-process-engine` under a monotonic per-crate complexity baseline (`.guard/policy.lock.json`), plus `bistre_guard ffi-isolation` verifying desktop `bistre-ffi` stays IPC-only: all non-complexity warnings fail hard, any complexity warning in a newly added or modified function fails hard, and no crate may exceed its baseline (`0` in `bistre-protocol`, `bistre-crypto`, `bistre-daemon`, `bistre-ffi`, `bistre-lint-ast`).

## Known Pitfalls
Each one cost a session time before it was written here. Add the next one you find in the same change.
- Rust `clippy.toml` threshold keys for `nursery`/`restriction` lints (such as `cognitive-complexity-threshold`) do nothing until the matching lint (`cognitive_complexity`) is enabled in `[workspace.lints.clippy]`.
- Early `#[cfg(test)] mod tests;` declarations near the top of a `.rs` file are module declarations, not inline test blocks; scanners must slice production code at inline `#[cfg(test)] mod <name> {` rather than the first `#[cfg(test)]` substring.
- `bistre_version.dart` (`just bump <version>`) updates `Cargo.toml`, `Cargo.lock`, `apps/bistre_app/pubspec.yaml`, `packaging/windows/bistre.iss`, `packaging/linux/dev.bistre.bistre_app.metainfo.xml`, and `README.md` version references (badge, download/checksum links, and platform policy prose) together; update `CHANGELOG.md` explicitly in the release commit.
- Windows: `File::sync_all()` calls `FlushFileBuffers`, which fails with `ERROR_ACCESS_DENIED` on a read-only handle; open the file with write access (or use the write handle before closing) whenever calling `sync_all()`.
- Windows: run Cargo builds and tests, and `flutter test` or `flutter build` (their build hook compiles the Rust library), from PowerShell or `cmd`, never Git Bash. Git Bash puts GNU coreutils `link` ahead of MSVC `link.exe` on `PATH`, so every Rust link step fails with `link: missing operand` and `link.exe returned an unexpected error`, which looks like a broken Visual Studio install; under Flutter it shows only as `Building native assets failed`. `cargo check` and `cargo clippy` pass there only until a crate needs a proc macro or build script built (`flutter_rust_bridge_macros` in `bistre-ffi`), so use PowerShell for every Cargo command.
- Linux gallery goldens: `Flutter Tests & Goldens (Linux)` in `.github/workflows/ci.yml` compares all `<= 40` pairwise scenes byte-for-byte (`BISTRE_GOLDENS=compare`) against committed baselines in `apps/bistre_app/test/goldens/linux/` (`1:1` bijection) and uploads `ui-gallery-linux` on failure or manual dispatch. Because Windows and Linux Skia/FreeType font rasterization differs subtly, refresh Linux baselines after intended UI changes either via `.github/workflows/sync-goldens.yml` (`gh workflow run sync-goldens.yml --ref main` for post-failure recovery after automated `GITHUB_TOKEN` merges, which suppress `push` triggers, or a human push to `main` with `Sync-Goldens: true` pushes `chore/sync-linux-goldens-<short-sha>`, opens a pull request against `main`, and dispatches `ci.yml`; `gh workflow run sync-goldens.yml --ref <branch>` on a feature branch fast-forward pushes directly to `<branch>` and dispatches `ci.yml`) or locally via `just sync-goldens [run_id]`.
- Windows without Visual Studio (portable MSVC only): `flutter build windows` cannot find a toolchain, so compile a changed runner file directly from `apps/bistre_app/windows`: `cl.exe /nologo /c /std:c++17 /EHsc /W4 /WX /DUNICODE /D_UNICODE /DNOMINMAX /I runner /I . /I flutter\ephemeral /I flutter\ephemeral\cpp_client_wrapper\include runner\<file>.cpp`; CI links it.
- PowerShell 7 `Start-Process -Wait` waits for the process and every descendant, so it never returns on a silent `setup.exe`, which opens Bistre when it finishes. Wait on the process alone with `-PassThru` and `WaitForExit(<ms>)`, reading `$p.Handle` first so `ExitCode` is set.
- Linux release container: git refuses a checkout or SDK owned by another user (`detected dubious ownership`); `release.yml` marks both safe.
- Linux packages: the `.deb` and `.rpm` must list every library Flutter opens at start; a missing one aborts the app before its first frame (`libEGL.so.1`).
- Flutter tests: a mocked method channel must reply or throw (`MissingPluginException`); a handler that returns nothing leaves the test waiting until it times out. A test that shows an error notice pumps 9 s at its end so the notice's timer does not outlive the test.
- Case-only renames on Windows: use `git mv -f`; a `git reset` drops staged case renames.
- Android platform channels return unmodifiable `ByteData` views (`_wrapUnmodifiableByteData`), so `ReadBuffer.getUint8List` yields an unmodifiable `Uint8List`; mutating it in place (for example `fillRange`) throws `UnsupportedError` only on Android. Wipe mutable buffers through `wipeVaultKeyBytes`, and zero sensitive `ByteArray` copies on the Kotlin side right after `MethodChannel.Result.success`.
- Android `rustls-platform-verifier` aborts on the first HTTPS request unless `org.rustls:rustls-platform-verifier` is on the Gradle classpath (matching `rustls-platform-verifier-android` in `Cargo.lock`) and `MainActivity` calls `nativeInitTlsVerifier(applicationContext)` before network I/O.
- Android adaptive launcher icons (`mipmap-anydpi-v26/ic_launcher.xml`) composite transparent `<background>` drawables over solid black; always use an opaque background color (`@color/ic_launcher_background`).
- Windows long paths after Android builds: Gradle's `.transforms` paths under `apps/bistre_app/build/` exceed 260 characters, so `git clean -fdXq` on `build/` fails unless `core.longPaths` is enabled; `just ui-gallery` clears `build/ui_gallery` directly via `bistre_guard clean-gallery`, and removing the `build/` directory uses `cmd /c "rmdir /s /q \\?\<abs-path>"`.
- Code behind `#[cfg(target_os = "linux")]` or `"android"` in pure-Rust crates (`bistre-protocol`, `bistre-crypto`, `bistre-ipc-client`, `bistre-lint-ast`) can be checked locally on Windows via `just check-cross-targets`; crates with native C builds (`ring`, `libsqlite3-sys`) still check in CI unless cross-CC/NDK toolchains are configured. Start a release dry run (`gh workflow run release.yml --ref <branch>`) as soon as Linux-only packaging code changes.
- Windows Store MSIX binaries under `WindowsApps` (both `Microsoft\WindowsApps` `AppExecAlias` shims and their `Program Files\WindowsApps` targets, such as Store-installed `pwsh.exe`) join a caller's Win32 `KillOnCloseJob` themselves, but their grandchildren launch through Desktop Bridge outside that job and outlive `TerminateJobObject`. `is_windows_app_exec_alias` rejects any path with a `WindowsApps` segment so `preferred_shell()` selects only containable non-MSIX `pwsh.exe`, then Windows PowerShell 5.1 (`powershell.exe`), then `cmd.exe`.
- Windows Flutter/Dart CLI under sandboxed shells: when `WindowsApps\pwsh.exe` is on `PATH`, `flutter.bat` invokes it via `shared.bat` and fails with `Access is denied` / `Unable to determine engine version`. Stripping `WindowsApps` entries from `PATH` lets `flutter.bat` use `WindowsPowerShell\v1.0\powershell.exe` cleanly.
- `crates/bistre-ffi/rust-toolchain.toml` must stay in sync with root `rust-toolchain.toml` (`bistre_guard` enforces equality): `native_toolchain_rust 1.1.1` hardcodes `path.join(crateDirectory.path, 'rust-toolchain.toml')` and does not walk up to the workspace root, so deleting it breaks every `flutter test` / `flutter build` native-assets hook.
- Never cast `rusqlite::ErrorCode` to `i32` (`ErrorCode::DiskFull as i32` evaluates to `11`, which is `SQLITE_CORRUPT`, not `SQLITE_FULL = 13`); use `rusqlite::ffi::SQLITE_*` constants (`just guard` blocks `ErrorCode::.* as i32` and `ffi::Error::new(.*ErrorCode::`).
- Windows MSVC linker `/DEPENDENTLOADFLAG`: `/DEPENDENTLOADFLAG:0x800` (`LOAD_LIBRARY_SEARCH_SYSTEM32`) excludes the application directory and causes `bistre_app.exe` to exit immediately with `0xC0000135` (`STATUS_DLL_NOT_FOUND` for side-by-side `flutter_windows.dll`). Always use `/DEPENDENTLOADFLAG:0x0A00` (`LOAD_LIBRARY_SEARCH_APPLICATION_DIR | LOAD_LIBRARY_SEARCH_SYSTEM32`) paired with `SetDefaultDllDirectories(LOAD_LIBRARY_SEARCH_DEFAULT_DIRS)` (`A-105`).

## Translating Bistre in One Pass (Human or AI Agent)
1. Copy `l10n/catalog/en.bistre-l10n.json` to `l10n/catalog/<bcp47>.bistre-l10n.json`.
2. Update `"locale"` and `"direction"` (`"ltr"` or `"rtl"`).
3. Translate every `entries.<key>.message` using the per-key `context`, `tone`, `max_chars`, and `placeholders` metadata.
4. Validate and regenerate typed Dart keys and bundled locale assets:
   ```bash
   just i18n-gen
   just i18n-check
   ```
5. Verify tests pass: `cd apps/bistre_app && flutter test`.

## Android Dependency Checksums
Gradle checks every downloaded Android dependency against `apps/bistre_app/android/gradle/verification-metadata.xml` (sha256), so a changed or swapped artifact fails the build. After changing an Android dependency, plugin, or the Flutter or Gradle version (Dependabot does not update Gradle; these changes are made by hand), refresh the file from `apps/bistre_app/android`:

```
flutter build apk --config-only --release --target-platform android-arm64
./gradlew --write-verification-metadata sha256 assembleRelease -Ptarget-platform=android-arm64
```

Keep it LF and review the diff. AGP's `aapt2` jar differs per OS: a refresh on Windows writes only the `-windows.jar` entry, so keep or update the `-linux.jar` entry CI needs (checked against Google Maven's published `.sha256`).

## Releases
The app version lives in `Cargo.toml` (`[workspace.package] version`, reported as `CORE_VERSION`) and `apps/bistre_app/pubspec.yaml` (`X.Y.Z+build`, the Windows resource and Android `versionCode`); `just guard` keeps them equal and `just version` prints it. When preparing a release, run `just bump X.Y.Z` (or `just bump patch|minor|major`), update `CHANGELOG.md`, and merge into `main`. Once CI passes on `main` for a raised version, `.github/workflows/release-tag.yml` tags `v<version>` and triggers `.github/workflows/release.yml`, which refuses any tag differing from the built version (Spec 10).

## CI at a Glance
Pull requests run the fast Linux tier of `.github/workflows/ci.yml`: `Plan Affected Jobs` (`ci_planner.py`), `Guard & Static Analysis` (`actionlint`, `zizmor`, native multi-threaded Rust `bistre-guard` + formatting, Dart analysis `--fatal-infos --fatal-warnings`, `dead-code --strict`, `test-tools`), `Packaging Validation` (`appstreamcli validate` + Inno Setup check when packaging files change), Linux `Rust Core & FFI` (workspace + FFI Clippy, `ffi-isolation`, `cargo-deny`, `nextest`, and live FFI round-trip without Callgrind or cgroup stress), `Flutter Tests & Goldens (Linux)` (4 parallel shards enforcing `<= 10.0 s` per suite plus 40-PNG `BISTRE_GOLDENS=compare` using the cached Flutter SDK), and path-filtered platform builds (`Rust Core & FFI (windows-2025)`, `Desktop Release & Perf`, and `Android arm64 & 16 KiB Check`) only when a PR directly edits matching platform paths, platform `cfg(...)` files, FFI/ABI boundaries, or `Cargo.toml`/`Cargo.lock`/`rust-toolchain.toml`. `push` to `main`, `merge_group`, `workflow_dispatch`, and nightly `schedule` runs execute the full tier: `Rust Callgrind & Stress (Linux)` (Callgrind `Ir` + bounded-memory cgroup v2/prlimit stress), Windows Rust, Linux and Windows `Desktop Release & Perf` (LTO release cold-start/RSS and `--profile` app-owned memory + streaming probes), `Android arm64 & 16 KiB Check`, and `Cache Hygiene` (7.5 GiB cap retaining Flutter SDK caches). Branch ruleset `#27896124` (`General`, targeting `~DEFAULT_BRANCH`) requires strict up-to-date `ci-gate` checks before merging into `main`, and `.github/workflows/stitch-automerge.yml` additionally gates verified same-repo Stitch merges on `ci.yml`, `codeql.yml`, diff-scoped `mutants.yml`, and strict base freshness (`mergeable == true`, `mergeable_state == "clean"`, `behind_by == 0`), merging at most one PR or refreshing at most one stale candidate via `STITCH_AUTOMERGE_TOKEN` per sweep and coalescing post-merge `ci.yml` dispatches on `main`. Local Windows recipes use PowerShell 7 (`pwsh`); `just check-fast` and `just check-all` run the deterministic verification gates locally.

### Local Mutation Testing
Pull requests touching any security-critical target listed in `.github/mutants-targets.txt` (shared across PR diff filtering and sharded nightly runs) run `.github/workflows/mutants.yml` (with `cargo-mutants-windows` running on Windows `pipe_identity.rs` / `*_win32.rs` diffs). To reproduce the same diff-scoped mutation run locally (pass only the `-p <crate>` flags touched by your branch):

```bash
mapfile -t targets < <(grep -Ev '^\s*(#|$)' .github/mutants-targets.txt)
git diff origin/main...HEAD -- "${targets[@]}" > /tmp/mutants.diff

PROPTEST_CASES=32 cargo mutants --in-diff /tmp/mutants.diff \
  --copy-target=true -j 2 --cargo-arg=--locked \
  --test-tool nextest --timeout 90 \
  -p bistre-storage \
  -- --profile ci --fail-fast
```
