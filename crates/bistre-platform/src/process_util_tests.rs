use super::*;

#[test]
fn scrubbed_env_vars_composes_passphrase_with_canonical_crypto_list() {
    assert_eq!(
        SCRUBBED_ENV_VARS.len(),
        1 + bistre_crypto::env_scrub::SCRUBBED_EXACT_ENV_VARS.len()
    );
    assert_eq!(SCRUBBED_ENV_VARS.first(), Some(&"BISTRE_VAULT_PASSPHRASE"));
    assert_eq!(
        SCRUBBED_ENV_VARS.get(1..),
        Some(bistre_crypto::env_scrub::SCRUBBED_EXACT_ENV_VARS)
    );
}

#[test]
fn child_env_key_scrubbing_matches_prefix_passphrase_secret() {
    assert!(should_scrub_child_env_key(OsStr::new("BISTRE_CUSTOM_MODE")));
    assert!(should_scrub_child_env_key(OsStr::new("bistre_data_dir")));
    assert!(should_scrub_child_env_key(OsStr::new("CUSTOM_PASSPHRASE")));
    assert!(should_scrub_child_env_key(OsStr::new(
        "custom_vault_passphrase"
    )));
    assert!(should_scrub_child_env_key(OsStr::new(
        "CUSTOM_SERVICE_API_KEY"
    )));
    assert!(should_scrub_child_env_key(OsStr::new("custom_auth_token")));
    assert!(!should_scrub_child_env_key(OsStr::new("PATH")));
    assert!(!should_scrub_child_env_key(OsStr::new("HOME")));
    assert!(!should_scrub_child_env_key(OsStr::new("DISPLAY")));
}

#[test]
fn desktop_host_command_scrubs_exact_secret_env_vars() {
    let cmd = desktop_host_command("sh");
    let removed: Vec<&OsStr> = cmd
        .as_std()
        .get_envs()
        .filter_map(|(k, v)| v.is_none().then_some(k))
        .collect();
    assert!(removed.contains(&OsStr::new("BISTRE_VAULT_PASSPHRASE")));
    assert!(removed.contains(&OsStr::new("OPENAI_API_KEY")));
    assert!(removed.contains(&OsStr::new("LD_PRELOAD")));
}

#[test]
fn clixml_error_stream_decodes_to_plain_text() {
    let raw = "#< CLIXML\r\n<Objs Version=\"1.1.0.1\" xmlns=\"http://schemas.microsoft.com/powershell/2004/04\"><S S=\"Error\">Get-Item : Cannot find path_x000D__x000A_</S><S S=\"Error\">&lt;x&gt; &amp; y_x000D__x000A_</S></Objs>";
    assert_eq!(decode_clixml(raw), "Get-Item : Cannot find path\n<x> & y");
    assert_eq!(decode_clixml("plain error\n"), "plain error\n");
}

#[test]
fn blocked_open_paths_reject_dangerous_extensions_ads() {
    assert!(is_blocked_open_path("C:/Users/me/Downloads/setup.EXE"));
    assert!(is_blocked_open_path("notes/run.ps1"));
    assert!(is_blocked_open_path("notes/run.py"));
    assert!(is_blocked_open_path("notes/installer.msix"));
    assert!(is_blocked_open_path("notes/disk.iso"));
    assert!(is_blocked_open_path("notes/image.vhdx"));
    assert!(is_blocked_open_path("notes/page.HTML "));
    assert!(is_blocked_open_path("notes/sheet.xlsm."));
    assert!(is_blocked_open_path("notes/script.bash"));
    assert!(is_blocked_open_path("notes/safe.txt::$DATA"));
    assert!(is_blocked_open_path(r"\\attacker\share\doc.pdf"));
    assert!(!is_blocked_open_path("C:/Users/me/Documents"));
    assert!(!is_blocked_open_path("report.pdf"));
    assert_eq!(BLOCKED_OPEN_EXTENSIONS.len(), 49);
}

#[test]
fn validate_web_link_accepts_http_rejects_dangerous_schemes() {
    assert!(validate_web_link("https://example.com/a").is_ok());
    assert!(validate_web_link(" HTTP://example.com ").is_ok());
    assert!(validate_web_link("file:///etc/passwd").is_err());
    assert!(validate_web_link("javascript:alert(1)").is_err());
    assert!(validate_web_link("ms-settings:privacy").is_err());
    assert!(validate_web_link("https://user:pass@example.com").is_err());
    assert!(validate_web_link("https://user@example.com").is_err());
    assert!(validate_web_link("example.com").is_err());
}

/// A running command's output reaches the progress channel while it runs, not only
/// when it ends.
#[tokio::test]
async fn output_arrives_while_the_command_still_runs() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let shell = preferred_shell();
    let script = match shell {
        ShellKind::Pwsh | ShellKind::PowerShell => {
            "Write-Output first; Start-Sleep -Seconds 2; Write-Output second"
        }
        ShellKind::Cmd => "echo first && ping -n 3 127.0.0.1 > NUL && echo second",
        ShellKind::Sh => "echo first; sleep 2; echo second",
    };
    let (tx, mut rx) = tokio::sync::mpsc::channel::<Vec<u8>>(16);
    let run = run_bounded_with_progress(
        shell_command(shell, script, dir.path()),
        Duration::from_secs(30),
        Some(tx),
    );
    let watch = async {
        let mut first_seen = None;
        while let Some(chunk) = rx.recv().await {
            if first_seen.is_none() && String::from_utf8_lossy(&chunk).contains("first") {
                first_seen = Some(std::time::Instant::now());
            }
        }
        first_seen
    };
    let (out, first_seen) = tokio::join!(run, watch);
    let finished = std::time::Instant::now();
    let out = out?;
    assert!(String::from_utf8_lossy(&out.stdout).contains("second"));
    let first_seen = first_seen.ok_or("no progress arrived")?;
    assert!(
        finished.duration_since(first_seen) >= Duration::from_millis(800),
        "the first line arrived only at the end"
    );
    Ok(())
}

#[tokio::test]
async fn bounded_run_captures_output_kills_on_timeout() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let shell = preferred_shell();
    let cmd = shell_command(shell, "echo bistre", dir.path());
    let out = run_bounded(cmd, Duration::from_secs(30)).await?;
    assert!(String::from_utf8_lossy(&out.stdout).contains("bistre"));

    let sleeper = match shell {
        ShellKind::Pwsh | ShellKind::PowerShell => "Start-Sleep -Seconds 30",
        ShellKind::Cmd => "ping -n 30 127.0.0.1 > NUL",
        ShellKind::Sh => "sleep 30",
    };
    let started = std::time::Instant::now();
    let cmd = shell_command(shell, sleeper, dir.path());
    assert!(run_bounded(cmd, Duration::from_millis(300)).await.is_err());
    assert!(started.elapsed() < Duration::from_secs(15));
    Ok(())
}

#[test]
fn windows_app_exec_alias_detection_rejects_store_shims() {
    assert!(is_windows_app_exec_alias(Path::new(
        r"C:\Users\alice\AppData\Local\Microsoft\WindowsApps\pwsh.exe"
    )));
    assert!(is_windows_app_exec_alias(Path::new(
        r"C:\Program Files\WindowsApps\Microsoft.PowerShell_7.7.0.0_x64__8wekyb3d8bbwe\pwsh.exe"
    )));
    assert!(!is_windows_app_exec_alias(Path::new(
        r"C:\Program Files\PowerShell\7\pwsh.exe"
    )));
}

#[test]
fn shell_kind_metadata_matches_powershell_display_names() {
    assert_eq!(ShellKind::Pwsh.display_name(), "pwsh");
    assert_eq!(ShellKind::PowerShell.display_name(), "powershell");
    assert_eq!(ShellKind::Cmd.display_name(), "cmd");
    assert_eq!(ShellKind::Sh.display_name(), "sh");
    assert!(ShellKind::Pwsh.is_powershell());
    assert!(ShellKind::PowerShell.is_powershell());
    assert!(!ShellKind::Cmd.is_powershell());
    assert!(!ShellKind::Sh.is_powershell());
}

#[cfg(windows)]
#[test]
fn preferred_shell_windows_prefers_containable_powershell_over_cmd() {
    let shell = preferred_shell();
    assert!(
        shell.is_powershell(),
        "Windows should select containable pwsh or powershell over cmd, got {shell:?}"
    );
}

#[tokio::test]
async fn timeout_kills_grandchildren_before_they_outlive_the_shell()
-> Result<(), Box<dyn std::error::Error>> {
    let scratch = tempfile::tempdir()?;
    let marker = scratch.path().join("leaked.txt");
    let pid_file = scratch.path().join("grandchild.pid");
    let shell = preferred_shell();
    // The shell starts a grandchild that records its PID, then sleeps before writing `marker`.
    let script = match shell {
        ShellKind::Pwsh | ShellKind::PowerShell => format!(
            "$p = Start-Process -FilePath cmd.exe -ArgumentList '/C','ping -n 30 127.0.0.1 >NUL & echo leaked> \"{}\"' -PassThru -WindowStyle Hidden; [System.IO.File]::WriteAllText('{}', $p.Id.ToString()); $p.WaitForExit()",
            marker.display(),
            pid_file.display(),
        ),
        ShellKind::Cmd => format!(
            "powershell -NoProfile -Command \"[System.IO.File]::WriteAllText('{}', $PID.ToString()); Start-Sleep -Seconds 30; [System.IO.File]::WriteAllText('{}', 'leaked')\"",
            pid_file.display(),
            marker.display(),
        ),
        ShellKind::Sh => format!(
            "sh -c 'echo $$ > \"{}\"; sleep 30; echo leaked > \"{}\"'",
            pid_file.display(),
            marker.display(),
        ),
    };
    let timeout = if cfg!(windows) {
        Duration::from_secs(5)
    } else {
        Duration::from_millis(1500)
    };
    let timed_out = run_bounded(shell_command(shell, &script, scratch.path()), timeout).await;
    assert!(timed_out.is_err());
    let grandchild_pid: u32 = bistre_protocol::read_bounded_to_string(&pid_file, 16 * 1024 * 1024)?
        .trim()
        .parse()?;
    assert!(
        wait_for_process_exit(grandchild_pid, Duration::from_secs(2)).await,
        "grandchild process {grandchild_pid} outlived the timed-out shell"
    );
    assert!(
        std::fs::symlink_metadata(&marker).is_err(),
        "a grandchild outlived the timed-out shell"
    );
    Ok(())
}

#[cfg(windows)]
#[tokio::test]
async fn spawned_children_join_the_kill_on_close_job() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let mut cmd = shell_command(preferred_shell(), "ping -n 30 127.0.0.1 > NUL", dir.path());
    let spawned = spawn_contained(&mut cmd);
    assert!(spawned.is_ok());
    if let Ok((mut child, containment)) = spawned {
        let in_job = containment.holds(&child);
        assert!(containment.kill_tree());
        assert!(child.wait().await.is_ok());
        assert!(in_job);
    }
    Ok(())
}

#[cfg(unix)]
fn spawn_unix_sh(
    script: &str,
    io: Option<ContainedStdioConfig>,
) -> std::io::Result<(ContainedChild, ChildContainment)> {
    let mut cmd = no_window_command("/bin/sh");
    cmd.args(["-c", script]);
    match io {
        Some(cfg) => spawn_contained_with_stdio(&mut cmd, cfg),
        None => spawn_contained(&mut cmd),
    }
}

#[cfg(unix)]
#[tokio::test]
async fn unix_try_wait_reap_disarms_child_containment_drop()
-> Result<(), Box<dyn std::error::Error>> {
    let (mut child, containment) = spawn_unix_sh("exit 0", None)?;
    assert!(containment.is_armed());

    let deadline = std::time::Instant::now() + Duration::from_secs(5);
    let mut reaped_status = None;
    while std::time::Instant::now() < deadline {
        if let Some(status) = child.try_wait()? {
            reaped_status = Some(status);
            break;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    assert!(reaped_status.ok_or("child did not exit")?.success());
    assert!(!containment.is_armed());
    assert!(!containment.kill_tree());
    drop(containment);
    Ok(())
}

#[tokio::test]
async fn capture_pipe_enforces_byte_cap_drains_remaining_stream()
-> Result<(), Box<dyn std::error::Error>> {
    use tokio::io::AsyncReadExt as _;

    let tail = vec![b'z'; 32 * 1024];
    let mut reader = (&b"abcdef"[..]).chain(tail.as_slice());
    assert_eq!(
        capture_pipe(Some(&mut reader), None, 10).await?,
        b"abcdefzzzz"
    );
    assert_eq!(reader.read(&mut [0_u8; 1]).await?, 0);
    assert!(spawn_detached_with_env(Path::new("/nonexistent-bistre-exe"), &[], &[]).is_err());
    Ok(())
}

#[cfg(unix)]
#[tokio::test]
async fn contained_child_reports_real_pid_supports_start_kill_kill()
-> Result<(), Box<dyn std::error::Error>> {
    use tokio::io::AsyncReadExt as _;

    let (mut child, _guard) = spawn_unix_sh("echo $$", Some(ContainedStdioConfig::PIPED_OUTPUT))?;
    let observed_pid = child.id().ok_or("spawned child missing pid")?;
    let mut text = String::new();
    child
        .stdout
        .take()
        .ok_or("missing piped stdout")?
        .read_to_string(&mut text)
        .await?;
    let reported_pid: u32 = text.trim().parse()?;
    assert_eq!(observed_pid, reported_pid);
    assert!(reported_pid > 1);
    assert!(child.wait().await?.success());

    let (mut child_a, _guard_a) = spawn_unix_sh("sleep 30", None)?;
    child_a.start_kill()?;
    assert!(
        !tokio::time::timeout(Duration::from_secs(5), child_a.wait())
            .await??
            .success()
    );

    let (mut child_b, guard_b) = spawn_unix_sh("sleep 30", None)?;
    child_b.kill().await?;
    assert!(!guard_b.is_armed());
    assert!(child_b.try_wait()?.is_some());
    Ok(())
}

#[cfg(unix)]
async fn read_grandchild_pid(pid_file: &Path) -> Result<u32, Box<dyn std::error::Error>> {
    let deadline = std::time::Instant::now() + Duration::from_secs(5);
    loop {
        match bistre_protocol::read_bounded_to_string(pid_file, 1024) {
            Ok(text) if !text.trim().is_empty() => return Ok(text.trim().parse()?),
            Ok(_) | Err(_) if std::time::Instant::now() < deadline => {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
            Err(err) => return Err(err.into()),
            Ok(_) => return Err("grandchild pid file remained empty".into()),
        }
    }
}

#[cfg(unix)]
#[tokio::test]
async fn unix_wait_kills_surviving_grandchild_before_reaping_child()
-> Result<(), Box<dyn std::error::Error>> {
    let scratch = tempfile::tempdir()?;
    let pid_file = scratch.path().join("grandchild.pid");
    let marker = scratch.path().join("leaked.txt");
    let script = format!(
        "sh -c 'sleep 30; echo leaked > \"{}\"' >/dev/null 2>&1 & echo $! > \"{}\"; exit 0",
        marker.display(),
        pid_file.display(),
    );

    let (mut child, containment) = spawn_unix_sh(&script, None)?;
    let grandchild_pid = read_grandchild_pid(&pid_file).await?;
    let status = tokio::time::timeout(Duration::from_secs(5), child.wait()).await??;
    assert!(status.success());
    assert!(!containment.is_armed());
    assert!(
        wait_for_process_exit(grandchild_pid, Duration::from_secs(2)).await,
        "grandchild {grandchild_pid} survived ContainedChild::wait"
    );
    assert!(std::fs::symlink_metadata(&marker).is_err());
    Ok(())
}

#[cfg(unix)]
#[tokio::test]
async fn unix_try_wait_kills_surviving_grandchild_before_reaping_child()
-> Result<(), Box<dyn std::error::Error>> {
    let scratch = tempfile::tempdir()?;
    let pid_file = scratch.path().join("grandchild.pid");
    let marker = scratch.path().join("leaked.txt");
    let script = format!(
        "sh -c 'sleep 30; echo leaked > \"{}\"' >/dev/null 2>&1 & echo $! > \"{}\"; exit 0",
        marker.display(),
        pid_file.display(),
    );

    let (mut child, containment) = spawn_unix_sh(&script, None)?;
    let grandchild_pid = read_grandchild_pid(&pid_file).await?;

    let deadline = std::time::Instant::now() + Duration::from_secs(5);
    let mut status = None;
    while std::time::Instant::now() < deadline {
        if let Some(s) = child.try_wait()? {
            status = Some(s);
            break;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    assert!(status.ok_or("child did not exit")?.success());
    assert!(!containment.is_armed());
    assert!(
        wait_for_process_exit(grandchild_pid, Duration::from_secs(2)).await,
        "grandchild {grandchild_pid} survived ContainedChild::try_wait"
    );
    assert!(std::fs::symlink_metadata(&marker).is_err());
    Ok(())
}

#[cfg(feature = "desktop-host")]
async fn wait_for_process_exit(pid: u32, timeout: Duration) -> bool {
    let deadline = tokio::time::Instant::now() + timeout;
    loop {
        #[cfg(target_os = "linux")]
        let alive = process_is_alive(pid);
        #[cfg(not(target_os = "linux"))]
        let alive = process_is_alive(pid).await;
        if !alive {
            return true;
        }
        if tokio::time::Instant::now() >= deadline {
            return false;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
}

#[cfg(all(feature = "desktop-host", target_os = "linux"))]
fn process_is_alive(pid: u32) -> bool {
    let Ok(stat) = bistre_protocol::read_bounded_to_string(
        Path::new(&format!("/proc/{pid}/stat")),
        16 * 1024 * 1024,
    ) else {
        return false;
    };
    stat.rsplit_once(')')
        .and_then(|(_, rest)| rest.split_whitespace().next())
        .is_some_and(|state| state != "Z" && state != "X")
}

#[cfg(all(feature = "desktop-host", unix, not(target_os = "linux")))]
async fn process_is_alive(pid: u32) -> bool {
    let mut cmd = no_window_command("kill");
    cmd.args(["-0", &pid.to_string()]);
    run_bounded(cmd, Duration::from_secs(5))
        .await
        .is_ok_and(|out| out.status.success())
}

#[cfg(all(feature = "desktop-host", windows))]
async fn process_is_alive(pid: u32) -> bool {
    let mut cmd = no_window_command("tasklist");
    cmd.args(["/FI", &format!("PID eq {pid}"), "/NH"]);
    run_bounded(cmd, Duration::from_secs(5))
        .await
        .is_ok_and(|out| String::from_utf8_lossy(&out.stdout).contains(&pid.to_string()))
}

fn extract_quoted_tokens(section: &str, quote: char) -> std::collections::BTreeSet<String> {
    let mut out = std::collections::BTreeSet::new();
    let mut rest = section;
    while let Some((_, after)) = rest.split_once(quote) {
        let Some((raw_tok, tail)) = after.split_once(quote) else {
            break;
        };
        let tok = raw_tok.trim_start_matches('.');
        if !tok.is_empty() {
            out.insert(tok.to_ascii_lowercase());
        }
        rest = tail;
    }
    out
}

#[test]
fn blocked_open_extensions_match_across_rust_windows_dart_and_android()
-> Result<(), Box<dyn std::error::Error>> {
    const MAX_SOURCE_BYTES: usize = 512 * 1024;
    let repo_root = Path::new(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .and_then(Path::parent)
        .ok_or("missing workspace root")?;
    let rust_set: std::collections::BTreeSet<String> = BLOCKED_OPEN_EXTENSIONS
        .iter()
        .map(|s| (*s).to_owned())
        .collect();
    assert_eq!(rust_set.len(), 49);

    let win_src = bistre_protocol::read_bounded_to_string(
        &repo_root.join("apps/bistre_app/windows/runner/utils.cpp"),
        MAX_SOURCE_BYTES,
    )?;
    let win_block = win_src
        .split("kBlocked[] = {")
        .nth(1)
        .and_then(|s| s.split("};").next())
        .ok_or("missing kBlocked in utils.cpp")?;
    assert_eq!(
        extract_quoted_tokens(win_block, '"'),
        rust_set,
        "Windows C++ blocklist drift"
    );

    let dart_src = bistre_protocol::read_bounded_to_string(
        &repo_root.join("apps/bistre_app/lib/platform/host_bridge.dart"),
        MAX_SOURCE_BYTES,
    )?;
    let dart_block = dart_src
        .split("blockedOpenExtensions = <String>{")
        .nth(1)
        .and_then(|s| s.split("};").next())
        .ok_or("missing blockedOpenExtensions in host_bridge.dart")?;
    assert_eq!(
        extract_quoted_tokens(dart_block, '\''),
        rust_set,
        "Dart blocklist drift"
    );

    let android_src = bistre_protocol::read_bounded_to_string(
        &repo_root.join(
            "apps/bistre_app/android/app/src/main/kotlin/dev/bistre/bistre_app/ViewerFiles.kt",
        ),
        MAX_SOURCE_BYTES,
    )?;
    let android_block = android_src
        .split("BLOCKED_OPEN_EXTENSIONS: Set<String> = setOf(")
        .nth(1)
        .and_then(|s| s.split(')').next())
        .ok_or("missing BLOCKED_OPEN_EXTENSIONS in ViewerFiles.kt")?;
    assert_eq!(
        extract_quoted_tokens(android_block, '"'),
        rust_set,
        "Android Kotlin blocklist drift"
    );
    Ok(())
}
