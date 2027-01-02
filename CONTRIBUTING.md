# Contributing to Bistre

Bistre is an MIT open-source project built around strict layer boundaries, zero telemetry, and mechanical verification gates.

## Before Opening a PR

1. Read [`AGENTS.md`](AGENTS.md), [`SOUL.md`](SOUL.md), and the owning reference doc under `docs/` ([`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md), [`docs/PROVIDERS_AGENT.md`](docs/PROVIDERS_AGENT.md), [`docs/UI_DESIGN.md`](docs/UI_DESIGN.md), [`docs/CI_RELEASE.md`](docs/CI_RELEASE.md)).
2. Update all affected documentation and `l10n/catalog/` files in the same PR as code changes.
3. Run all local gates before opening a PR:
   ```bash
   just check-all
   ```
   - `just check` runs fast formatting (`cargo fmt --check`, `dart format`) and `bistre-tool check --with-fmt` while iterating.
   - `just lint-rust` runs workspace Clippy, unified `bistre-ffi/in-process-engine` Clippy, and `bistre-tool ffi-isolation`.
   - `just lint-dart` runs `dart analyze` and the standalone AOT `bistre_lints` CLI (`tools/bistre_lints/bin/bistre_lints.dart`).
   - `just check-all` runs `check`, `lint`, `test`, and finishes with `bistre-tool prune` to keep local `target/` generations bounded for SSD health without destructive full cleans.
   - `just prune` runs the generational workspace pruner on demand (`--dry-run` previews reclaimed MiB).
   - `just sync-icons` regenerates `bistre_icon.vec`, Linux `bistre.png`, 9-frame Windows `app_icon.ico`, Android `ic_launcher_foreground.xml`, and `.guard/brand_icon_hashes.json` from `apps/bistre_app/assets/icons/bistre-icon.svg`.
   - `just check-full` adds the 4-shard parallel Flutter gallery goldens (`just test-goldens`).
   - `just install-hooks` configures `.githooks/` (`pre-commit` staged checks, `pre-push` diff-scoped checks).
   - On Windows, `just` recipes require PowerShell 7 (`pwsh`); prefer the portable ZIP release (`PowerShell-*-win-x64.zip`) over the Microsoft Store MSIX package so sandboxed shells do not hit `WindowsApps` limits.
   - Run `bistre-tool perf --mode smoke` for a 1-pass desktop UI boot smoke check, and `--mode release`, `--mode profile`, or `--mode interactive` locally for hardware telemetry.
4. For UI/UX, layout, or motion PRs: attach inline Before/After PNG tables, updated Linux gallery goldens (`just test-goldens` / `.github/workflows/sync-goldens.yml`), and an audited 60 fps H.264 MP4 walkthrough per `docs/UI_DESIGN.md` (`MP4 Walkthrough Verification`). Merging UI or demo changes to `main` refreshes showcase assets on the orphan `assets` branch via `.github/workflows/publish-demo-assets.yml`.
5. Never discard errors: Rust `let _ =`, `_ = expr;`, meaningful `.ok()`/`if let Ok(..)`/`.unwrap_or*()`, and Dart empty `catch`/`on`/`.catchError` fail `bistre-tool check`, `clippy.toml`, and `bistre_forbid_empty_catch`. Propagate with `?` or log via `bistre-core` `events::{emit, emit_logged, note_write}` or `FolioControllerBase.noteNonFatal`.
6. Never solve the same issue twice: check `Known Pitfalls` below and `tools/bistre-tool` / `tools/bistre_lints` first, write the failing regression test first and see it fail, and promote any recurring failure class into a permanent AST or text guard plus a `Known Pitfalls` entry in the same change. Never add test retries, Rust `#[ignore]`, unconditional Dart `skip:`, hand-rolled Dart `_BinWriter` wire mocks, zero-assertion smoke tests, or vacuous self-equality assertions. Rust wire tests use `crates/bistre-core/src/tests/test_support.rs` (`MockServer`); Flutter behavior tests use `apps/bistre_app/test/support/shell_harness.dart` (`ShellHarness.pump` over `RecordingStubGateway`).
7. Follow `SOUL.md` (direct architectural replacement, UX psychology, original local-first workflows, minimalist code, KISS 4 built-in providers) and `AGENTS.md` invariant 2 (flag risky surface removals such as the context ring or assistant tab, or preference-sensitive changes, before opening a PR). Keep every user setting clickable in Settings UI, lock internal Bistre formats permanently at v1 (forward-compatible only, zero backward-compat shims), never bundle unrelated items, filenames, or function/method names with `&` or standalone `and`/`And`, and keep every filename stem and function/method identifier across Rust, Dart, Python, Kotlin, and C++ `<= 32` chars (enforced by `filename-no-bundling`, `filename-concise`, `fn-name-no-bundling`, `fn-name-concise`, `bistre_fn_name_no_bundling`, and `bistre_fn_name_concise`; exempting JVM JNI `Java_*`, Dart `@override`, and Kotlin `override`), keep visibility narrow (`pub(crate)`/private), and never suppress `dead_code` or `unused_*`.

## Known Pitfalls

Each entry cost a session time before it was written here. Add the next one you find in the same change.

- Rust Clippy complexity lints: `Cargo.toml` sets `cognitive_complexity`, `too_many_lines`, and `too_many_arguments` to `"allow"` (advisory design targets), so `clippy.toml` does not define threshold keys for them. Enabling any `nursery`/`restriction` threshold requires enabling the matching lint in `[workspace.lints.clippy]`.
- Early `#[cfg(test)] mod tests;` declarations near the top of a `.rs` file are module declarations, not inline test blocks; scanners must slice production code at inline `#[cfg(test)] mod <name> {` rather than the first `#[cfg(test)]` substring.
- `bistre-tool version bump` (`just bump <version>`) updates `Cargo.toml`, `Cargo.lock`, `apps/bistre_app/pubspec.yaml`, `packaging/windows/bistre.iss`, `packaging/linux/dev.bistre.bistre_app.metainfo.xml`, and `README.md` version references together; update `CHANGELOG.md` explicitly in the release commit.
- Windows `File::sync_all()`: calls `FlushFileBuffers`, which fails with `ERROR_ACCESS_DENIED` on a read-only handle; open the file with write access (or use the write handle before closing) whenever calling `sync_all()`.
- Windows Cargo/Flutter shell: run Cargo commands and `flutter test` / `flutter build` (their build hook compiles Rust) from PowerShell or `cmd`, never Git Bash. Git Bash puts GNU coreutils `link` ahead of MSVC `link.exe` on `PATH`, causing `link: missing operand` (`Building native assets failed` under Flutter).
- Linux gallery goldens: `flutter` in `.github/workflows/ci.yml` compares 4-shard Linux gallery goldens (`BISTRE_GOLDENS=compare`) against `apps/bistre_app/test/goldens/linux/` (`1:1` bijection) and uploads `ui-gallery-linux` on failure or manual dispatch. Because Windows and Linux Skia/FreeType rasterization differs subtly, refresh Linux baselines via `.github/workflows/sync-goldens.yml` (`gh workflow run sync-goldens.yml --ref main`, or `-f pr_number=<N>` to push validated PNGs onto an open same-repo PR branch). Run `just test-goldens` locally.
- Windows without Visual Studio (portable MSVC only): `flutter build windows` cannot locate a toolchain, so compile a changed runner file directly from `apps/bistre_app/windows`: `cl.exe /nologo /c /std:c++17 /EHsc /W4 /WX /DUNICODE /D_UNICODE /DNOMINMAX /I runner /I . /I flutter\ephemeral /I flutter\ephemeral\cpp_client_wrapper\include runner\<file>.cpp`; CI links it.
- PowerShell 7 `Start-Process -Wait`: waits for the process and every descendant, so it hangs on a silent `setup.exe` that launches Bistre on finish. Use `-PassThru`, read `$p.Handle` first (so `ExitCode` populates), and call `$p.WaitForExit(<ms>)`.
- Linux release container: git refuses a checkout or SDK owned by another user (`detected dubious ownership`); `release.yml` marks both safe.
- Linux packages: `.deb` and `.rpm` must list every shared library Flutter opens at startup; a missing one aborts before frame 1 (`libEGL.so.1`).
- Flutter tests: mocked method channels must reply or throw (`MissingPluginException`); returning nothing hangs until timeout. Any test showing an error notice must pump 9 s at the end so its timer does not outlive the test.
- Case-only renames on Windows: use `git mv -f`; `git reset` drops staged case renames.
- Android platform channels return unmodifiable `ByteData` views (`_wrapUnmodifiableByteData`), so `ReadBuffer.getUint8List` yields an unmodifiable `Uint8List`; mutating it in place (`fillRange`) throws `UnsupportedError` only on Android. Wipe mutable buffers via `wipeVaultKeyBytes`, and zero sensitive `ByteArray` copies on Kotlin right after `MethodChannel.Result.success`.
- Android HTTPS fails closed unless `AndroidHttpBridge.kt` is retained on the JVM classpath and `MainActivity.ensureTlsVerifierInitialized` loads `bistre_ffi` (initializing the `JNI_OnLoad` HTTP/TLS bridge) before network I/O.
- Android adaptive launcher icons (`mipmap-anydpi-v26/ic_launcher.xml`) composite transparent `<background>` drawables over solid black; always use an opaque background color (`@color/ic_launcher_background`).
- Windows long paths after Android builds: Gradle `.transforms` paths under `apps/bistre_app/build/` exceed 260 characters, so `git clean -fdXq` fails unless `core.longPaths` is enabled; delete `build/` using `cmd /c "rmdir /s /q \\?\<abs-path>"`.
- Cross-OS `#[cfg(target_os = ...)]` checks: pure-Rust crates (`bistre-protocol`, `bistre-crypto`, `bistre-ipc-client`, `bistre-tool`) check locally with `cargo check --target <triple>`; crates with native C builds (`libsqlite3-sys`) still verify in CI unless cross-CC/NDK toolchains are configured. Start a release dry run (`gh workflow run release.yml --ref <branch>`) whenever Linux packaging changes.
- Windows Store MSIX binaries under `WindowsApps` (`AppExecAlias` shims and `Program Files\WindowsApps` targets like Store `pwsh.exe`) join a caller's Win32 `KillOnCloseJob`, but their grandchildren launch via Desktop Bridge outside that job and outlive `TerminateJobObject`. `is_windows_app_exec_alias` rejects any path with a `WindowsApps` segment so `preferred_shell()` selects only containable non-MSIX `pwsh.exe`, then `powershell.exe`, then `cmd.exe`.
- Windows Flutter/Dart CLI under sandboxed shells: when `WindowsApps\pwsh.exe` is on `PATH`, `flutter.bat` invokes it via `shared.bat` and fails with `Access is denied` / `Unable to determine engine version`. Strip `WindowsApps` entries from `PATH` so `flutter.bat` uses `WindowsPowerShell\v1.0\powershell.exe`.
- Never cast `rusqlite::ErrorCode` to `i32`: `ErrorCode::DiskFull as i32` evaluates to `11` (`SQLITE_CORRUPT`), not `SQLITE_FULL = 13`; always use `rusqlite::ffi::SQLITE_*` constants.
- Windows MSVC `/DEPENDENTLOADFLAG`: `/DEPENDENTLOADFLAG:0x800` (`LOAD_LIBRARY_SEARCH_SYSTEM32`) excludes the app directory and exits immediately with `0xC0000135` (`STATUS_DLL_NOT_FOUND` for side-by-side `flutter_windows.dll`). Always use `/DEPENDENTLOADFLAG:0x0A00` (`LOAD_LIBRARY_SEARCH_APPLICATION_DIR | LOAD_LIBRARY_SEARCH_SYSTEM32`) paired with `SetDefaultDllDirectories(LOAD_LIBRARY_SEARCH_DEFAULT_DIRS)`.
- Windows ComCtl32 v6 ordinal-only icon helpers: calling `LoadIconMetric` or `LoadIconWithScaleDown` (`commctrl.h`) links `comctl32.dll` ordinal 380 and crashes at startup with `0xC0000138` (`STATUS_ORDINAL_NOT_FOUND`) because `runner.exe.manifest` omits Common Controls v6. Always load sized icons via `user32` `LoadImageW(..., IMAGE_ICON, GetSystemMetrics(SM_CXICON / SM_CXSMICON), ..., LR_DEFAULTCOLOR)` (`win-no-comctl-v6-ordinals`).
- Never pass `--no-pub` to `flutter build apk --release`: Flutter skips `regeneratePlatformSpecificTooling(releaseMode: true)`, leaving dev-only `IntegrationTestPlugin` in `GeneratedPluginRegistrant.java` and breaking `compileReleaseJavaWithJavac`. Run `flutter pub get --enforce-lockfile` first, then `flutter build apk --release` without `--no-pub`.
- Internal format version lock: every internal Bistre format (SQLite schema, IPC wire, snapshots, render rows, branch compare, encrypted archive, OTA manifest, settings bundle, chat archive, price cache, clean sentinel) stays permanently locked at v1 (`internal-version-lock`). Keep forward-compatible unknown-field ignoring and `#[serde(other)]` (`protocol-enum-serde-other`), and never add legacy migration branches.
- Local release isolation: always set `BISTRE_DATA_DIR` to a scratch directory when running a local `bistre_app` release binary so SQLite, DPAPI vault, caches, named pipes, and single-instance mutex stay completely isolated from `%LOCALAPPDATA%\bistre` (do not toggle OS Auto-Start while testing in a sandbox).
- Never use hardcoded host wall-clock ms/MiB hard-fails in unit tests or benchmarks: verify query plans (`EXPLAIN QUERY PLAN`), commit/row counts, allocation bounds, Callgrind `Ir` deltas (`.guard/callgrind_baseline.json`), or same-machine `--baseline <json>` relative deltas in `bistre-tool perf`.
- Flutter motion wrappers and `TickerMode` unfocus: never switch the widget tree shape in `FolioPresence`, `FolioFadeSlide`, or `FolioSwitchTransition` when `_snap` / `TickerMode` toggles (for example on desktop window unfocus), or Flutter unmounts descendants and destroys open Settings subpages and scroll offsets.
- `BistreSliderPainter` repaint state: never shadow `animation.value` with a build-captured `dragFraction` field; drive thumb geometry directly from the `Animation<double>` listenable so mid-step drags repaint at VSYNC without waiting for discrete stop rebuilds.
- Linux `tokio::io::unix::AsyncFd` re-registration and libcurl 8.5.0 pause (`curl#12632`): never chain `if let Some((_, interest)) = map.remove(&fd) && let Ok(afd) = register_borrowed_fd(fd, interest)`; Rust extends the removed temporary's lifetime across the `&&` condition so `epoll_ctl(EPOLL_CTL_ADD)` fails with `EEXIST` before the old `AsyncFd` drops, silently detaching the socket until timeout. Always `drop(old_afd)` before re-registering, use `clear_ready_matching` on `READABLE | WRITABLE` sockets so reading never clears write readiness, and suspend epoll polling on `fd` into `paused_fds` whenever `CURL_WRITEFUNC_PAUSE` activates (Ubuntu 24.04 libcurl 8.5.0 may omit `CURL_POLL_REMOVE` on pause, causing repeated `socket_action` calls to desync/truncate large streams).
- Deferred boot tasks and Windows SQLite deletion: background startup tasks (`BootHousekeepingGate`, `spawn_deferred_integrity_check`) must hold `Weak<StorageHandle>` and abort on `Drop`, never strong `Arc<StorageHandle>`; otherwise dropping `InProcessEngine` during the startup sleep leaves `bistre.sqlite` open and breaks Windows `data_wipe::run_pending` (`erase_incomplete`).

## Official Language Manuals and Local Docs

Always verify API signatures, platform semantics, and compiler or SDK behavior against the official language manuals (preferring local offline toolchain manuals when installed, and using portable variables such as `%USERPROFILE%`, `%LOCALAPPDATA%`, `$HOME`, `$FLUTTER_ROOT`, or `%ANDROID_HOME%` instead of hardcoded machine usernames):

- Rust (`crates/`, `tools/bistre-tool/`): local offline HTML via `rustup doc` (`%USERPROFILE%\.rustup\toolchains\<toolchain>\share\doc\rust\html\index.html` on Windows, `$HOME/.rustup/toolchains/<toolchain>/share/doc/rust/html/index.html` on Linux/macOS); official online docs at `https://doc.rust-lang.org/std/`, `https://doc.rust-lang.org/reference/`, and `https://doc.rust-lang.org/cargo/`.
- Flutter and Dart (`apps/bistre_app/`, `tools/bistre_lints/`): local Flutter SDK docs under `$FLUTTER_ROOT/docs` (e.g. `%USERPROFILE%\develop\flutter\docs`); official API manuals at `https://api.flutter.dev/flutter/widgets/widgets-library.html`, `https://dart.dev/guides`, and `https://api.dart.dev/`.
- Python (`tools/`, `.github/scripts/`): local stdlib docstrings via `python -m pydoc <module>` (install full offline HTML docs into `%LOCALAPPDATA%\Python\Doc` if desired); official manual at `https://docs.python.org/3/`.
- C++ / Win32 / GTK3 (`apps/bistre_app/windows/runner/`, `apps/bistre_app/linux/runner/`): official manuals at `https://learn.microsoft.com/en-us/windows/win32/`, `https://docs.gtk.org/gtk3/`, and `https://en.cppreference.com/`.
- Kotlin and Android (`apps/bistre_app/android/`): official manuals at `https://kotlinlang.org/docs/home.html` and `https://developer.android.com/reference` (optional local SDK docs live under `%ANDROID_HOME%\docs` / `$ANDROID_HOME/docs`).
- SQLite and FTS5 (`crates/bistre-storage/`): official manuals at `https://www.sqlite.org/docs.html` and `https://www.sqlite.org/fts5.html`.
- GLSL Fragment Shaders (`apps/bistre_app/shaders/`): official Flutter shader guide at `https://docs.flutter.dev/ui/design/graphics/fragment-shaders` and OpenGL spec at `https://registry.khronos.org/OpenGL/specs/gl/`.

## Translating Bistre in One Pass (Human or AI Agent)

1. Copy `l10n/catalog/en.bistre-l10n.json` to `l10n/catalog/<bcp47>.bistre-l10n.json`.
2. Update `"locale"` and `"direction"` (`"ltr"` or `"rtl"`).
3. Translate every `entries.<key>.message` using the per-key `context`, `tone`, `max_chars`, and `placeholders` metadata.
4. Regenerate typed Dart keys and bundled locale assets, and run `i18n-unused-key` and `i18n-callsite-placeholders` validation:
   ```bash
   just i18n-gen
   just i18n-check
   ```
5. Verify tests pass: `cd apps/bistre_app && flutter test`.

## Android Dependency Checksums

Gradle verifies every downloaded Android dependency against `apps/bistre_app/android/gradle/verification-metadata.xml` (SHA-256). After changing an Android dependency, plugin, or Flutter/Gradle version (Dependabot does not update Gradle), refresh from `apps/bistre_app/android`:

```bash
flutter build apk --config-only --release --target-platform android-arm64
./gradlew --write-verification-metadata sha256 assembleRelease -Ptarget-platform=android-arm64
```

Keep the file LF and review the diff. AGP's `aapt2` jar differs per OS: refreshing on Windows writes only `-windows.jar`, so retain or update the `-linux.jar` entry required by CI (verified against Google Maven's `.sha256`).

## Releases and CI Overview

See [`docs/CI_RELEASE.md`](docs/CI_RELEASE.md) for the authoritative specification of local gates, the 13-job `.github/workflows/ci.yml` planner tiers, release packaging, and all 7 workflows. Quick reference:

- Version management: `Cargo.toml` (`[workspace.package] version`) is the canonical app version checked across all 6 versioned surfaces by `bistre-tool check`. Use `just version` and `just bump <major|minor|patch|X.Y.Z>` locally, or trigger `.github/workflows/release-train.yml` via `workflow_dispatch` (never scheduled). Once `ci-gate` passes on `main` for a raised version, `.github/workflows/release-tag.yml` tags `v<version>` and triggers `.github/workflows/release.yml`.
- PR and main gates: PRs run selective Linux jobs (`linux-rust-lint`, `linux-rust`, `flutter`, `linux-desktop`, `android`, `android-apk`, `callgrind`) under `ci-gate`. `push` to `main` adds native `windows-rust` (with conditional `-p bistre-tool` via `bistre_tool` planning), `windows-desktop`, and boot smoke (`bistre-tool perf --mode smoke`). `merge_group` runs the full matrix without nightly fat-LTO; nightly `schedule` and `workflow_dispatch` (`full=true`) add shipping fat-LTO ratchets and `nightly-audit` (glibc 2.31).
- Automation workflows: `.github/workflows/automerge.yml` squash-merges verified same-repo PRs after `ci-gate` succeeds, `.github/workflows/sync-goldens.yml` refreshes Linux gallery goldens on `workflow_dispatch`, and `.github/workflows/publish-demo-assets.yml` updates showcase hero PNGs and 60 fps MP4s on `assets` after `CI` passes on `main`.
