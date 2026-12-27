//! Named branch and head reference management for [`InMemoryDag`](super::InMemoryDag).

use core::hash::{BuildHasherDefault, Hasher};
use std::collections::HashMap;
use std::sync::Arc;

use crate::{BistreError, BistreResult, DiagnosticKey};

use super::super::{DagRef, NodeId};
use super::InMemoryDag;

const SMALL_REF_CAP: usize = 8;

#[derive(Default)]
pub(super) struct RefKeyHasher(u64);

impl Hasher for RefKeyHasher {
    #[inline]
    fn finish(&self) -> u64 {
        self.0
    }

    #[inline]
    fn write(&mut self, bytes: &[u8]) {
        let mut h = if self.0 == 0 {
            0xcbf2_9ce4_8422_2325
        } else {
            self.0
        };
        for &b in bytes {
            h ^= u64::from(b);
            h = h.wrapping_mul(0x0100_0000_01b3);
        }
        self.0 = h;
    }
}

type RefBuildHasher = BuildHasherDefault<RefKeyHasher>;
type RefNameMap = HashMap<Arc<str>, (u32, DagRef), RefBuildHasher>;
type ThreadRefsHashMap = HashMap<Arc<str>, RefNameMap, RefBuildHasher>;

#[derive(Debug, Clone)]
pub(super) struct SmallRefEntry {
    thread_key: Arc<str>,
    ref_key: Arc<str>,
    slot_idx: u32,
    dag_ref: DagRef,
}

/// Hybrid ref store: flat linear vector for `<= 8` refs (typical single-thread `"main"` case,
/// zero hashing on update) spilling to nested `HashMap`s only for large ref sets.
#[derive(Debug, Default, Clone)]
pub(super) struct ThreadRefsMap {
    small: Vec<SmallRefEntry>,
    large: Option<ThreadRefsHashMap>,
}

impl ThreadRefsMap {
    fn spill_to_large(&mut self) -> &mut ThreadRefsHashMap {
        if self.large.is_none() {
            let mut map: ThreadRefsHashMap = ThreadRefsHashMap::default();
            for entry in self.small.drain(..) {
                map.entry(entry.thread_key)
                    .or_default()
                    .insert(entry.ref_key, (entry.slot_idx, entry.dag_ref));
            }
            self.large = Some(map);
        }
        self.large.get_or_insert_with(ThreadRefsHashMap::default)
    }

    #[inline]
    fn update_or_insert(
        &mut self,
        thread_key: &Arc<str>,
        thread_id: &str,
        trimmed_ref: &str,
        head_slot_idx: u32,
        head_node_id: NodeId,
        updated_at_ms: i64,
    ) {
        if let Some(large) = self.large.as_mut() {
            if let Some(by_ref) = large.get_mut(thread_id)
                && let Some((slot_idx, existing)) = by_ref.get_mut(trimmed_ref)
            {
                *slot_idx = head_slot_idx;
                existing.head_node_id = head_node_id;
                existing.updated_at_ms = updated_at_ms;
                return;
            }
            large.entry(Arc::clone(thread_key)).or_default().insert(
                Arc::from(trimmed_ref),
                (
                    head_slot_idx,
                    DagRef {
                        thread_id: thread_id.to_owned(),
                        ref_name: trimmed_ref.to_owned(),
                        head_node_id,
                        updated_at_ms,
                    },
                ),
            );
            return;
        }
        for entry in &mut self.small {
            let same_thread = Arc::ptr_eq(&entry.thread_key, thread_key)
                || entry.thread_key.as_ref() == thread_id;
            if same_thread && entry.ref_key.as_ref() == trimmed_ref {
                entry.slot_idx = head_slot_idx;
                entry.dag_ref.head_node_id = head_node_id;
                entry.dag_ref.updated_at_ms = updated_at_ms;
                return;
            }
        }
        if self.small.len() < SMALL_REF_CAP {
            self.small.push(SmallRefEntry {
                thread_key: Arc::clone(thread_key),
                ref_key: Arc::from(trimmed_ref),
                slot_idx: head_slot_idx,
                dag_ref: DagRef {
                    thread_id: thread_id.to_owned(),
                    ref_name: trimmed_ref.to_owned(),
                    head_node_id,
                    updated_at_ms,
                },
            });
            return;
        }
        let large = self.spill_to_large();
        large.entry(Arc::clone(thread_key)).or_default().insert(
            Arc::from(trimmed_ref),
            (
                head_slot_idx,
                DagRef {
                    thread_id: thread_id.to_owned(),
                    ref_name: trimmed_ref.to_owned(),
                    head_node_id,
                    updated_at_ms,
                },
            ),
        );
    }

    #[inline]
    fn get(&self, thread_id: &str, ref_name: &str) -> Option<&DagRef> {
        if let Some(large) = self.large.as_ref() {
            return large
                .get(thread_id)
                .and_then(|by_ref| by_ref.get(ref_name))
                .map(|(_, dag_ref)| dag_ref);
        }
        self.small
            .iter()
            .find(|e| e.thread_key.as_ref() == thread_id && e.ref_key.as_ref() == ref_name)
            .map(|e| &e.dag_ref)
    }

    fn list(&self, thread_id: &str) -> Vec<&DagRef> {
        let mut refs: Vec<&DagRef> = if let Some(large) = self.large.as_ref() {
            let Some(by_ref) = large.get(thread_id) else {
                return Vec::new();
            };
            by_ref.values().map(|(_, r)| r).collect()
        } else {
            self.small
                .iter()
                .filter(|e| e.thread_key.as_ref() == thread_id)
                .map(|e| &e.dag_ref)
                .collect()
        };
        refs.sort_by(|a, b| a.ref_name.cmp(&b.ref_name));
        refs
    }
}

impl InMemoryDag {
    /// Updates or creates a lightweight named head reference for `thread_id`.
    pub fn set_ref(
        &mut self,
        thread_id: String,
        ref_name: &str,
        head_node_id: NodeId,
        updated_at_ms: i64,
    ) -> BistreResult<DagRef> {
        let trimmed = ref_name.trim();
        if trimmed.is_empty() {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "empty_dag_ref_name",
            ));
        }
        let head_slot_idx = self.get_slot_index(&head_node_id).ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::StorageNotFound, "dag_ref_target_missing")
        })?;
        let head = self.nodes.get(head_slot_idx as usize).ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::StorageNotFound, "dag_ref_target_missing")
        })?;
        if head.thread_id.as_ref() != thread_id {
            return Err(BistreError::new(DiagnosticKey::StorageParentThreadMismatch));
        }
        let thread_key = Arc::clone(&head.thread_id);
        self.refs.update_or_insert(
            &thread_key,
            &thread_id,
            trimmed,
            head_slot_idx,
            head_node_id,
            updated_at_ms,
        );
        Ok(DagRef {
            thread_id,
            ref_name: trimmed.to_owned(),
            head_node_id,
            updated_at_ms,
        })
    }

    #[inline]
    pub(in super::super) fn set_ref_at_known_slot(
        &mut self,
        thread_id: &str,
        ref_name: &str,
        head_slot_idx: u32,
        head_node_id: NodeId,
        updated_at_ms: i64,
    ) -> BistreResult<()> {
        let trimmed = ref_name.trim();
        if trimmed.is_empty() {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "empty_dag_ref_name",
            ));
        }
        let head = self.nodes.get(head_slot_idx as usize).ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::StorageNotFound, "dag_ref_target_missing")
        })?;
        if head.id != head_node_id {
            return Err(BistreError::with_detail(
                DiagnosticKey::StorageNotFound,
                "dag_ref_target_missing",
            ));
        }
        if head.thread_id.as_ref() != thread_id {
            return Err(BistreError::new(DiagnosticKey::StorageParentThreadMismatch));
        }
        if self.refs.large.is_none() {
            for entry in &mut self.refs.small {
                let same_thread = Arc::ptr_eq(&entry.thread_key, &head.thread_id)
                    || entry.thread_key.as_ref() == thread_id;
                if same_thread && entry.ref_key.as_ref() == trimmed {
                    entry.slot_idx = head_slot_idx;
                    entry.dag_ref.head_node_id = head_node_id;
                    entry.dag_ref.updated_at_ms = updated_at_ms;
                    return Ok(());
                }
            }
        }
        let thread_key = Arc::clone(&head.thread_id);
        self.refs.update_or_insert(
            &thread_key,
            thread_id,
            trimmed,
            head_slot_idx,
            head_node_id,
            updated_at_ms,
        );
        Ok(())
    }

    /// Looks up a named head reference for `thread_id` in O(1) without allocating.
    #[must_use]
    pub fn get_ref(&self, thread_id: &str, ref_name: &str) -> Option<&DagRef> {
        self.refs.get(thread_id, ref_name)
    }

    /// Lists all named head references belonging to `thread_id` in deterministic `ref_name` order.
    #[must_use]
    pub fn list_refs(&self, thread_id: &str) -> Vec<&DagRef> {
        self.refs.list(thread_id)
    }
}
