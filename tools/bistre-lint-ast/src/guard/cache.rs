//! Incremental file-metadata cache (`target/.bistre-guard-cache.json`) for warm `<= 150ms` runs.
//!
//! Invalidated automatically when the cache schema version, binary mtime/size, or
//! `.guard/policy.lock.json` SHA-256 changes.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use crate::Finding;
use crate::guard::fs_util::{atomic_write_bytes, file_stat_key, path_is_dir, read_string_opt};

const CACHE_SCHEMA_VERSION: u32 = 2;
const CACHE_REL_PATH: &str = "target/.bistre-guard-cache.json";

/// Cached single-file scan output keyed by `(size, mtime_nanos)`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub(crate) struct CachedFileEntry {
    pub(crate) size: u64,
    pub(crate) mtime_nanos: u128,
    pub(crate) sha256: Option<String>,
    pub(crate) sloc: Option<usize>,
    pub(crate) prod_sloc: Option<usize>,
    pub(crate) is_barrel: bool,
    pub(crate) is_part_of: bool,
    pub(crate) font_bytes: usize,
    pub(crate) folio_lines: usize,
    pub(crate) single_file_findings: Vec<Finding>,
    pub(crate) rust_prod_silencing: Vec<Finding>,
    pub(crate) raw_hygiene_hits: BTreeMap<String, Vec<Finding>>,
    pub(crate) ast_mod_decls: Vec<(String, bool)>,
    pub(crate) ast_is_test: Option<bool>,
    pub(crate) ast_findings: Vec<Finding>,
    #[serde(default)]
    pub(crate) ident_naming_hits: Vec<Finding>,
}

/// On-disk incremental cache serialized into `target/.bistre-guard-cache.json`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub(crate) struct GuardCache {
    pub(crate) schema_version: u32,
    pub(crate) binary_len: u64,
    pub(crate) binary_mtime_nanos: u128,
    pub(crate) policy_lock_sha256: String,
    pub(crate) entries: BTreeMap<String, CachedFileEntry>,
}

impl GuardCache {
    pub(crate) fn empty(policy_lock_sha256: String) -> Self {
        let (binary_len, binary_mtime_nanos) = current_binary_fingerprint();
        Self {
            schema_version: CACHE_SCHEMA_VERSION,
            binary_len,
            binary_mtime_nanos,
            policy_lock_sha256,
            entries: BTreeMap::new(),
        }
    }

    pub(crate) fn load(repo_root: &Path, policy_lock_sha256: &str) -> Self {
        let path = cache_file_path(repo_root);
        let Some(raw) = read_string_opt(&path) else {
            return Self::empty(policy_lock_sha256.to_owned());
        };
        let parsed: Self = match serde_json::from_str(&raw) {
            Ok(c) => c,
            Err(_) => return Self::empty(policy_lock_sha256.to_owned()),
        };
        let (binary_len, binary_mtime_nanos) = current_binary_fingerprint();
        if parsed.schema_version != CACHE_SCHEMA_VERSION
            || parsed.binary_len != binary_len
            || parsed.binary_mtime_nanos != binary_mtime_nanos
            || parsed.policy_lock_sha256 != policy_lock_sha256
        {
            return Self::empty(policy_lock_sha256.to_owned());
        }
        parsed
    }

    pub(crate) fn save(&self, repo_root: &Path) {
        if !path_is_dir(&repo_root.join("target")) {
            return;
        }
        let Ok(encoded) = serde_json::to_vec(self) else {
            return;
        };
        let path = cache_file_path(repo_root);
        if atomic_write_bytes(&path, &encoded).is_err() {
            // Cache persistence is best-effort and must never fail a guard run.
        }
    }

    pub(crate) fn lookup(
        &self,
        rel: &str,
        size: u64,
        mtime_nanos: u128,
    ) -> Option<&CachedFileEntry> {
        let entry = self.entries.get(rel)?;
        if entry.size == size && entry.mtime_nanos == mtime_nanos {
            Some(entry)
        } else {
            None
        }
    }
}

fn cache_file_path(repo_root: &Path) -> PathBuf {
    repo_root.join(CACHE_REL_PATH)
}

fn current_binary_fingerprint() -> (u64, u128) {
    match std::env::current_exe() {
        Ok(exe) => file_stat_key(&exe).unwrap_or((0, 0)),
        Err(_) => (0, 0),
    }
}
