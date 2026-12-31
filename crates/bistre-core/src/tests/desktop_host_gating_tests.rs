//! Structural guardrails ensuring desktop-only subsystems remain gated behind
//! `#[cfg(feature = "desktop-host")]` so Android `bistre-ffi --no-default-features
//! --features in-process-engine` builds never pull them back in.

use std::path::Path;

fn read_src(rel: &str) -> Result<String, std::io::Error> {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join(rel);
    bistre_protocol::read_bounded_to_string(&path, 16 * 1024 * 1024)
}

fn assert_preceded_by_desktop_host_cfg(file_rel: &str, needle: &str) -> Result<(), std::io::Error> {
    let src = read_src(file_rel)?;
    let lines: Vec<&str> = src.lines().collect();
    let idx = lines.iter().position(|line| line.trim() == needle);
    assert!(idx.is_some(), "expected `{needle}` in {file_rel}");
    if let Some(idx) = idx {
        let window_start = idx.saturating_sub(3);
        let has_cfg = lines.get(window_start..idx).is_some_and(|slice| {
            slice
                .iter()
                .any(|l| l.trim() == r#"#[cfg(feature = "desktop-host")]"#)
        });
        assert!(
            has_cfg,
            "`{needle}` in {file_rel}:{} must be gated by #[cfg(feature = \"desktop-host\")]",
            idx + 1
        );
    }
    Ok(())
}

#[test]
fn desktop_only_agent_modules_remain_gated() -> Result<(), std::io::Error> {
    for decl in [
        "pub(crate) mod bg_task_io;",
        "pub(crate) mod bg_tasks;",
        "pub mod cron;",
        "pub mod shell_exec;",
        "pub(crate) mod tool_prefetch;",
    ] {
        assert_preceded_by_desktop_host_cfg("src/agent/mod.rs", decl)?;
    }
    assert_preceded_by_desktop_host_cfg(
        "src/agent/agent_approvals.rs",
        r#"#[path = "agent_approvals_hooks.rs"]"#,
    )?;
    Ok(())
}

#[test]
fn desktop_only_tool_modules_remain_gated() -> Result<(), std::io::Error> {
    for decl in [
        "pub(crate) mod diff;",
        "pub(crate) mod fs_tools;",
        "pub(crate) mod glob;",
        "mod read_edit;",
        "pub(crate) mod rewind;",
        "pub mod rules;",
        "mod search;",
        "pub(crate) mod shell_progress;",
        "pub(crate) mod speculative_edit;",
        "pub(crate) mod walker;",
    ] {
        assert_preceded_by_desktop_host_cfg("src/tools/mod.rs", decl)?;
    }
    Ok(())
}

#[test]
fn desktop_only_engine_reexports_services_remain_gated() -> Result<(), std::io::Error> {
    for decl in [
        "pub use agent::bg_tasks::{BackgroundTaskManager, ShellLaunchMode};",
        "pub use agent::cron;",
        "pub use agent::reactive_wakeup::dispatch_task_control;",
        "pub use agent::shell_exec;",
        "pub use tools::rules;",
        "pub(crate) use agent::bg_tasks;",
        "pub(crate) use mcp::mcp_stdio;",
        "pub(crate) use tools::{fs_tools, shell_progress};",
    ] {
        assert_preceded_by_desktop_host_cfg("src/lib.rs", decl)?;
    }
    for field in [
        "pub(crate) read_ledger: Arc<crate::tools::ReadLedger>,",
        "pub(crate) bg_tasks: Arc<crate::bg_tasks::BackgroundTaskManager>,",
    ] {
        assert_preceded_by_desktop_host_cfg("src/context/turn_context.rs", field)?;
    }
    Ok(())
}

#[test]
fn bistre_ffi_keeps_bistre_core_default_features_disabled() -> Result<(), std::io::Error> {
    let ffi_toml = read_src("../bistre-ffi/Cargo.toml")?;
    assert!(
        ffi_toml.contains(
            "bistre-core = { workspace = true, optional = true, default-features = false }"
        ),
        "bistre-ffi must keep default-features = false on bistre-core so Android omits desktop-host and replay-harness"
    );
    Ok(())
}

#[test]
fn bistre_daemon_keeps_bistre_core_default_features_disabled() -> Result<(), std::io::Error> {
    let daemon_toml = read_src("../bistre-daemon/Cargo.toml")?;
    assert!(
        daemon_toml.contains(
            r#"bistre-core = { workspace = true, default-features = false, features = ["daemon-server", "desktop-host"] }"#
        ),
        "bistre-daemon must keep default-features = false on bistre-core so production builds omit replay-harness"
    );
    Ok(())
}
