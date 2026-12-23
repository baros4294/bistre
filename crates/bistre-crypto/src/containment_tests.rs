#[cfg(windows)]
#[test]
fn a_crashing_child_dies_instead_of_showing_a_fault_dialog() {
    use windows_sys::Win32::System::JobObjects::{
        JOB_OBJECT_LIMIT_DIE_ON_UNHANDLED_EXCEPTION, JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
    };
    let flags = super::KillOnCloseJob::new().and_then(|j| j.limit_flags());
    let want = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE | JOB_OBJECT_LIMIT_DIE_ON_UNHANDLED_EXCEPTION;
    assert_eq!(flags.map(|f| f & want), Some(want), "{flags:?}");
}

#[cfg(windows)]
#[test]
fn job_objects_are_independent_and_reject_null_handles() {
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
fn job_object_applies_cpu_and_memory_resource_limits() {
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

#[cfg(unix)]
#[test]
fn unix_process_group_guard_tracks_armed_state_and_disarms_cleanly() {
    use std::sync::Arc;
    use std::sync::atomic::AtomicBool;

    let armed = Arc::new(AtomicBool::new(true));
    let guard = super::UnixProcessGroupGuard::new(std::process::id(), Arc::clone(&armed));
    assert!(guard.is_armed());
    #[cfg(target_os = "linux")]
    assert!(guard.has_pidfd());
    guard.disarm();
    assert!(!guard.is_armed());
    assert!(!guard.kill_tree());
}

#[cfg(target_os = "linux")]
#[test]
fn try_open_pidfd_rejects_reserved_pids_and_opens_current_process() {
    assert!(super::try_open_pidfd(0).is_none());
    assert!(super::try_open_pidfd(1).is_none());
    assert!(super::try_open_pidfd(u32::MAX).is_none());
    assert!(super::try_open_pidfd(std::process::id()).is_some());
}

#[cfg(unix)]
#[test]
fn unix_process_group_guard_kill_tree_terminates_armed_process_group() -> std::io::Result<()> {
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
fn unix_process_group_guard_drop_kills_armed_process_group_and_disarms() -> std::io::Result<()> {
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
fn spawn_detached_daemon_launches_executable_and_rejects_missing_path() -> std::io::Result<()> {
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
