//! Subagent profiles (`explore`, `verifier`, `worker`, and `.agents/agents/<name>.md`),
//! blind verifier hint stripping, and monotonic privilege attenuation (`4B-2`).

use std::collections::HashSet;
use std::io::Read as _;
use std::path::Path;

use bistre_crypto::fs_confinement::{ConfinedOpen, file_link_count, open_confined};
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, ThreadMode, TrustPreset};

use crate::tools::secret_paths::is_forbidden_secret_path;

/// Maximum nested subagent spawn depth (`parent = 0 -> child = 1 -> grandchild = 2`).
pub(crate) const MAX_SPAWN_DEPTH: u32 = 2;
/// Maximum bytes read from a custom `.agents/agents/<name>.md` profile file (`32 KiB`).
const MAX_PROFILE_BYTES: u64 = 32 * 1024;
/// Upper bound on steps for any custom subagent profile.
const MAX_CUSTOM_STEPS: u32 = 25;

/// Access mode requested by a subagent profile.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum SubagentAccess {
    ReadOnly,
    ReadWrite,
}

/// Workspace isolation mode requested by a subagent profile.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum SubagentIsolation {
    DirectWorkspace,
    Worktree,
}

/// Resolved subagent profile (built-in or `.agents/agents/<name>.md`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct SubagentProfile {
    pub(crate) name: String,
    pub(crate) access: SubagentAccess,
    pub(crate) isolation: SubagentIsolation,
    pub(crate) tools: Vec<String>,
    pub(crate) model: Option<String>,
    pub(crate) max_steps: u32,
    pub(crate) blind_verifier: bool,
    pub(crate) system_prompt: String,
}

/// Effective child capability set after monotonic attenuation against the parent.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct ChildCapabilities {
    pub(crate) read_only: bool,
    pub(crate) allowed_tools: Vec<String>,
    pub(crate) max_steps: u32,
    pub(crate) spawn_depth: u32,
}

/// Built-in read-only `explore` profile (`max_steps = 10`, direct workspace).
pub(crate) fn builtin_explore() -> SubagentProfile {
    SubagentProfile {
        name: "explore".to_owned(),
        access: SubagentAccess::ReadOnly,
        isolation: SubagentIsolation::DirectWorkspace,
        tools: vec![
            "fs_list".to_owned(),
            "glob".to_owned(),
            "grep".to_owned(),
            "read".to_owned(),
        ],
        model: None,
        max_steps: 10,
        blind_verifier: false,
        system_prompt: "You are a read-only explore subagent. Investigate the workspace using only \
            your read tools and return a concise, factual summary naming exact file paths and lines."
            .to_owned(),
    }
}

/// Built-in blind read-only `verifier` profile (`max_steps = 10`, strips parent solution hints).
pub(crate) fn builtin_verifier() -> SubagentProfile {
    SubagentProfile {
        name: "verifier".to_owned(),
        access: SubagentAccess::ReadOnly,
        isolation: SubagentIsolation::DirectWorkspace,
        tools: vec![
            "fs_list".to_owned(),
            "glob".to_owned(),
            "grep".to_owned(),
            "read".to_owned(),
        ],
        model: None,
        max_steps: 10,
        blind_verifier: true,
        system_prompt:
            "You are an independent read-only verifier. Inspect ONLY the claimed defect \
            or security issue against the named files without assuming any proposed fix is right. \
            Report confirmed or refuted with exact file paths and line numbers."
                .to_owned(),
    }
}

/// Built-in `worker` profile (`read_write`, isolated worktree, `max_steps = 25`).
pub(crate) fn builtin_worker() -> SubagentProfile {
    SubagentProfile {
        name: "worker".to_owned(),
        access: SubagentAccess::ReadWrite,
        isolation: SubagentIsolation::Worktree,
        tools: vec![
            "fs_list".to_owned(),
            "glob".to_owned(),
            "grep".to_owned(),
            "read".to_owned(),
            "edit".to_owned(),
            "write".to_owned(),
            "fs_multi_edit".to_owned(),
            "shell".to_owned(),
        ],
        model: None,
        max_steps: 25,
        blind_verifier: false,
        system_prompt:
            "You are an isolated worker subagent running in your own workspace worktree. \
            Implement the requested change carefully, run targeted tests or checks if allowed, and \
            report a concise factual summary of edits and verification results."
                .to_owned(),
    }
}

/// Validates a custom subagent profile slug (`[a-z0-9-]`, 1..=64 chars).
fn is_valid_profile_slug(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 64
        && name
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
}

/// Loads a built-in profile (`explore`, `verifier`, `worker`) or a custom
/// `.agents/agents/<name>.md` definition confined inside `workspace_root`.
pub(crate) fn load_subagent_profile(
    name: &str,
    workspace_root: Option<&Path>,
) -> BistreResult<SubagentProfile> {
    let trimmed = name.trim();
    match trimmed {
        "" | "explore" => return Ok(builtin_explore()),
        "verifier" => return Ok(builtin_verifier()),
        "worker" => return Ok(builtin_worker()),
        _ => {}
    }
    if !is_valid_profile_slug(trimmed) {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "invalid_subagent_profile",
        ));
    }
    let Some(root) = workspace_root else {
        return Err(BistreError::with_detail(
            DiagnosticKey::StorageNotFound,
            "subagent_profile_no_workspace",
        ));
    };
    let rel = Path::new(".agents")
        .join("agents")
        .join(format!("{trimmed}.md"));
    let rel_str = rel.to_string_lossy().replace('\\', "/");
    if is_forbidden_secret_path(&rel_str) {
        return Err(BistreError::with_detail(
            DiagnosticKey::ToolPathDenied,
            "subagent_profile_forbidden",
        ));
    }
    let (file, _) = open_confined(root, &rel, ConfinedOpen::Read).map_err(|_| {
        BistreError::with_detail(DiagnosticKey::StorageNotFound, "subagent_profile_not_found")
    })?;
    let meta = file.metadata().map_err(|_| {
        BistreError::with_detail(DiagnosticKey::StorageIoError, "subagent_profile_meta")
    })?;
    if !meta.is_file() || !file_link_count(&file).is_ok_and(|n| n <= 1) {
        return Err(BistreError::with_detail(
            DiagnosticKey::ToolPathDenied,
            "subagent_profile_not_regular",
        ));
    }
    let mut raw = Vec::new();
    file.take(MAX_PROFILE_BYTES)
        .read_to_end(&mut raw)
        .map_err(|_| {
            BistreError::with_detail(DiagnosticKey::StorageIoError, "subagent_profile_read")
        })?;
    let text = String::from_utf8_lossy(&raw).into_owned();
    Ok(parse_custom_profile_markdown(trimmed, &text))
}

fn parse_custom_profile_markdown(slug: &str, raw: &str) -> SubagentProfile {
    let mut profile = builtin_explore();
    slug.clone_into(&mut profile.name);
    let trimmed = raw.trim_start_matches('\u{feff}');
    let Some(rest) = trimmed
        .strip_prefix("---\n")
        .or_else(|| trimmed.strip_prefix("---\r\n"))
    else {
        if !trimmed.trim().is_empty() {
            trimmed.trim().clone_into(&mut profile.system_prompt);
        }
        return profile;
    };
    let mut frontmatter = Vec::new();
    let mut body_lines = Vec::new();
    let mut in_body = false;
    for line in rest.lines() {
        if !in_body && line.trim() == "---" {
            in_body = true;
            continue;
        }
        if in_body {
            body_lines.push(line);
        } else {
            frontmatter.push(line);
        }
    }
    apply_profile_frontmatter(&mut profile, &frontmatter);
    let body = body_lines.join("\n").trim().to_owned();
    if !body.is_empty() {
        profile.system_prompt = body;
    }
    profile
}

fn apply_profile_frontmatter(profile: &mut SubagentProfile, lines: &[&str]) {
    for line in lines {
        let Some((k, v)) = line.split_once(':') else {
            continue;
        };
        let key = k.trim().to_ascii_lowercase();
        let val = v.trim().trim_matches('"').trim_matches('\'');
        match key.as_str() {
            "access" => {
                if val.eq_ignore_ascii_case("read_write") {
                    profile.access = SubagentAccess::ReadWrite;
                } else {
                    profile.access = SubagentAccess::ReadOnly;
                }
            }
            "isolation" => {
                if val.eq_ignore_ascii_case("worktree") {
                    profile.isolation = SubagentIsolation::Worktree;
                } else {
                    profile.isolation = SubagentIsolation::DirectWorkspace;
                }
            }
            "tools" => {
                let parsed: Vec<String> = val
                    .trim_matches(['[', ']'])
                    .split(',')
                    .map(|s| s.trim().trim_matches('"').trim_matches('\'').to_owned())
                    .filter(|s| !s.is_empty())
                    .collect();
                if !parsed.is_empty() {
                    profile.tools = parsed;
                }
            }
            "model" if !val.is_empty() => profile.model = Some(val.to_owned()),
            "max_steps" => {
                if let Ok(steps) = val.parse::<u32>() {
                    profile.max_steps = steps.clamp(1, MAX_CUSTOM_STEPS);
                }
            }
            "blind" | "blind_verifier" => {
                profile.blind_verifier = val.eq_ignore_ascii_case("true");
            }
            _ => {}
        }
    }
}

/// Computes monotonic privilege attenuation `intersect(parent_caps, child_profile_caps)`:
/// - Read-only / `Ask` / `Plan` parents fail fast pre-spawn on `read_write` children.
/// - Enforces `parent_spawn_depth + 1 <= MAX_SPAWN_DEPTH`.
/// - Child tools are strictly intersected with parent's enabled tool names.
pub(crate) fn attenuate_capabilities(
    parent_read_only: bool,
    parent_mode: ThreadMode,
    parent_trust: TrustPreset,
    parent_tools: &[String],
    parent_spawn_depth: u32,
    profile: &SubagentProfile,
) -> BistreResult<ChildCapabilities> {
    let next_depth = parent_spawn_depth.saturating_add(1);
    if next_depth > MAX_SPAWN_DEPTH {
        return Err(BistreError::with_detail(
            DiagnosticKey::ToolTierBlocked,
            "subagent_depth_exceeded",
        ));
    }
    let parent_is_read_only =
        parent_read_only || parent_mode == ThreadMode::Plan || parent_trust == TrustPreset::Off;
    if parent_is_read_only && profile.access == SubagentAccess::ReadWrite {
        return Err(BistreError::with_detail(
            DiagnosticKey::ToolTierBlocked,
            "read_only_parent_cannot_spawn_writer",
        ));
    }
    let parent_set: HashSet<&str> = parent_tools.iter().map(String::as_str).collect();
    let allowed_tools: Vec<String> = profile
        .tools
        .iter()
        .filter(|tool| parent_set.contains(tool.as_str()))
        .cloned()
        .collect();
    Ok(ChildCapabilities {
        read_only: parent_is_read_only || profile.access == SubagentAccess::ReadOnly,
        allowed_tools,
        max_steps: profile.max_steps.clamp(1, MAX_CUSTOM_STEPS),
        spawn_depth: next_depth,
    })
}

/// Strips parent solution/payload hints from a blind `verifier` task, retaining only the
/// defect/security claim and target file paths.
#[must_use]
pub(crate) fn sanitize_blind_verifier_prompt(claim: &str, target_paths: &[String]) -> String {
    let mut cleaned_lines = Vec::new();
    for line in claim.lines() {
        let lower = line.trim().to_ascii_lowercase();
        if lower.starts_with("proposed fix:")
            || lower.starts_with("solution:")
            || lower.starts_with("patch:")
            || lower.starts_with("diff --git")
            || lower.starts_with("```diff")
            || lower.starts_with("payload:")
        {
            break;
        }
        cleaned_lines.push(line.trim_end());
    }
    let claim_body = cleaned_lines.join("\n").trim().to_owned();
    if target_paths.is_empty() {
        format!("Claim to verify independently:\n{claim_body}")
    } else {
        format!(
            "Claim to verify independently:\n{claim_body}\n\nTarget files:\n{}",
            target_paths
                .iter()
                .map(|p| format!("- {}", p.trim()))
                .collect::<Vec<_>>()
                .join("\n")
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn read_only_parent_fails_fast_on_read_write_worker() {
        let worker = builtin_worker();
        let parent_tools = vec!["read".to_owned(), "edit".to_owned(), "shell".to_owned()];
        let res = attenuate_capabilities(
            false,
            ThreadMode::Plan,
            TrustPreset::GuidedCraft,
            &parent_tools,
            0,
            &worker,
        );
        assert!(matches!(
            res,
            Err(ref err) if err.detail_code.as_deref() == Some("read_only_parent_cannot_spawn_writer")
        ));
    }

    #[test]
    fn attenuation_intersects_tools_and_enforces_depth_cap() -> BistreResult<()> {
        let worker = builtin_worker();
        let parent_tools = vec!["read".to_owned(), "grep".to_owned(), "edit".to_owned()];
        let caps = attenuate_capabilities(
            false,
            ThreadMode::Act,
            TrustPreset::GuidedCraft,
            &parent_tools,
            0,
            &worker,
        )?;
        assert!(!caps.read_only);
        assert_eq!(caps.allowed_tools, vec!["grep", "read", "edit"]);
        assert_eq!(caps.spawn_depth, 1);

        let depth_res = attenuate_capabilities(
            false,
            ThreadMode::Act,
            TrustPreset::GuidedCraft,
            &parent_tools,
            MAX_SPAWN_DEPTH,
            &builtin_explore(),
        );
        assert!(matches!(
            depth_res,
            Err(ref err) if err.detail_code.as_deref() == Some("subagent_depth_exceeded")
        ));
        Ok(())
    }

    #[test]
    fn custom_profile_parses_frontmatter_confined_and_blind_verifier_strips_hints()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempdir()?;
        let agents_dir = dir.path().join(".agents").join("agents");
        std::fs::create_dir_all(&agents_dir)?;
        bistre_protocol::atomic_write_bytes_private(
            &agents_dir.join("auditor.md"),
            b"---\naccess: read_only\nisolation: direct\ntools: [read, grep]\nmax_steps: 6\nblind_verifier: true\n---\nCheck invariants.",
        )?;

        let prof = load_subagent_profile("auditor", Some(dir.path()))?;
        assert_eq!(prof.access, SubagentAccess::ReadOnly);
        assert_eq!(prof.tools, vec!["read", "grep"]);
        assert_eq!(prof.max_steps, 6);
        assert!(prof.blind_verifier);
        assert_eq!(prof.system_prompt, "Check invariants.");

        let prompt = sanitize_blind_verifier_prompt(
            "SQL injection in query builder\nProposed fix: use bind params\n+safe()",
            &["src/db.rs".to_owned()],
        );
        assert!(prompt.contains("SQL injection"));
        assert!(!prompt.contains("Proposed fix"));
        assert!(prompt.contains("- src/db.rs"));
        Ok(())
    }
}
