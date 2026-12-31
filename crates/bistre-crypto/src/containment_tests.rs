#[cfg(windows)]
#[test]
fn crashing_child_exits_without_fault_dialog() {
    use windows_sys::Win32::System::JobObjects::{
        JOB_OBJECT_LIMIT_DIE_ON_UNHANDLED_EXCEPTION, JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
    };
    let flags = super::KillOnCloseJob::new().and_then(|j| j.limit_flags());
    let want = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE | JOB_OBJECT_LIMIT_DIE_ON_UNHANDLED_EXCEPTION;
    assert_eq!(flags.map(|f| f & want), Some(want), "{flags:?}");
}

#[cfg(windows)]
#[test]
fn job_objects_independent_reject_null_handles() {
    let a = super::KillOnCloseJob::new();
    let b = super::KillOnCloseJob::new();
    assert!(a.is_some() && b.is_some());
    assert_ne!(
        a.as_ref().map(super::KillOnCloseJob::handle_addr),
        b.as_ref().map(super::KillOnCloseJob::handle_addr)
    );
    assert!(a.is_some_and(|j| !j.assign(0) && j.terminate()));
}

#[cfg(windows)]
#[test]
fn job_object_applies_cpu_memory_limits() {
    use windows_sys::Win32::System::JobObjects::JOB_OBJECT_LIMIT_JOB_MEMORY;
    let job = super::KillOnCloseJob::with_resource_limits(25, 384 * 1024 * 1024);
    assert!(job.is_some());
    let flags = job.as_ref().and_then(super::KillOnCloseJob::limit_flags);
    assert_eq!(
        flags.map(|f| f & JOB_OBJECT_LIMIT_JOB_MEMORY),
        Some(JOB_OBJECT_LIMIT_JOB_MEMORY),
        "{flags:?}"
    );
}

#[cfg(windows)]
#[test]
fn spawn_contained_windows_process_fails_closed_on_job_assign_failure() -> std::io::Result<()> {
    use windows_sys::Win32::System::Threading::CREATE_NO_WINDOW;

    let dir = tempfile::tempdir()?;
    let marker = dir.path().join("resumed.txt");
    let job = super::KillOnCloseJob::with_active_process_limit(1)
        .ok_or_else(|| std::io::Error::other("failed to create limited job object"))?;

    #[expect(
        clippy::disallowed_methods,
        reason = "Unit test constructs std::process::Command inputs for spawn_contained_windows_process."
    )]
    let mut blocker_cmd = std::process::Command::new("cmd.exe");
    blocker_cmd.arg("/K");
    let blocker = super::spawn_contained_windows_process(
        &blocker_cmd,
        [true, false, false],
        CREATE_NO_WINDOW,
        &job,
    )?;

    #[expect(
        clippy::disallowed_methods,
        reason = "Unit test constructs std::process::Command inputs for spawn_contained_windows_process."
    )]
    let mut denied_cmd = std::process::Command::new("cmd.exe");
    denied_cmd.args(["/C", &format!("echo resumed > \"{}\"", marker.display())]);
    let failed = super::spawn_contained_windows_process(
        &denied_cmd,
        [false, false, false],
        CREATE_NO_WINDOW,
        &job,
    );

    assert!(job.terminate());
    let _status = blocker.wait_blocking()?;
    assert!(failed.is_err());
    assert!(
        std::fs::symlink_metadata(&marker).is_err(),
        "suspended process must never resume when job assignment fails"
    );
    Ok(())
}

#[cfg(unix)]
#[test]
fn unix_pgroup_guard_tracks_armed_disarms() {
    use std::sync::Arc;
    use std::sync::atomic::AtomicBool;

    let armed = Arc::new(AtomicBool::new(true));
    let guard = super::UnixProcessGroupGuard::new(std::process::id(), Arc::clone(&armed));
    assert!(guard.is_armed());
    guard.disarm();
    assert!(!guard.is_armed());
    assert!(!guard.kill_tree());
}

#[cfg(unix)]
#[test]
fn observe_unix_child_exited_rejects_reserved_pids_preserves_zombie() -> std::io::Result<()> {
    for invalid in [0, 1, u32::MAX] {
        let err = super::observe_unix_child_exited(invalid, false);
        assert_eq!(
            err.err().map(|e| e.kind()),
            Some(std::io::ErrorKind::InvalidInput)
        );
    }

    let pid = super::spawn_test_sleeper_pgroup()?;
    assert!(!super::observe_unix_child_exited(pid, false)?);
    assert!(super::kill_process_group(pid));
    assert!(super::observe_unix_child_exited(pid, true)?);
    // WNOWAIT must leave the zombie unreaped so waitpid still collects its signal.
    let sig = super::reap_test_child_signal(pid, false);
    assert_eq!(sig, Some(libc::SIGKILL));
    Ok(())
}

#[cfg(unix)]
#[test]
fn unix_pgroup_guard_kill_tree_terminates() -> std::io::Result<()> {
    use std::sync::Arc;
    use std::sync::atomic::AtomicBool;

    let pid = super::spawn_test_sleeper_pgroup()?;
    let armed = Arc::new(AtomicBool::new(true));
    let guard = super::UnixProcessGroupGuard::new(pid, armed);
    let killed = guard.kill_tree();
    let sig = super::reap_test_child_signal(pid, !killed);
    guard.disarm();
    assert!(killed);
    assert_eq!(sig, Some(libc::SIGKILL));
    Ok(())
}

#[cfg(unix)]
#[test]
fn unix_pgroup_guard_drop_kills_disarms() -> std::io::Result<()> {
    use std::sync::Arc;
    use std::sync::atomic::{AtomicBool, Ordering};

    let pid = super::spawn_test_sleeper_pgroup()?;
    let armed = Arc::new(AtomicBool::new(true));
    let guard = super::UnixProcessGroupGuard::new(pid, Arc::clone(&armed));
    drop(guard);
    let disarmed_by_drop = !armed.load(Ordering::Acquire);
    let sig = super::reap_test_child_signal(pid, !disarmed_by_drop);
    assert!(disarmed_by_drop);
    assert_eq!(sig, Some(libc::SIGKILL));
    Ok(())
}

#[cfg(all(unix, not(target_os = "android")))]
#[test]
fn spawn_detached_daemon_rejects_missing_path() -> std::io::Result<()> {
    let dir = tempfile::tempdir()?;
    let true_exe = ["/bin/true", "/usr/bin/true"]
        .into_iter()
        .map(std::path::Path::new)
        .find(|p| std::fs::File::open(p).is_ok());
    assert!(true_exe.is_some());
    if let Some(exe) = true_exe {
        assert!(super::spawn_detached_daemon(exe, dir.path()).is_ok());
    }
    let missing = dir.path().join("nonexistent-daemon-bin");
    assert!(super::spawn_detached_daemon(&missing, dir.path()).is_err());
    Ok(())
}

#[cfg(all(unix, not(target_os = "android")))]
#[test]
fn spawn_detached_daemon_detaches_pgroup_redirects_stdio_reaps() -> std::io::Result<()> {
    use std::io::Write;
    use std::os::unix::fs::PermissionsExt;
    use std::time::{Duration, Instant};

    let dir = tempfile::tempdir()?;
    let script_path = dir.path().join("probe.sh");
    let ready_path = dir.path().join("ready.txt");
    let exit_fifo = dir.path().join("exit.fifo");
    super::test_mkfifo(&exit_fifo)?;

    let script = "#!/bin/sh\nset -eu\nprintf '%s\\n' \"$$\" > \"$3/ready.tmp\"\nmv \"$3/ready.tmp\" \"$3/ready.txt\"\nread _line < \"$3/exit.fifo\" || true\n";
    let mut script_file = std::fs::File::create(&script_path)?;
    script_file.write_all(script.as_bytes())?;
    script_file.set_permissions(std::fs::Permissions::from_mode(0o755))?;
    drop(script_file);

    super::spawn_detached_daemon(&script_path, dir.path())?;

    let deadline = Instant::now() + Duration::from_secs(5);
    let child_pid: libc::pid_t = loop {
        match bistre_protocol::read_bounded_to_string(&ready_path, 16 * 1024 * 1024) {
            Ok(text) => {
                break text.trim().parse::<libc::pid_t>().map_err(|err| {
                    std::io::Error::new(std::io::ErrorKind::InvalidData, err.to_string())
                })?;
            }
            Err(err) if err.kind() == std::io::ErrorKind::NotFound && Instant::now() < deadline => {
                std::thread::yield_now();
            }
            Err(err) => return Err(err),
        }
    };

    let pgid = super::test_getpgid(child_pid)?;
    #[cfg(target_os = "linux")]
    let stdio_targets = [0_u8, 1, 2].map(|fd| {
        std::fs::read_link(format!("/proc/{child_pid}/fd/{fd}"))
            .map(|p| p == std::path::Path::new("/dev/null"))
    });

    // Unblock child exit before asserting so a failed check never leaks a running probe process.
    let mut gate = std::fs::OpenOptions::new().write(true).open(&exit_fifo)?;
    gate.write_all(b"go\n")?;
    drop(gate);

    let reap_deadline = Instant::now() + Duration::from_secs(5);
    let mut reaped = false;
    while Instant::now() < reap_deadline {
        if super::test_process_is_reaped(child_pid) {
            reaped = true;
            break;
        }
        std::thread::yield_now();
    }

    assert_eq!(pgid, child_pid, "child must lead its own process group");
    #[cfg(target_os = "linux")]
    for (fd, target) in stdio_targets.into_iter().enumerate() {
        assert!(
            target?,
            "child fd {fd} must be redirected to /dev/null in both debug and release builds"
        );
    }
    assert!(reaped, "bistre-daemon-reaper must reap detached child");
    Ok(())
}

#[cfg(all(unix, not(target_os = "android")))]
#[test]
fn spawn_detached_daemon_readiness_reports_ready_early_exit_timeout() -> std::io::Result<()> {
    use std::io::Write;
    use std::os::unix::fs::PermissionsExt;
    use std::time::{Duration, Instant};

    let dir = tempfile::tempdir()?;

    let write_script = |name: &str, body: &str| -> std::io::Result<std::path::PathBuf> {
        let path = dir.path().join(name);
        let mut f = std::fs::File::create(&path)?;
        f.write_all(body.as_bytes())?;
        f.set_permissions(std::fs::Permissions::from_mode(0o755))?;
        Ok(path)
    };

    // 1. Child writes '1' to --ready-fd (arg $5 is fd number 3) -> Ready.
    let ready_script = write_script(
        "ready.sh",
        "#!/bin/sh\nset -eu\n[ \"$4\" = \"--ready-fd\" ] && [ \"$5\" = \"3\" ]\nprintf '1' >&3\n",
    )?;
    let ready = super::spawn_detached_daemon_with_readiness(&ready_script, dir.path())?;
    assert_eq!(
        ready.wait_timeout(Duration::from_secs(3)),
        super::DaemonReadinessOutcome::Ready
    );

    // 2. Child exits immediately without writing -> ExitedEarly well under timeout.
    let exit_script = write_script("exit.sh", "#!/bin/sh\nexit 2\n")?;
    let started = Instant::now();
    let early = super::spawn_detached_daemon_with_readiness(&exit_script, dir.path())?;
    assert_eq!(
        early.wait_timeout(Duration::from_secs(3)),
        super::DaemonReadinessOutcome::ExitedEarly
    );
    assert!(started.elapsed() < Duration::from_secs(1));

    // 3. Child blocks without writing -> TimedOut, then unblocked via FIFO so it exits cleanly.
    let gate_fifo = dir.path().join("timeout.fifo");
    super::test_mkfifo(&gate_fifo)?;
    let stall_script = write_script(
        "stall.sh",
        "#!/bin/sh\nread _line < \"$3/timeout.fifo\" || true\n",
    )?;
    let stalled = super::spawn_detached_daemon_with_readiness(&stall_script, dir.path())?;
    let outcome = stalled.wait_timeout(Duration::from_millis(60));
    let mut gate = std::fs::OpenOptions::new().write(true).open(&gate_fifo)?;
    gate.write_all(b"go\n")?;
    drop(gate);
    assert_eq!(outcome, super::DaemonReadinessOutcome::TimedOut);
    Ok(())
}

#[cfg(unix)]
#[test]
fn kill_process_group_rejects_reserved_overflow_pgids() {
    assert!(!super::kill_process_group(0));
    assert!(!super::kill_process_group(1));
    assert!(!super::kill_process_group(u32::MAX));
}

#[cfg(all(unix, not(target_os = "android")))]
#[test]
fn spawn_detached_daemon_rejects_relative_empty_traversal_paths() -> std::io::Result<()> {
    use std::path::Path;

    let dir = tempfile::tempdir()?;
    let rel_err = super::spawn_detached_daemon(Path::new("relative/daemon"), dir.path());
    assert!(rel_err.is_err());
    assert_eq!(
        rel_err.as_ref().err().map(std::io::Error::kind),
        Some(std::io::ErrorKind::InvalidInput)
    );

    let empty_exe = super::spawn_detached_daemon(Path::new(""), dir.path());
    assert!(empty_exe.is_err());

    let empty_dir = super::spawn_detached_daemon(Path::new("/bin/true"), Path::new(""));
    assert!(empty_dir.is_err());

    let trav_exe = super::spawn_detached_daemon(Path::new("/tmp/../bin/true"), dir.path());
    assert_eq!(
        trav_exe.as_ref().err().map(std::io::Error::kind),
        Some(std::io::ErrorKind::PermissionDenied)
    );

    let trav_dir =
        super::spawn_detached_daemon(Path::new("/bin/true"), &dir.path().join("../escape"));
    assert_eq!(
        trav_dir.as_ref().err().map(std::io::Error::kind),
        Some(std::io::ErrorKind::PermissionDenied)
    );
    Ok(())
}

#[cfg(all(unix, not(target_os = "android")))]
#[test]
fn daemon_ready_notifier_rejects_stdio_negative_closed_fds() {
    for invalid_fd in [None, Some(-1), Some(0), Some(1), Some(2), Some(999_999)] {
        let mut notifier = super::DaemonReadyNotifier::from_raw_fd(invalid_fd);
        assert!(format!("{notifier:?}").contains("None"));
        notifier.notify();
    }
}
