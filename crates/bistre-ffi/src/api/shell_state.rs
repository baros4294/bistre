//! Stateful FFI handle registry for Rust-owned `bistre_protocol::ShellReducer` instances.

use std::collections::BTreeMap;
use std::sync::LazyLock;

#[cfg(all(any(windows, target_os = "linux"), not(feature = "desktop-in-process")))]
use bistre_protocol::binary_ipc::{ProjectedBootSnapshot, ProjectedThreadSnapshot};
use bistre_protocol::{
    AgentRunRecord, AppSettings, AssistantRecord, ProviderProfile, SHELL_STATE_SCHEMA_VERSION,
    ShellReducer, ShellStateDelta, ShellStateSnapshot, ThreadSummary, decode_shell_command,
    encode_shell_state_delta, encode_shell_state_snapshot,
};
#[cfg(feature = "in-process-engine")]
use bistre_protocol::{BootSnapshot, ThreadSnapshot};
use parking_lot::Mutex;

const MAX_SHELL_REDUCERS: usize = 32;

struct ShellReducerRegistry {
    next_id: u64,
    handles: BTreeMap<u64, ShellReducer>,
}

impl ShellReducerRegistry {
    const fn new() -> Self {
        Self {
            next_id: 1,
            handles: BTreeMap::new(),
        }
    }

    fn create(&mut self) -> u64 {
        while self.handles.len() >= MAX_SHELL_REDUCERS {
            let Some(&oldest) = self.handles.keys().next() else {
                break;
            };
            self.handles.remove(&oldest);
        }
        let id = self.next_id;
        self.next_id = self.next_id.wrapping_add(1).max(1);
        self.handles.insert(id, ShellReducer::new());
        id
    }

    fn hydrate_all(&mut self, mut apply: impl FnMut(&mut ShellReducer)) {
        for reducer in self.handles.values_mut() {
            apply(reducer);
        }
    }
}

static SHELL_REDUCER_REGISTRY: LazyLock<Mutex<ShellReducerRegistry>> =
    LazyLock::new(|| Mutex::new(ShellReducerRegistry::new()));

fn empty_snapshot_bin() -> Vec<u8> {
    encode_shell_state_snapshot(&ShellStateSnapshot {
        schema_version: SHELL_STATE_SCHEMA_VERSION,
        ..ShellStateSnapshot::default()
    })
    .unwrap_or_else(|_| Vec::new())
}

fn empty_delta_bin() -> Vec<u8> {
    encode_shell_state_delta(&ShellStateDelta {
        schema_version: SHELL_STATE_SCHEMA_VERSION,
        revision: 0,
        changed_slices: 0,
        snapshot: ShellStateSnapshot {
            schema_version: SHELL_STATE_SCHEMA_VERSION,
            ..ShellStateSnapshot::default()
        },
    })
    .unwrap_or_else(|_| Vec::new())
}

/// Allocates a stateful Rust `ShellReducer` handle.
#[must_use]
pub fn shell_reducer_create() -> u64 {
    SHELL_REDUCER_REGISTRY.lock().create()
}

/// Dispatches a compact binary `ShellCommand` onto `handle` and returns the binary `ShellStateDelta`.
#[must_use]
pub fn shell_reducer_dispatch_bin(handle: u64, command_bytes: &[u8]) -> Vec<u8> {
    let Ok(cmd) = decode_shell_command(command_bytes) else {
        return shell_reducer_snapshot_delta_bin(handle);
    };
    let mut reg = SHELL_REDUCER_REGISTRY.lock();
    let reducer = reg.handles.entry(handle).or_default();
    let delta = reducer.dispatch(cmd);
    encode_shell_state_delta(&delta).unwrap_or_else(|_| empty_delta_bin())
}

fn shell_reducer_snapshot_delta_bin(handle: u64) -> Vec<u8> {
    let mut reg = SHELL_REDUCER_REGISTRY.lock();
    let reducer = reg.handles.entry(handle).or_default();
    let snap = reducer.snapshot();
    let delta = ShellStateDelta {
        schema_version: SHELL_STATE_SCHEMA_VERSION,
        revision: snap.revision,
        changed_slices: 0,
        snapshot: snap,
    };
    encode_shell_state_delta(&delta).unwrap_or_else(|_| empty_delta_bin())
}

/// Returns the current binary `ShellStateSnapshot` for `handle`.
#[must_use]
pub fn shell_reducer_snapshot_bin(handle: u64) -> Vec<u8> {
    let mut reg = SHELL_REDUCER_REGISTRY.lock();
    let reducer = reg.handles.entry(handle).or_default();
    let snap = reducer.snapshot();
    encode_shell_state_snapshot(&snap).unwrap_or_else(|_| empty_snapshot_bin())
}

/// Destroys a `ShellReducer` handle and releases its state.
pub fn shell_reducer_destroy(handle: u64) {
    SHELL_REDUCER_REGISTRY.lock().handles.remove(&handle);
}

#[cfg(feature = "in-process-engine")]
pub(crate) fn hydrate_shell_reducers_boot(snap: &BootSnapshot) {
    SHELL_REDUCER_REGISTRY
        .lock()
        .hydrate_all(|r| drop(r.hydrate_boot_snapshot(snap)));
}

#[cfg(all(any(windows, target_os = "linux"), not(feature = "desktop-in-process")))]
pub(crate) fn hydrate_shell_reducers_projected_boot(snap: &ProjectedBootSnapshot) {
    SHELL_REDUCER_REGISTRY
        .lock()
        .hydrate_all(|r| drop(r.hydrate_projected_boot_snapshot(snap)));
}

#[cfg(feature = "in-process-engine")]
pub(crate) fn hydrate_shell_reducers_thread(snap: &ThreadSnapshot) {
    SHELL_REDUCER_REGISTRY
        .lock()
        .hydrate_all(|r| drop(r.hydrate_thread_snapshot(snap)));
}

#[cfg(all(any(windows, target_os = "linux"), not(feature = "desktop-in-process")))]
pub(crate) fn hydrate_shell_reducers_projected_thread(snap: &ProjectedThreadSnapshot) {
    SHELL_REDUCER_REGISTRY
        .lock()
        .hydrate_all(|r| drop(r.hydrate_projected_thread_snapshot(snap)));
}

pub(crate) fn hydrate_shell_reducers_threads(threads: &[ThreadSummary]) {
    SHELL_REDUCER_REGISTRY
        .lock()
        .hydrate_all(|r| drop(r.hydrate_threads(threads)));
}

pub(crate) fn hydrate_shell_reducers_settings(settings: &AppSettings) {
    SHELL_REDUCER_REGISTRY
        .lock()
        .hydrate_all(|r| drop(r.hydrate_settings(settings)));
}

pub(crate) fn hydrate_shell_reducers_providers(providers: &[ProviderProfile]) {
    SHELL_REDUCER_REGISTRY
        .lock()
        .hydrate_all(|r| drop(r.hydrate_providers(providers)));
}

pub(crate) fn hydrate_shell_reducers_provider_upsert(provider: &ProviderProfile) {
    SHELL_REDUCER_REGISTRY
        .lock()
        .hydrate_all(|r| drop(r.hydrate_provider_upsert(provider)));
}

pub(crate) fn hydrate_shell_reducers_assistants(assistants: &[AssistantRecord]) {
    SHELL_REDUCER_REGISTRY
        .lock()
        .hydrate_all(|r| drop(r.hydrate_assistants(assistants)));
}

pub(crate) fn hydrate_shell_reducers_thread_upsert(thread: &ThreadSummary, reorder: bool) {
    SHELL_REDUCER_REGISTRY
        .lock()
        .hydrate_all(|r| drop(r.hydrate_thread_upsert(thread, reorder)));
}

pub(crate) fn hydrate_shell_reducers_thread_remove(thread_id: &str) {
    SHELL_REDUCER_REGISTRY
        .lock()
        .hydrate_all(|r| drop(r.hydrate_thread_remove(thread_id)));
}

pub(crate) fn hydrate_shell_reducers_runs(runs: &[AgentRunRecord]) {
    SHELL_REDUCER_REGISTRY
        .lock()
        .hydrate_all(|r| drop(r.hydrate_runs(runs)));
}

#[cfg(test)]
mod tests {
    use bistre_protocol::{
        ShellCommand, decode_shell_state_delta, decode_shell_state_snapshot, encode_shell_command,
    };

    use super::*;

    #[test]
    fn shell_reducer_ffi_lifecycle_and_dispatch() -> Result<(), Box<dyn std::error::Error>> {
        let handle = shell_reducer_create();
        assert!(handle > 0);

        let initial = decode_shell_state_snapshot(&shell_reducer_snapshot_bin(handle))?;
        assert_eq!(initial.schema_version, SHELL_STATE_SCHEMA_VERSION);
        assert_eq!(initial.revision, 0);

        let cmd_bytes = encode_shell_command(&ShellCommand::SetSidebarFilter {
            query: "atelier".to_owned(),
        })?;
        let delta = decode_shell_state_delta(&shell_reducer_dispatch_bin(handle, &cmd_bytes))?;
        assert_eq!(delta.revision, 1);
        assert_eq!(delta.snapshot.sidebar.filter_query, "atelier");

        shell_reducer_destroy(handle);
        Ok(())
    }
}
