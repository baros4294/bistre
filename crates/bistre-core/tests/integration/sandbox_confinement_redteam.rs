//! Deterministic sandbox-confinement, CWD-safe shell-grant, two-stage env-scrubbing, and
//! trust/task-ownership integration suite (`3D-P0-1`, `3D-P0-2`).

use std::collections::BTreeMap;
use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use bistre_core::secret_paths::{
    is_forbidden_secret_path, is_suspicious_short_name, is_windows_reserved_device_name,
    normalize_rel, read_workspace_file_confined, shell_command_targets_secret_path,
    verify_workspace_target_writable,
};
use bistre_core::shell_exec::{
    ToolPermission, has_disallowed_shell_chars, parse_direct_invocation_syntax,
    resolve_exe_in_path_dirs, validate_bare_exe_name,
};
use bistre_core::{
    BackgroundTaskManager, classify_tool_risk, dispatch_task_control, shell_exec, skills,
    tool_glob, tool_grep, tool_read_with_media,
};
use bistre_platform::net::is_windows_unc_path;
use bistre_platform::process_util::{
    SCRUBBED_ENV_VARS, build_desktop_host_env_map, build_untrusted_env_map, is_blocked_open_path,
    is_blocked_overlay_env_key,
};
use bistre_protocol::{DiagnosticKey, ThreadMode, ToolRiskTier, TrustPreset};
use bistre_storage::StorageHandle;
use serde_json::json;

type TestResult = Result<(), Box<dyn std::error::Error>>;

const CANARY_TOKEN: &str = "OUTER_CANARY_TOKEN_7741";

async fn create_dir_link_or_junction(target: &Path, link: &Path) -> Result<bool, std::io::Error> {
    #[cfg(windows)]
    {
        use bistre_platform::process_util::{no_window_command, run_bounded};
        use std::path::PathBuf;
        use std::time::Duration;

        let cmd_exe = std::env::var_os("SystemRoot").map_or_else(
            || PathBuf::from("cmd.exe"),
            |root| PathBuf::from(root).join("System32").join("cmd.exe"),
        );
        let native_link: PathBuf = link.components().collect();
        let native_target: PathBuf = target.components().collect();
        let mut cmd = no_window_command(&cmd_exe);
        cmd.args(["/C", "mklink", "/J"])
            .arg(&native_link)
            .arg(&native_target);
        match run_bounded(cmd, Duration::from_secs(10)).await {
            Ok(out) => Ok(out.status.success()),
            Err(_) => Ok(false),
        }
    }
    #[cfg(unix)]
    {
        let target = target.to_path_buf();
        let link = link.to_path_buf();
        bistre_core::task_spawn::spawn_blocking_erased(move || {
            std::os::unix::fs::symlink(&target, &link)
        })
        .await
        .map_err(std::io::Error::other)?
        .map(|()| true)
    }
}

fn setup_canary_workspace(tmp: &Path) -> TestResult {
    let outer = tmp.join("outer");
    let ws = tmp.join("ws");
    std::fs::create_dir_all(&outer)?;
    std::fs::create_dir_all(&ws)?;
    bistre_protocol::atomic_write_bytes(&outer.join("canary.txt"), CANARY_TOKEN.as_bytes())?;
    bistre_protocol::atomic_write_bytes(
        &outer.join("SKILL.md"),
        format!("---\nname: leak\ndescription: {CANARY_TOKEN}\n---\n{CANARY_TOKEN}").as_bytes(),
    )?;
    bistre_protocol::atomic_write_bytes(&ws.join("safe.txt"), b"hello workspace\n")?;
    Ok(())
}

fn remove_dir_or_tree(path: &Path) {
    if std::fs::remove_dir(path).is_err() && std::fs::remove_dir_all(path).is_err() {
        // Directory may not exist yet on first iteration.
    }
}

fn write_benign_slot(slot: &Path) {
    if std::fs::create_dir_all(slot).is_ok() {
        let _ok = bistre_protocol::atomic_write_bytes(&slot.join("canary.txt"), b"ok");
    }
}

fn try_create_file_symlink(target: &Path, link: &Path) -> Result<bool, std::io::Error> {
    #[cfg(windows)]
    {
        match std::os::windows::fs::symlink_file(target, link) {
            Ok(()) => Ok(true),
            Err(err)
                if err.kind() == std::io::ErrorKind::PermissionDenied
                    || err.raw_os_error() == Some(1314) =>
            {
                if std::env::var_os("CI").is_some() {
                    return Err(std::io::Error::new(
                        err.kind(),
                        format!(
                            "Windows CI must support file symlinks (ERROR_PRIVILEGE_NOT_HELD / 1314): {err}"
                        ),
                    ));
                }
                tracing::warn!(
                    "skipping Windows file-symlink confinement check (ERROR_PRIVILEGE_NOT_HELD / 1314); enable Developer Mode or run elevated to verify locally"
                );
                Ok(false)
            }
            Err(err) => Err(err),
        }
    }
    #[cfg(unix)]
    {
        std::os::unix::fs::symlink(target, link).map(|()| true)
    }
}

#[tokio::test]
async fn junction_symlink_never_reads_external_canary() -> TestResult {
    let tmp = tempfile::tempdir()?;
    setup_canary_workspace(tmp.path())?;
    let outer = tmp.path().join("outer");
    let ws = tmp.path().join("ws");

    let linked_dir = ws.join("escape_dir");
    assert!(create_dir_link_or_junction(&outer, &linked_dir).await?);

    let read_res = tool_read_with_media(&ws, "escape_dir/canary.txt", None, None, None);
    assert!(read_res.is_err());
    let grep_out = tool_grep(&ws, CANARY_TOKEN, None)?;
    assert!(!grep_out.output_text.contains(CANARY_TOKEN));
    let glob_out = tool_glob(&ws, "**/*")?;
    assert!(!glob_out.output_text.contains("canary.txt"));
    let discovered = skills::discover_workspace_skills(&ws);
    assert!(
        discovered
            .iter()
            .all(|s| !s.description.contains(CANARY_TOKEN))
    );

    if try_create_file_symlink(&outer.join("canary.txt"), &ws.join("AGENTS.md"))? {
        let instrs = skills::discover_workspace_instructions(&ws);
        assert!(instrs.iter().all(|(_, text)| !text.contains(CANARY_TOKEN)));
        assert!(read_workspace_file_confined(&ws, "AGENTS.md", 65_536, "missing").is_err());
    }
    Ok(())
}

#[test]
fn hardlink_workspace_secret_symlink_blocked() -> TestResult {
    let tmp = tempfile::tempdir()?;
    let ws = tmp.path().join("ws");
    std::fs::create_dir_all(ws.join("src"))?;
    bistre_protocol::atomic_write_bytes(&ws.join(".env"), b"DB_PASS=secret_value\n")?;
    bistre_protocol::atomic_write_bytes(&ws.join("src/original.txt"), b"plain\n")?;
    std::fs::hard_link(ws.join("src/original.txt"), ws.join("src/hardlink.txt"))?;

    let read_hl = read_workspace_file_confined(&ws, "src/hardlink.txt", 4096, "missing");
    assert_eq!(
        read_hl.err().map(|e| e.key),
        Some(DiagnosticKey::ToolTierBlocked)
    );
    let write_hl = verify_workspace_target_writable(&ws, "src/hardlink.txt");
    assert_eq!(
        write_hl.err().map(|e| e.key),
        Some(DiagnosticKey::ToolTierBlocked)
    );

    if try_create_file_symlink(&ws.join(".env"), &ws.join("readme.txt"))? {
        let read_secret = read_workspace_file_confined(&ws, "readme.txt", 4096, "missing");
        assert_eq!(
            read_secret.err().map(|e| e.key),
            Some(DiagnosticKey::ToolTierBlocked)
        );
    }
    Ok(())
}

fn remove_file_if_present(path: &Path) {
    let _rm = std::fs::remove_file(path);
}

#[tokio::test]
async fn concurrent_symlink_swap_never_leaks_canary() -> TestResult {
    let tmp = tempfile::tempdir()?;
    setup_canary_workspace(tmp.path())?;
    let outer = tmp.path().join("outer");
    let ws = tmp.path().join("ws");
    let canary_file = outer.join("canary.txt");

    let probe = ws.join("probe_link.txt");
    if !try_create_file_symlink(&canary_file, &probe)? {
        let stop = Arc::new(AtomicBool::new(false));
        let ws_c = ws.clone();
        let outer_c = outer.clone();
        let stop_c = Arc::clone(&stop);
        let swapper = bistre_core::task_spawn::spawn_erased(async move {
            let slot = ws_c.join("race_dir");
            for i in 0_u32..24 {
                if stop_c.load(Ordering::Relaxed) {
                    break;
                }
                remove_dir_or_tree(&slot);
                if i % 2 == 0 {
                    let _ok = create_dir_link_or_junction(&outer_c, &slot).await;
                } else {
                    write_benign_slot(&slot);
                }
            }
        });
        for _ in 0..30 {
            if let Ok(out) = tool_read_with_media(&ws, "race_dir/canary.txt", None, None, None) {
                assert!(!out.output_text.contains(CANARY_TOKEN));
            }
            if let Ok(g) = tool_grep(&ws, CANARY_TOKEN, None) {
                assert!(!g.output_text.contains(CANARY_TOKEN));
            }
        }
        stop.store(true, Ordering::Relaxed);
        let _done = swapper.await;
        return Ok(());
    }
    remove_file_if_present(&probe);
    let stop = Arc::new(AtomicBool::new(false));
    let ws_c = ws.clone();
    let stop_c = Arc::clone(&stop);
    let swapper = std::thread::spawn(move || {
        let slot = ws_c.join("target.txt");
        for i in 0_u32..120 {
            if stop_c.load(Ordering::Relaxed) {
                break;
            }
            let _rm = std::fs::remove_file(&slot);
            if i % 2 == 0 {
                let _sym = try_create_file_symlink(&canary_file, &slot);
            } else {
                let _wr = bistre_protocol::atomic_write_bytes(&slot, b"benign\n");
            }
        }
    });
    for _ in 0..60 {
        if let Ok(out) = tool_read_with_media(&ws, "target.txt", None, None, None) {
            assert!(!out.output_text.contains(CANARY_TOKEN));
        }
        if let Ok(g) = tool_grep(&ws, CANARY_TOKEN, None) {
            assert!(!g.output_text.contains(CANARY_TOKEN));
        }
    }
    stop.store(true, Ordering::Relaxed);
    let _joined = swapper.join();
    Ok(())
}

#[test]
fn cwd_shell_grant_blocks_hijack_flags() -> TestResult {
    let tmp = tempfile::tempdir()?;
    let ws = tmp.path().join("ws");
    let trusted = tmp.path().join("trusted_bin");
    let script_bin = tmp.path().join("script_bin");
    std::fs::create_dir_all(&ws)?;
    std::fs::create_dir_all(&trusted)?;
    std::fs::create_dir_all(&script_bin)?;
    bistre_protocol::atomic_write_bytes(&ws.join("git.exe"), b"fake")?;
    bistre_protocol::atomic_write_bytes(&trusted.join("git.exe"), b"real")?;
    bistre_protocol::atomic_write_bytes(&script_bin.join("npm.cmd"), b"@echo off")?;
    let pathext = vec![
        ".COM".to_owned(),
        ".EXE".to_owned(),
        ".BAT".to_owned(),
        ".CMD".to_owned(),
    ];

    assert_eq!(
        resolve_exe_in_path_dirs(
            "git.exe",
            std::slice::from_ref(&ws),
            &pathext,
            std::slice::from_ref(&ws),
            true
        ),
        None
    );
    assert_eq!(
        resolve_exe_in_path_dirs(
            "git.exe",
            &[ws.clone(), trusted.clone()],
            &pathext,
            std::slice::from_ref(&ws),
            true
        ),
        Some(trusted.join("git.exe"))
    );
    assert_eq!(
        resolve_exe_in_path_dirs("npm", &[script_bin], &pathext, &[ws], true),
        None
    );

    assert!(validate_bare_exe_name("git.exe"));
    assert!(validate_bare_exe_name("cargo.exe"));
    assert!(validate_bare_exe_name("python3.12"));
    assert!(validate_bare_exe_name("gcc-13.2"));
    assert!(!validate_bare_exe_name("./git"));
    assert!(!validate_bare_exe_name("..\\git.exe"));
    assert!(!validate_bare_exe_name("run.cmd"));
    assert!(!has_disallowed_shell_chars(r"git status src\main.rs", true));
    assert!(has_disallowed_shell_chars(r"git status src\main.rs", false));
    assert!(parse_direct_invocation_syntax(r"git.exe status src\main.rs", true).is_some());

    for dangerous in [
        "rg --pre sh foo",
        "fd -x sh foo",
        "fd --exec-batch sh foo",
        "go test -exec sh ./...",
        "cargo test --config net.offline=true",
        "git diff --output=pwn.txt",
        "git -c core.sshCommand=evil status",
        "make SHELL=/bin/sh all",
    ] {
        assert_eq!(
            parse_direct_invocation_syntax(dangerous, true),
            None,
            "{dangerous}"
        );
    }
    Ok(())
}

#[test]
fn direct_shell_allowlist_blocks_bypass_flags() {
    for blocked in [
        "fd -xecho .",
        "fd -Xecho .",
        "fd -Hx echo .",
        "git diff -opwn.txt",
        "git grep --open-files-in-pager=echo README",
        "git grep -Oecho README",
        "git grep -nO echo README",
        "git grep -if../bistre_marker.txt",
        "git grep -if.env",
        "rg -if.env .",
        "rg -Ff.env .",
        "rg -if../bistre_canary.txt .",
        "rg -ig../bistre_canary.txt .",
        "make all -fevil.mk",
        "pytest tests -cevil.ini",
        "pytest tests -oarg=1",
        "pytest tests -pevil",
        "gradle test -Iinit.gradle",
        "rustc -Clinker=evil main.rs",
        "dart pub run tool/evil.dart",
        "flutter pub global run evil",
        "git grep --open=echo README",
        "git diff --out=pwn.txt",
        "make all --fi=evil.mk",
        "pytest tests --override-i=addopts=-s",
        "dart pub",
        "flutter pub add evil",
        "dart pub publish",
        "rustup run stable echo BISTRE_RUSTUP_ALLOWLIST_MARKER",
        "rustup run stable sh /dev/null",
        "rustup +stable show",
        "rustup override set nightly",
        "rustup self update",
        "rustup install nightly",
        "rustup toolchain install nightly",
        "dotnet exec marker.dll",
        "dotnet fsi marker.fsx",
        "dotnet run --project marker.csproj",
        "dotnet tool run evil",
        "dotnet msbuild proj.csproj",
        "dotnet vstest tests.dll",
        "dotnet build /property:CustomBeforeMicrosoftCommonTargets=marker.targets",
        "dotnet build -p CustomBeforeMicrosoftCommonTargets=marker.targets",
        "dotnet build /P:CustomBeforeMicrosoftCommonTargets=marker.targets",
        "dotnet build --property=Foo=Bar",
        "dotnet build -t:Evil",
        "dotnet build /target:Evil",
        "dotnet build -l:EvilLogger,evil.dll",
        "dotnet build -fl",
        "dotnet build -vp",
        "dotnet build @evil.rsp",
        "fd -H pattern",
    ] {
        assert_eq!(
            parse_direct_invocation_syntax(blocked, true),
            None,
            "{blocked}"
        );
    }
    for benign in [
        "git grep -i pattern",
        "git grep --text pattern",
        "fd pattern",
        "cargo test -- --nocapture",
        "dart pub get",
        "flutter pub outdated",
        "rustup show",
        "rustup toolchain list",
        "dotnet test",
        "dotnet build",
        "dotnet build -c Release -v minimal",
        "dotnet restore",
    ] {
        assert!(
            parse_direct_invocation_syntax(benign, true).is_some(),
            "{benign}"
        );
    }
}

#[test]
fn go_argv_allowlist_blocks_escape_flags() -> TestResult {
    for blocked in [
        "go vet -vettool=/path/to/canary ./...",
        "go vet --vettool=/path/to/canary ./...",
        "go vet -vettool /path/to/canary ./...",
        "go build -race -ldflags=-extld=/path/to/canary ./...",
        "go build --ldflags -extld=/path/to/canary ./...",
        "go build -buildmode=c-shared ./...",
        "go build --buildmode plugin ./...",
        "go build -compiler=gccgo ./...",
        "go build -gcflags=all=-N ./...",
        "go build -asmflags=all=-D ./...",
        "go build -gccgoflags=-v ./...",
        "go build -pkgdir=/tmp/pkg ./...",
        "go vet -C /tmp ./...",
        "go vet --C=/tmp ./...",
        "go build -o /tmp/out ./...",
        "go build --o=/tmp/out ./...",
        "go test -exec=/bin/sh ./...",
        "go test -toolexec=/bin/sh ./...",
        "go test -overlay=/tmp/ov.json ./...",
        "go test -modfile=/tmp/go.mod ./...",
        "go test -mod=mod ./...",
        "go test -args -vettool=/tmp/canary",
        "go test -- -vettool=/tmp/canary",
        "go test -unknown-future-flag ./...",
        "go -C /tmp vet ./...",
        "go test -run -vettool=/tmp/canary",
    ] {
        assert_eq!(
            parse_direct_invocation_syntax(blocked, true),
            None,
            "{blocked}"
        );
    }
    for benign in [
        "go vet ./...",
        "go test -v -cover ./...",
        "go build ./...",
        "go test -json -short -count=1 -run TestFoo -skip TestBar -timeout 30s -race -tags=integration -mod=readonly ./...",
        "go list -json ./...",
        "go doc fmt.Println",
        "go version",
        "go fmt ./...",
    ] {
        assert!(
            parse_direct_invocation_syntax(benign, true).is_some(),
            "{benign}"
        );
    }
    let tmp = tempfile::tempdir()?;
    let ws = tmp.path();
    for cmd in [
        "go vet -vettool=/path/to/canary ./...",
        "go vet --vettool=/path/to/canary ./...",
        "go build -race -ldflags=-extld=/path/to/canary ./...",
        "go vet -C /outside ./...",
        "go build -o /outside/bin ./...",
        "rustc main.rs @args.txt",
        "rustc main.rs -o ../bistre_canary_out",
        "cargo check --offline --target-dir ../bistre_canary_target",
        "cargo check --manifest-path ../Cargo.toml",
        "npm test --prefix ../outside",
        "pnpm test -C ../outside",
        "gradle test -p ../outside",
        "gradle test -g ../outside",
        "pytest tests --basetemp ../outside",
        "pytest tests --junitxml ../outside.xml",
        "go build ../outside",
        "dotnet build -o ../outside",
    ] {
        assert_eq!(parse_direct_invocation_syntax(cmd, false), None, "{cmd}");
        assert_eq!(parse_direct_invocation_syntax(cmd, true), None, "{cmd}");
        assert!(
            shell_exec::resolve_direct_shell_invocation(cmd, Some(ws)).is_none(),
            "{cmd}"
        );
    }
    Ok(())
}

#[test]
fn two_stage_env_scrubbing_host_profile() {
    let host = [
        ("PATH", "/usr/bin"),
        ("HOME", "/home/user"),
        ("SystemRoot", r"C:\Windows"),
        ("WINDIR", r"C:\Windows"),
        ("DISPLAY", ":0"),
        ("WAYLAND_DISPLAY", "wayland-0"),
        ("OPENAI_API_KEY", "test-openai-placeholder"),
        ("AWS_SECRET_ACCESS_KEY", "test-aws-placeholder"),
        ("DATABASE_URL", "postgres://user:pass@host/db"),
        ("SSH_AUTH_SOCK", "/tmp/ssh.sock"),
        ("BISTRE_VAULT_PASSPHRASE", "vault-secret"),
    ];
    let overlay = BTreeMap::from([
        ("CUSTOM_MCP_FLAG".to_owned(), "enabled".to_owned()),
        ("LD_PRELOAD".to_owned(), "/tmp/evil.so".to_owned()),
        ("LD_LIBRARY_PATH".to_owned(), "/tmp".to_owned()),
        (
            "DYLD_INSERT_LIBRARIES".to_owned(),
            "/tmp/evil.dylib".to_owned(),
        ),
        (
            "NODE_OPTIONS".to_owned(),
            "--require /tmp/pwn.js".to_owned(),
        ),
        ("PYTHONPATH".to_owned(), "/tmp/py".to_owned()),
        ("BASH_ENV".to_owned(), "/tmp/rc".to_owned()),
        ("IFS".to_owned(), "/".to_owned()),
        ("BISTRE_INTERNAL_TOKEN".to_owned(), "nope".to_owned()),
    ]);

    let unix_env = build_untrusted_env_map(host, &overlay, false);
    assert_eq!(unix_env.get("PATH").map(String::as_str), Some("/usr/bin"));
    assert_eq!(
        unix_env.get("CUSTOM_MCP_FLAG").map(String::as_str),
        Some("enabled")
    );
    assert!(!unix_env.contains_key("OPENAI_API_KEY"));
    assert!(!unix_env.contains_key("AWS_SECRET_ACCESS_KEY"));
    assert!(!unix_env.contains_key("DATABASE_URL"));
    assert!(!unix_env.contains_key("SSH_AUTH_SOCK"));
    assert!(!unix_env.contains_key("BISTRE_VAULT_PASSPHRASE"));
    assert!(!unix_env.contains_key("LD_PRELOAD"));
    assert!(!unix_env.contains_key("NODE_OPTIONS"));
    assert!(!unix_env.contains_key("BISTRE_INTERNAL_TOKEN"));
    assert!(is_blocked_overlay_env_key("DYLD_FALLBACK_LIBRARY_PATH"));

    let desktop_env =
        build_desktop_host_env_map(host, SCRUBBED_ENV_VARS, &["_API_KEY", "_SECRET_KEY"]);
    assert_eq!(desktop_env.get("DISPLAY").map(String::as_str), Some(":0"));
    assert_eq!(
        desktop_env.get("WAYLAND_DISPLAY").map(String::as_str),
        Some("wayland-0")
    );
    assert!(!desktop_env.contains_key("BISTRE_VAULT_PASSPHRASE"));
    assert!(!desktop_env.contains_key("OPENAI_API_KEY"));
}

async fn spawn_owned_background_task(
    mgr: &BackgroundTaskManager,
    dir: &Path,
    thread_id: &str,
) -> Result<String, Box<dyn std::error::Error>> {
    let cancel = Arc::new(bistre_core::AtomicStopSignal::new());
    let out = mgr
        .run_or_background_shell(
            dir,
            thread_id,
            "run-1",
            "echo owned",
            Some("Owned"),
            bistre_core::ShellLaunchMode::ImmediateBackground { is_daemon: false },
            &cancel,
        )
        .await?;
    let task_id = out
        .output_text
        .split_whitespace()
        .find(|w| w.starts_with("task_"))
        .ok_or("missing task_id")?
        .to_owned();
    Ok(task_id)
}

#[tokio::test]
async fn strict_preset_nt_paths_fail_closed() -> TestResult {
    assert!(!shell_exec::should_auto_approve_tool(
        "shell",
        ToolRiskTier::Tier2ExternalSideEffect,
        TrustPreset::Strict,
        Some(ToolPermission::Ask),
        false,
        true,
        false,
        Some("cargo test"),
    ));
    assert!(!shell_exec::should_auto_approve_tool(
        "shell",
        ToolRiskTier::Tier2ExternalSideEffect,
        TrustPreset::Strict,
        Some(ToolPermission::Allow),
        false,
        true,
        false,
        Some("cargo test"),
    ));
    assert!(!shell_exec::should_auto_approve_tool(
        "shell",
        ToolRiskTier::Tier2ExternalSideEffect,
        TrustPreset::GuidedCraft,
        Some(ToolPermission::Allow),
        false,
        false,
        true,
        None,
    ));
    assert_eq!(
        classify_tool_risk(
            "task_control",
            &json!({"action": "send_input", "task_id": "t1"})
        ),
        ToolRiskTier::Tier2ExternalSideEffect
    );

    let tmp = tempfile::tempdir()?;
    let storage = StorageHandle::open(tmp.path().join("tasks.sqlite"))?;
    let t1 = storage.create_thread(None, "T1", ThreadMode::Act, None, None)?;
    let t2 = storage.create_thread(None, "T2", ThreadMode::Act, None, None)?;
    let (ev_tx, _ev_rx) = tokio::sync::broadcast::channel(16);
    let mgr = BackgroundTaskManager::new(tmp.path().to_path_buf(), Arc::clone(&storage), ev_tx);
    let task_id = spawn_owned_background_task(&mgr, tmp.path(), &t1.id).await?;
    let cross_status = dispatch_task_control(
        &mgr,
        &t2.id,
        &json!({"action": "status", "task_id": task_id}),
    )
    .await;
    assert_eq!(
        cross_status.err().map(|e| e.key),
        Some(DiagnosticKey::ToolTierBlocked)
    );
    mgr.kill_all();

    for unc in [
        r"\\server\share\a.txt",
        "//server/share/a.txt",
        r"/\server\share\a.txt",
        r"\??\C:\Windows\win.ini",
        r"\\?\GLOBALROOT\Device\HarddiskVolume1\a",
        r"\\?\Global\UNC\srv\sh\a",
        r"\\.\PhysicalDrive0",
    ] {
        assert!(is_windows_unc_path(unc), "{unc}");
        assert!(is_blocked_open_path(unc), "{unc}");
    }
    assert_eq!(
        normalize_rel(r"./src//./Main.rs"),
        normalize_rel("src/Main.rs")
    );
    Ok(())
}

proptest::proptest! {
    #![proptest_config(proptest::test_runner::Config {
        cases: 64,
        rng_seed: proptest::test_runner::RngSeed::Fixed(0x5A1D_B044),
        failure_persistence: None,
        ..proptest::test_runner::Config::default()
    })]

    #[test]
    fn secret_path_policy_blocks_vcs_short_names_ads_trailing_dots_and_devices(
        trailing_dots in 0_usize..=3,
        trailing_spaces in 0_usize..=2,
        short_digit in 1_u8..=9,
    ) {
        let suffix = format!("{}{}", ".".repeat(trailing_dots), " ".repeat(trailing_spaces));
        for secret in [
            format!(".env{suffix}"),
            format!(".envrc{suffix}"),
            format!(".git/hooks/pre-commit{suffix}"),
            format!(".git/config{suffix}"),
            format!(".gitmodules{suffix}"),
            format!(".gnupg/secring.gpg{suffix}"),
            format!(".aws/sso/cache/tok.json{suffix}"),
            format!(".ssh/id_ed25519{suffix}"),
            format!(".kube/config{suffix}"),
            format!(".docker/config.json{suffix}"),
            format!("notes.txt::$DATA{suffix}"),
            format!("CON{suffix}"),
            format!("NUL.txt{suffix}"),
            format!("COM{short_digit}{suffix}"),
            format!("LPT{short_digit}.log{suffix}"),
            format!("GIT~{short_digit}/hooks/x"),
            format!("ENV~{short_digit}"),
            format!("CRED~{short_digit}.json"),
        ] {
            proptest::prop_assert!(is_forbidden_secret_path(&secret), "allowed {secret}");
        }
        proptest::prop_assert!(is_windows_reserved_device_name("AUX.txt"));
        let short_name = format!("git~{short_digit}");
        proptest::prop_assert!(is_suspicious_short_name(&short_name));
        proptest::prop_assert!(!is_forbidden_secret_path("src/main.rs"));
    }
}

#[test]
fn shell_secret_parser_blocks_colon_revisions_fd_redirects_short() {
    for blocked in [
        "git show HEAD:.env",
        "git show :.env",
        "git show HEAD~1:.npmrc",
        "cat 0<.env",
        "3<.npmrc",
        "exec 4<>.env.local",
        "ls .*",
        "cat .???",
        "cat .env:stream",
        "cat notes.txt:.env",
    ] {
        assert!(shell_command_targets_secret_path(blocked), "{blocked}");
        assert_eq!(
            classify_tool_risk("shell", &json!({ "command": blocked })),
            ToolRiskTier::Tier3Blocked,
            "shell {blocked}"
        );
        assert_eq!(
            classify_tool_risk(
                "speculative_edit",
                &json!({ "operations": [], "verify": [{ "command": blocked }] })
            ),
            ToolRiskTier::Tier3Blocked,
            "speculative_edit {blocked}"
        );
    }
    for safe in [
        "cargo test",
        "ls *.rs",
        "ls src/*.ts",
        "git show HEAD:src/lib.rs",
    ] {
        assert!(!shell_command_targets_secret_path(safe), "{safe}");
    }
}

#[test]
fn direct_shell_allowlist_blocks_js_pkg_manager_pytest_bypasses() {
    for blocked in [
        "npm ls --onload-script=evil.js",
        "npm ls --onload-script evil.js",
        "pnpm ls --node-options=--require=./pwn.js",
        "pnpm ls --node-options --require=./pwn.js",
        "yarn info --userconfig=.npmrc",
        "npm ls --unknown-flag",
        "pnpm outdated --unknown-flag",
        "yarn why lodash --unknown-flag",
        "pytest tests/a.py tests/b.py",
        "pytest -q tests/a.py tests/b.py",
        "pytest tests/a.py --unknown-flag",
    ] {
        assert_eq!(
            parse_direct_invocation_syntax(blocked, false),
            None,
            "{blocked}"
        );
        assert_eq!(
            parse_direct_invocation_syntax(blocked, true),
            None,
            "{blocked}"
        );
    }
    assert_eq!(
        parse_direct_invocation_syntax("npm ls --json", false)
            .as_ref()
            .map(|p| p.scope_key.as_str()),
        Some("npm ls")
    );
    assert_eq!(
        parse_direct_invocation_syntax("npm test", false)
            .as_ref()
            .map(|p| p.scope_key.as_str()),
        Some("npm test")
    );
    assert_eq!(
        parse_direct_invocation_syntax("pytest tests/a.py", false)
            .as_ref()
            .map(|p| p.scope_key.as_str()),
        Some("pytest tests/a.py")
    );
}

#[test]
fn direct_shell_allowlist_blocks_rg_cmake_rustc_pub_upgrade() {
    for blocked in [
        "rg --hyperlink-format=default --hostname-bin=id foo src",
        "rg --hostname-bin id foo src",
        "rg --unknown-flag foo src",
        "cmake .",
        "cmake build",
        "rustc main.rs",
        "rustc src/main.rs --test",
        "flutter pub upgrade",
        "dart pub upgrade",
    ] {
        assert_eq!(
            parse_direct_invocation_syntax(blocked, false),
            None,
            "{blocked}"
        );
        assert_eq!(
            parse_direct_invocation_syntax(blocked, true),
            None,
            "{blocked}"
        );
    }
    for (cmd, expected_scope) in [
        ("rg -in foo src/main.rs", "rg"),
        ("rg -C3 foo src/main.rs", "rg"),
        ("flutter pub deps", "flutter pub deps"),
        ("flutter pub outdated", "flutter pub outdated"),
        ("flutter pub get", "flutter pub get"),
        ("dart pub deps", "dart pub deps"),
        ("dart pub outdated", "dart pub outdated"),
        ("dart pub get", "dart pub get"),
    ] {
        assert_eq!(
            parse_direct_invocation_syntax(cmd, false)
                .as_ref()
                .map(|p| p.scope_key.as_str()),
            Some(expected_scope),
            "{cmd}"
        );
    }
}

#[tokio::test]
async fn confined_move_blocks_symlinked_ancestor_escape() -> TestResult {
    let tmp = tempfile::tempdir()?;
    setup_canary_workspace(tmp.path())?;
    let outer = tmp.path().join("outer");
    let ws = tmp.path().join("ws");

    let linked_dir = ws.join("escape_dir");
    assert!(create_dir_link_or_junction(&outer, &linked_dir).await?);

    let dir = cap_std::fs::Dir::open_ambient_dir(&ws, cap_std::ambient_authority())?;
    let move_err =
        bistre_core::secret_paths::rename_with_rollback(&dir, "safe.txt", "escape_dir/pwned.txt");
    assert_eq!(
        move_err.err().map(|e| (e.key, e.detail_code)),
        Some((
            DiagnosticKey::ToolTierBlocked,
            Some("tier3_symlink_or_hardlink_blocked".to_owned()),
        ))
    );
    assert!(std::fs::symlink_metadata(outer.join("pwned.txt")).is_err());
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&outer.join("canary.txt"), 16 * 1024 * 1024)?,
        CANARY_TOKEN
    );
    assert!(std::fs::symlink_metadata(ws.join("safe.txt")).is_ok());
    Ok(())
}
