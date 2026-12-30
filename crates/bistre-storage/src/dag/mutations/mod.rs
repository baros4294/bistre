//! Atomic DAG-preserving deletion, subtree truncation, fold-tail remapping, and thread clear
//! operations.
//!
//! All mutations run inside a caller-owned `BEGIN IMMEDIATE` transaction so `nodes`,
//! `dag_edges`, `dag_refs`, and `threads.active_head_node_id` remain mutually consistent
//! and every surviving node continues to pass `DagNode::verify_id()`.

mod delete;
mod remap;
mod rewrite;
mod temp_tables;
mod verify;

pub(crate) use delete::{clear_thread_messages_in_tx, delete_from_node_in_tx, delete_node_in_tx};
pub(crate) use remap::{remap_fold_tail_side_tables_in_tx, verify_fold_remap_lineage_in_tx};
pub(crate) use rewrite::toposort_subset;
pub(crate) use verify::verify_branch_fold_nodes_in_tx;
