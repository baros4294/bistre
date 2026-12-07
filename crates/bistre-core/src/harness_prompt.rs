//! Built-in agent harness system prompt (Spec 04).
//!
//! Prompt text follows `AGENTS.md` §5: one bullet per rule, objective triggers, and a unit test
//! verifying the recorded output across modes and tool settings.

use std::path::PathBuf;

use bistre_protocol::ThreadMode;

use crate::process_util::ShellKind;

/// Builds the concise built-in harness system prompt injected when workspace tools are active.
#[must_use]
pub(crate) fn build_harness_prompt(
    mode: ThreadMode,
    workspace_roots: &[PathBuf],
    shell: ShellKind,
    todo_enabled: bool,
) -> String {
    let mut out = String::with_capacity(1024);
    out.push_str("[Agent environment]\n- Host OS: ");
    out.push_str(std::env::consts::OS);
    out.push_str("\n- Active shell: ");
    out.push_str(shell.display_name());
    out.push_str("\n- Mode: ");
    out.push_str(mode.as_str());
    out.push('\n');
    if !workspace_roots.is_empty() {
        let joined = workspace_roots
            .iter()
            .map(|p| p.display().to_string())
            .collect::<Vec<_>>()
            .join(", ");
        out.push_str("- Bound workspace roots: ");
        out.push_str(&joined);
        out.push('\n');
    }
    out.push_str(
        "\n[Agent rules]\n\
         - Call `read` on a file before calling `edit` or `fs_write` on it.\n\
         - Use `read`, `grep`, `glob`, `edit`, `fs_write`, and `fs_multi_edit` instead of `shell` for reading, searching, and editing files; keep `shell` for builds, tests, git, and commands without a dedicated tool.\n",
    );
    if todo_enabled {
        out.push_str(
            "- For any task requiring 3 or more steps or edits across 2 or more files, call `todo_write` before the first edit to record the plan, keep at most one item `in_progress` at a time, mark each item `completed` immediately after verifying it, and always send the complete item list because `todo_write` replaces the checklist.\n",
        );
    }
    out.push_str(
        "- When `shell` promotes a long command to a background task, end your turn instead of polling with `task_control`; Bistre wakes you when the command exits.\n\
         - When blocked by a failed check or missing prerequisite, report the exact command output or missing requirement instead of guessing.\n",
    );
    if mode == ThreadMode::Plan {
        out.push_str(
            "- Plan mode is active: inspect the workspace and write a concrete plan without modifying files.\n",
        );
    }
    out.trim_end().to_owned()
}

#[cfg(test)]
mod tests {
    use std::path::PathBuf;

    use bistre_protocol::{ThreadMode, TrustPreset};
    use bistre_storage::StorageHandle;

    use super::build_harness_prompt;
    use crate::agent_context::append_agent_prompt_context;
    use crate::process_util::ShellKind;

    #[test]
    fn harness_prompt_includes_environment_tools_and_objective_todo_rules() {
        let roots = vec![PathBuf::from("C:/work/repo")];
        let prompt = build_harness_prompt(ThreadMode::Code, &roots, ShellKind::Pwsh, true);
        assert!(prompt.contains(std::env::consts::OS), "{prompt}");
        assert!(prompt.contains("Active shell: pwsh"), "{prompt}");
        assert!(prompt.contains("Mode: code"), "{prompt}");
        assert!(prompt.contains("C:/work/repo"), "{prompt}");
        assert!(
            prompt.contains("Call `read` on a file before calling `edit`"),
            "{prompt}"
        );
        assert!(prompt.contains("3 or more steps"), "{prompt}");
        assert!(
            prompt.contains("at most one item `in_progress`"),
            "{prompt}"
        );
        assert!(!prompt.contains("Plan mode is active"), "{prompt}");

        let no_todo = build_harness_prompt(ThreadMode::Plan, &roots, ShellKind::Sh, false);
        assert!(no_todo.contains("Active shell: sh"), "{no_todo}");
        assert!(!no_todo.contains("todo_write"), "{no_todo}");
        assert!(no_todo.contains("Plan mode is active"), "{no_todo}");
    }

    #[test]
    fn append_agent_prompt_context_injects_harness_prompt_only_when_tools_active()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("harness.sqlite"))?;
        let thread = storage.create_thread(None, "code", ThreadMode::Code, None, None)?;

        let mut settings = storage.load_settings()?;
        settings.trust_preset = TrustPreset::Strict;
        storage.save_settings(settings)?;

        // Without a bound workspace (and no explicit todo_write override), no harness prompt is added.
        let mut no_ws_prompt = "User prompt.".to_owned();
        append_agent_prompt_context(&storage, &thread.id, ThreadMode::Code, &mut no_ws_prompt);
        assert_eq!(no_ws_prompt, "User prompt.");

        // Bind a workspace root: now workspace tools and todo_write are active.
        storage.set_kv_meta(
            "agent.workspace_root".to_owned(),
            dir.path().display().to_string(),
        )?;

        let mut code_prompt = "User prompt.".to_owned();
        append_agent_prompt_context(&storage, &thread.id, ThreadMode::Code, &mut code_prompt);
        assert!(code_prompt.contains("[Agent environment]"), "{code_prompt}");
        assert!(code_prompt.contains("[Agent rules]"), "{code_prompt}");
        assert!(code_prompt.contains("todo_write"), "{code_prompt}");

        let mut write_prompt = "User prompt.".to_owned();
        append_agent_prompt_context(&storage, &thread.id, ThreadMode::Write, &mut write_prompt);
        assert_eq!(write_prompt, "User prompt.");

        let mut off_settings = storage.load_settings()?;
        off_settings.trust_preset = TrustPreset::Off;
        storage.save_settings(off_settings)?;
        let mut off_prompt = "User prompt.".to_owned();
        append_agent_prompt_context(&storage, &thread.id, ThreadMode::Code, &mut off_prompt);
        assert!(!off_prompt.contains("[Agent environment]"), "{off_prompt}");
        Ok(())
    }
}
