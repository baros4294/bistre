//! Stateful FFI handle registry for Rust-owned `bistre_protocol::ShellReducer` instances.

use std::collections::BTreeMap;
use std::sync::LazyLock;

use bistre_protocol::{
    SHELL_STATE_SCHEMA_VERSION, ShellCommand, ShellReducer, ShellStateDelta, ShellStateSnapshot,
};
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
}

static SHELL_REDUCER_REGISTRY: LazyLock<Mutex<ShellReducerRegistry>> =
    LazyLock::new(|| Mutex::new(ShellReducerRegistry::new()));

fn empty_snapshot_json() -> String {
    serde_json::to_string(&ShellStateSnapshot {
        schema_version: SHELL_STATE_SCHEMA_VERSION,
        ..ShellStateSnapshot::default()
    })
    .unwrap_or_else(|_| r#"{"schema_version":1,"revision":0}"#.to_owned())
}

fn empty_delta_json() -> String {
    serde_json::to_string(&ShellStateDelta {
        schema_version: SHELL_STATE_SCHEMA_VERSION,
        revision: 0,
        changed_slices: 0,
        snapshot: ShellStateSnapshot {
            schema_version: SHELL_STATE_SCHEMA_VERSION,
            ..ShellStateSnapshot::default()
        },
    })
    .unwrap_or_else(|_| r#"{"schema_version":1,"revision":0,"changed_slices":0}"#.to_owned())
}

/// Allocates a stateful Rust `ShellReducer` handle.
#[must_use]
pub fn shell_reducer_create() -> u64 {
    SHELL_REDUCER_REGISTRY.lock().create()
}

/// Dispatches a JSON-encoded `ShellCommand` onto `handle` and returns the serialized `ShellStateDelta`.
#[must_use]
pub fn shell_reducer_dispatch_json(handle: u64, command_json: &str) -> String {
    let Ok(cmd) = serde_json::from_str::<ShellCommand>(command_json) else {
        return shell_reducer_snapshot_delta_json(handle);
    };
    let mut reg = SHELL_REDUCER_REGISTRY.lock();
    let reducer = reg.handles.entry(handle).or_default();
    let delta = reducer.dispatch(cmd);
    serde_json::to_string(&delta).unwrap_or_else(|_| empty_delta_json())
}

fn shell_reducer_snapshot_delta_json(handle: u64) -> String {
    let mut reg = SHELL_REDUCER_REGISTRY.lock();
    let reducer = reg.handles.entry(handle).or_default();
    let snap = reducer.snapshot();
    let delta = ShellStateDelta {
        schema_version: SHELL_STATE_SCHEMA_VERSION,
        revision: snap.revision,
        changed_slices: 0,
        snapshot: snap,
    };
    serde_json::to_string(&delta).unwrap_or_else(|_| empty_delta_json())
}

/// Returns the current serialized `ShellStateSnapshot` for `handle`.
#[must_use]
pub fn shell_reducer_snapshot_json(handle: u64) -> String {
    let mut reg = SHELL_REDUCER_REGISTRY.lock();
    let reducer = reg.handles.entry(handle).or_default();
    let snap = reducer.snapshot();
    serde_json::to_string(&snap).unwrap_or_else(|_| empty_snapshot_json())
}

/// Destroys a `ShellReducer` handle and releases its state.
pub fn shell_reducer_destroy(handle: u64) {
    SHELL_REDUCER_REGISTRY.lock().handles.remove(&handle);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shell_reducer_ffi_lifecycle_and_dispatch() {
        let handle = shell_reducer_create();
        assert!(handle > 0);

        let initial = shell_reducer_snapshot_json(handle);
        assert!(initial.contains(r#""schema_version":1"#));
        assert!(initial.contains(r#""revision":0"#));

        let cmd = r#"{"cmd":"set_sidebar_filter","query":"atelier"}"#;
        let delta = shell_reducer_dispatch_json(handle, cmd);
        assert!(delta.contains(r#""revision":1"#));
        assert!(delta.contains(r#""filter_query":"atelier""#));

        shell_reducer_destroy(handle);
    }
}
