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
    assert_ne!(a.as_ref().map(|j| j.handle), b.as_ref().map(|j| j.handle));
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
