use super::*;

#[test]
fn daemon_runtime_bounds_workers() -> std::io::Result<()> {
    assert_eq!(DAEMON_RUNTIME_LIMITS, (2, 8, Duration::from_secs(2)));
    let rt = build_daemon_runtime()?;
    let val = rt.block_on(async { spawn_blocking_erased(|| 42_u32).await });
    assert!(matches!(val, Ok(42)));
    Ok(())
}
