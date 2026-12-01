# Contributing to Bistre

Bistre is an MIT open-source project built around strict layer boundaries, zero telemetry, and mechanical verification gates. All participants are expected to uphold our [`CODE_OF_CONDUCT.md`](CODE_OF_CONDUCT.md).

## Before Opening a PR
1. Read [`AGENTS.md`](AGENTS.md) and the relevant spec in `docs/specs/`.
2. For any architectural change, add a numbered ADR in `docs/adr/` with live-verified sources, rejected alternatives, and verification gates, and index it in `AGENTS.md`.
3. Update all affected documentation (`docs/specs/*`, `docs/design/design.md`, `docs/adr/*`, `README.md`, `SECURITY.md`, `AGENTS.md`) in the same PR as code changes, including [`docs/specs/00-architecture.md`](docs/specs/00-architecture.md#6-implementation-status) whenever a feature's status changes.
4. Run all local checks (formatting, `bistre_guard`, Rust Clippy + `cargo-deny`, i18n check + Rust parity, Flutter + Dart analysis with `bistre_lints`, and all tests):
   ```bash
   just check-all
   ```
   Batch your edits before compiling, use `just affected --run` while iterating, keep `target/` within its 4 GiB budget with `just disk` / `just prune` (keeps the debug and Android caches, deletes release outputs and other targets; never `cargo clean`), and install the pre-commit hook once with `just install-hooks`. Heavy recipes hold a single-run lock, so never start two verification runs at once.
5. Keep every non-generated code file (`.rs`, `.dart`, `.kt`, `.cpp`, `.h`, scripts, and build or CI config) ≤ 1,000 lines (`just guard`, no allowlist); split by responsibility as described in [`docs/specs/00-architecture.md`](docs/specs/00-architecture.md#5-source-module-layout--1000-lines-per-file). Keep code minimal and dead-code-free: narrow visibility (`pub(crate)`/private) by default, never suppress `dead_code` or `unused_*`, and run `just dead-code` to catch unused public Rust items and unused `L10nKey` entries (`just i18n-check` also rejects orphaned `diag.*` keys).
6. Never discard errors: Rust `let _ =`, `_ = expr;`, Dart empty `catch`, broad empty `on Object/Exception/Error/dynamic`, uncommented narrow `on Type {}`, empty `.catchError((...) {})`, and storage/vault/policy results dropped with `.ok()` or `if let Ok(..)` outside tests fail `just guard` and `bistre_forbid_empty_catch`. `clippy.toml` bans `Result::unwrap_or_default`, raw `Mutex::lock` (use `bistre_protocol::lock_or_recover`), `reqwest` client builders/`Client::new`/`get` outside `crates/bistre-core/src/http_clients.rs`, `std::process::Command` and `tokio::process::Command` spawn/output/status outside `process_util.rs`, `std::thread::sleep`, and unbounded channels. Every remaining exception carries `#[expect(clippy::disallowed_methods, reason = "...")]`. Propagate with `?`, or log through the named helpers (`bistre-core` `events::{emit, emit_logged, note_write}`, `FolioController._noteNonFatal`).
7. Write the regression test first and see it fail. Never add test retries, Rust `#[ignore]`, unconditional Dart `skip:`, or vacuous self-equality assertions (`just guard` rejects all four). Rust wire tests use `crates/bistre-core/src/test_support.rs` (`MockServer` scripted loopback provider that records every request, plus SSE fixtures in `crates/bistre-core/fixtures/sse/<dialect>/`) and a paused Tokio clock instead of wall-clock asserts. Flutter behaviour tests use `apps/bistre_app/test/support/shell_harness.dart` (`ShellHarness.pump` at phone/desktop, 200% text and RTL over `FakeEngineGateway`, whose `gate`/`release` hold engine calls in flight and `emit` pushes engine events) with an injected `clock`.
8. Never introduce Material/Cupertino UI libraries, third-party state frameworks, direct `dart:io` `Process`/`HttpClient`, hardcoded UI strings, implicit layout animations or `Timer.periodic` animations in `lib/design/`, raw `Color`/`HSLColor`/`HSVColor` literals outside `bistre_theme.dart`, physical left/right geometry (`EdgeInsets`, `Alignment`, `Positioned`, `Border`, `BorderRadius`, `TextAlign`), floating-point currency math, `openssl-sys`/`native-tls`, or FFI/SQLite layer violations (enforced by 6 `bistre_lints` rules, `bistre_guard`, and `cargo deny`).
9. Write docs, comments, and PR text by `AGENTS.md` section 4. `just guard` rejects em dashes, filler words, and emoji in every text file, and in Markdown bold, italics, horizontal rules, plain numbers in backticks, rule words in capitals, exclamation marks, and ellipses.

## Known Pitfalls
Each one cost a session time before it was written here. Add the next one you find in the same change.
- Rust `clippy.toml` threshold keys for `nursery`/`restriction` lints (such as `cognitive-complexity-threshold`) do nothing until the matching lint (`cognitive_complexity`) is enabled in `[workspace.lints.clippy]`.
- Early `#[cfg(test)] mod tests;` declarations near the top of a `.rs` file are module declarations, not inline test blocks; scanners must slice production code at inline `#[cfg(test)] mod <name> {` rather than the first `#[cfg(test)]` substring.
- `bistre_version.dart` updates `README.md` download links alongside `Cargo.toml`, `Cargo.lock`, and `apps/bistre_app/pubspec.yaml`; `.github/workflows/version-bump.yml` must stage all four files.
- Windows: `File::sync_all()` calls `FlushFileBuffers`, which fails with `ERROR_ACCESS_DENIED` on a read-only handle; open the file with write access (or use the write handle before closing) whenever calling `sync_all()`.
- Windows: run Cargo builds and tests, and `flutter test` or `flutter build` (their build hook compiles the Rust library), from PowerShell or `cmd`, never Git Bash. Git Bash puts GNU coreutils `link` ahead of MSVC `link.exe` on `PATH`, so every Rust link step fails with `link: missing operand` and `link.exe returned an unexpected error`, which looks like a broken Visual Studio install; under Flutter it shows only as `Building native assets failed`. `cargo check` and `cargo clippy` pass there only until a crate needs a proc macro or build script built (`flutter_rust_bridge_macros` in `bistre-ffi`), so use PowerShell for every Cargo command.
- Linux gallery baselines: a failing gallery test prints its mismatch list shortened with `...`, so a copy list built from that output misses files. Download the sharded `ui-gallery-linux-*` artifacts (`gh run download <id> -p 'ui-gallery-linux-*' -D <dir>`), byte-compare every PNG with `apps/bistre_app/test/goldens/linux/` (`cmp`), review the ones that differ, and copy only those.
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
- Code behind `#[cfg(target_os = "linux")]` or `"android"` gets clippy only in CI unless the NDK clang is configured on Windows (`CC_aarch64_linux_android`, `AR_aarch64_linux_android`, `CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER`). Start a release dry run (`gh workflow run release.yml --ref <branch>`) as soon as Linux-only code is written, not at the end.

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

## Versions and Releases
The app version lives in `Cargo.toml` (`[workspace.package] version`, which Rust reports as `CORE_VERSION`) and `apps/bistre_app/pubspec.yaml` (`X.Y.Z+build`, the Windows resource and the Android `versionCode`); nothing else carries a copy, and `just guard` keeps the two equal. `just version` prints it. Every pull request into `main` ships a version above `main`'s: when your branch has not raised it, `.github/workflows/version-bump.yml` commits the next patch to the branch and starts CI on it. For a larger step run `just bump minor`, `just bump major`, or `just bump X.Y.Z` before pushing; a version already above `main`'s is kept. Dependabot pull requests are not bumped; they ship with the next version. A merge that raises the version releases itself: after CI passes on `main`, `release-tag.yml` tags the commit `v<version>` and starts `release.yml`, which refuses a tag that differs from the built version (Spec 10).

## CI at a Glance
Every pull request runs `.github/workflows/ci.yml`: security and hygiene (`actionlint`, `zizmor`, `gitleaks`), repo guard and docs, Rust on Linux and Windows (`fmt`, `clippy -D warnings`, `nextest`, doctests, crate-boundary `cargo tree`, `cargo deny` on Linux), Flutter tests sharded 3 ways per OS (`flutter-test`, with Linux gallery comparison and per-shard `ui-gallery-linux-<shard>` upload), Flutter desktop builds and perf gates in parallel (`flutter-desktop`: `analyze` once on Linux, release daemon + `bistre-ffi` built once per OS, release/profile bundles, launch and frame budgets), and Android (target clippy, release APK, 16 KB alignment, size budgets). Releases reuse the same workflow and sign the OTA manifest (Spec 10). Toolchain and Android SDK provisioning live once in `.github/scripts/` (`install-rust.sh`, `provision-android-sdk.sh`). On Linux, every `just ui-gallery` capture must match its baseline in `apps/bistre_app/test/goldens/linux/` byte for byte; CI uploads captures as `ui-gallery-linux-<shard>` artifacts, and intended visual changes replace baseline PNGs in the same pull request after review. Local `just check-all` runs lock-free static gates in parallel before running locked Rust and Flutter test suites.
