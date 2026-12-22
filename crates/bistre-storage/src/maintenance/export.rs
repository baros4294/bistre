//! Storage-backed thread export bridging SQLite branch queries to `bistre_protocol::export`.

use bistre_protocol::export::{
    filter_export_nodes, filter_portable_meta_json, format_thread_html, format_thread_markdown,
};
use bistre_protocol::{BistreResult, NodeRecord, ThreadSummary};
pub use bistre_protocol::{ExportBranchScope, ThreadExportOptions};

use crate::{StorageHandle, durability};

fn fetch_scope_nodes(
    db: &StorageHandle,
    thread: &ThreadSummary,
    options: ThreadExportOptions,
    default_all_branches: bool,
) -> BistreResult<Vec<NodeRecord>> {
    if options.use_all_branches(default_all_branches) {
        return db.list_nodes(&thread.id);
    }
    match thread.active_head_node_id.as_deref() {
        Some(head) => match db.list_branch(&thread.id, head)? {
            branch if !branch.is_empty() => Ok(branch),
            _ => db.list_nodes(&thread.id),
        },
        None => db.list_nodes(&thread.id),
    }
}

pub(crate) fn export_thread_markdown(
    db: &StorageHandle,
    thread: &ThreadSummary,
    options: ThreadExportOptions,
) -> BistreResult<String> {
    let nodes = fetch_scope_nodes(db, thread, options, false)?;
    Ok(format_thread_markdown(
        thread,
        nodes,
        options,
        durability::sanitize_portable_meta,
    ))
}

pub(crate) fn export_thread_html(
    db: &StorageHandle,
    thread: &ThreadSummary,
    options: ThreadExportOptions,
) -> BistreResult<String> {
    let nodes = fetch_scope_nodes(db, thread, options, false)?;
    Ok(format_thread_html(
        thread,
        nodes,
        options,
        durability::sanitize_portable_meta,
    ))
}

pub(crate) fn export_thread_json(
    db: &StorageHandle,
    thread: ThreadSummary,
    options: ThreadExportOptions,
    exported_at_ms: i64,
) -> BistreResult<String> {
    let nodes = filter_export_nodes(fetch_scope_nodes(db, &thread, options, true)?, options)
        .into_iter()
        .map(|mut node| {
            if !options.include_thinking || !options.include_tools {
                let clean = durability::sanitize_portable_meta(node.provider_meta_json.as_deref());
                node.provider_meta_json = filter_portable_meta_json(clean, options);
            }
            node
        })
        .collect();
    durability::format_exported_thread_json(thread, nodes, exported_at_ms)
}
