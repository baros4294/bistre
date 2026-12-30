//! Progressive-disclosure `SKILL.md` frontmatter indexer and `AGENTS.md` workspace discovery.
//!
//! Only lightweight YAML frontmatter (`name` + `description`) is indexed at startup so context
//! stays tiny; full `SKILL.md` instructions load strictly on demand when activated. Every read is
//! handle-confined to the target directory, refuses symlinks/junctions/hardlinks, enforces
//! `is_forbidden_secret_path`, and bounds bytes with `Read::take` (`3D-P0-1` / `D1-01`).

use bistre_protocol::ThinDeserialize;
use serde::Serialize;

mod discovery;
mod dispatch;
mod frontmatter;
mod fs;
#[cfg(test)]
mod tests;

/// Compact metadata entry indexed from `SKILL.md` YAML frontmatter.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, ThinDeserialize)]
pub struct SkillIndexEntry {
    pub name: String,
    pub description: String,
    pub path: String,
}

pub use discovery::discover_skills_in;
#[cfg(feature = "desktop-host")]
pub use discovery::{
    discover_user_global_skills, discover_workspace_instructions, discover_workspace_skills,
};
pub use fs::load_skill_body;

#[cfg(feature = "desktop-host")]
pub(crate) use discovery::user_global_has_any_skills;
pub(crate) use discovery::{discover_skills_for_thread, load_skill_body_for_thread};
#[cfg(feature = "desktop-host")]
pub(crate) use dispatch::{build_skills_index_section, dispatch_skill_load};
pub(crate) use dispatch::{list_skills_state_entries, set_skill_enabled_state};
pub(crate) use frontmatter::parse_skill_frontmatter;
#[cfg(test)]
pub(crate) use frontmatter::{MAX_SKILL_DESCRIPTION_BYTES, MAX_SKILL_NAME_BYTES};
#[cfg(feature = "desktop-host")]
pub(crate) use fs::{MAX_INSTRUCTION_READ_BYTES, has_reparse_component, read_confined_utf8_capped};
