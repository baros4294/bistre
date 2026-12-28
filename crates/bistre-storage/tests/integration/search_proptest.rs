//! Property tests for FTS5 query sanitization, mixed-script term splitting, and live search.

use bistre_protocol::{NodeRole, ThreadMode};
use proptest::prelude::*;
use tempfile::tempdir;

use bistre_storage::StorageHandle;
use bistre_storage::search::{
    escape_like_pattern, prepare_query, sanitize_fts_or_query, sanitize_fts_query, strip_nul_bytes,
};

proptest! {
    /// Sanitization, term splitting, NUL stripping, and LIKE escaping never panic and preserve
    /// their structural invariants on arbitrary Unicode and FTS5 operator input.
    #[test]
    fn fts_query_sanitizers_preserve_invariants_on_arbitrary_input(
        raw in ".{0,256}",
        limit in any::<u32>(),
    ) {
        let stripped = strip_nul_bytes(&raw);
        prop_assert!(!stripped.contains('\0'));

        let fts = sanitize_fts_query(&raw);
        let fts_or = sanitize_fts_or_query(&raw);
        prop_assert!(!fts.contains('\0'));
        prop_assert!(!fts_or.contains('\0'));

        let like = escape_like_pattern(&raw);
        prop_assert!(like.starts_with('%') && like.ends_with('%'));

        if let Some((trimmed, prep_terms, capped)) = prepare_query(&raw, limit, 200) {
            prop_assert!(!trimmed.contains('\0'));
            prop_assert!(!prep_terms.is_empty() && prep_terms.len() <= 16);
            prop_assert!(prep_terms.iter().all(|t| !t.is_empty()));
            prop_assert!((1..=200).contains(&capped));
        }
    }

    /// Live SQLite FTS5 `search_nodes` never panics and never fails with an FTS5 syntax error
    /// on adversarial operator, quote, wildcard, NUL, or mixed CJK queries.
    #[test]
    fn live_fts5_search_never_errors_on_adversarial_queries(
        queries in prop::collection::vec(
            prop_oneof![
                ".{0,96}",
                "[A-Za-z0-9\"'*^():\\-\0 ANDORNOTNEAR設計検索]{0,64}",
            ],
            1..8,
        ),
    ) {
        let dir = tempdir().map_err(|e| TestCaseError::fail(e.to_string()))?;
        let storage = StorageHandle::open(dir.path().join("fts_prop.sqlite"))
            .map_err(|e| TestCaseError::fail(format!("{e:?}")))?;
        let thread = storage
            .create_thread(None, "Search Fuzz", ThreadMode::Act, None, None)
            .map_err(|e| TestCaseError::fail(format!("{e:?}")))?;
        let _node = storage
            .append_node(
                thread.id.clone(),
                None,
                NodeRole::User,
                "API設計 hello world \"quoted\" 100%_literal".to_owned(),
                None,
            )
            .map_err(|e| TestCaseError::fail(format!("{e:?}")))?;

        for q in &queries {
            let hits = storage
                .search_nodes(q, None, 10)
                .map_err(|e| TestCaseError::fail(format!("query={q:?} err={e:?}")))?;
            prop_assert!(hits.len() <= 10);
        }
        let _stats = storage
            .shutdown()
            .map_err(|e| TestCaseError::fail(format!("{e:?}")))?;
    }
}
