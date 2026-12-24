//! Unified supervised subagent runtime registry: per-child stop/interrupt signals,
//! thread-indexed `JoinHandle` supervision, and bounded draining on cancel, delete, and shutdown.

use std::collections::HashMap;
use std::future::Future;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use bistre_protocol::lock_or_recover;
use tokio::{sync::Notify, task::JoinHandle};

struct SubagentSignals {
    thread_id: String,
    stop: Arc<AtomicBool>,
    interrupt: Arc<AtomicBool>,
    notify: Arc<Notify>,
}

struct SupervisedTask {
    thread_id: String,
    task_seq: u64,
    handle: JoinHandle<()>,
}

#[derive(Default)]
struct RegistryState {
    signals: HashMap<String, SubagentSignals>,
    tasks: HashMap<String, SupervisedTask>,
    next_seq: u64,
}

impl RegistryState {
    fn signal_matching(&self, thread_id: Option<&str>) -> usize {
        let mut count = 0_usize;
        for sig in self
            .signals
            .values()
            .filter(|s| thread_id.is_none_or(|tid| s.thread_id == tid))
        {
            sig.stop.store(true, Ordering::SeqCst);
            sig.notify.notify_waiters();
            count = count.saturating_add(1);
        }
        count
    }
}

/// Live per-child signal and supervised `JoinHandle` registry keyed by `sub_run_id`.
#[derive(Clone, Default)]
pub(crate) struct SubagentRuntimeRegistry {
    state: Arc<Mutex<RegistryState>>,
}

impl std::fmt::Debug for SubagentRuntimeRegistry {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("SubagentRuntimeRegistry")
            .finish_non_exhaustive()
    }
}

/// Registered child stop/interrupt signals plus RAII guard removing them on exit.
pub(crate) struct RegisteredChildSignals<'a> {
    pub(crate) stop: Arc<AtomicBool>,
    pub(crate) interrupt: Arc<AtomicBool>,
    pub(crate) notify: Arc<Notify>,
    pub(crate) _guard: SubagentRegistryGuard<'a>,
}

/// RAII guard that removes a `SubagentRuntimeRegistry` signal entry on every exit path.
pub(crate) struct SubagentRegistryGuard<'a> {
    registry: &'a SubagentRuntimeRegistry,
    sub_run_id: String,
}

impl Drop for SubagentRegistryGuard<'_> {
    fn drop(&mut self) {
        self.registry.unregister(&self.sub_run_id);
    }
}

impl SubagentRuntimeRegistry {
    pub(crate) fn register_guarded(
        &self,
        thread_id: &str,
        sub_run_id: &str,
    ) -> RegisteredChildSignals<'_> {
        let stop = Arc::new(AtomicBool::new(false));
        let interrupt = Arc::new(AtomicBool::new(false));
        let notify = Arc::new(Notify::new());
        let mut st = lock_or_recover(&self.state, "subagent_registry");
        st.signals.insert(
            sub_run_id.to_owned(),
            SubagentSignals {
                thread_id: thread_id.to_owned(),
                stop: Arc::clone(&stop),
                interrupt: Arc::clone(&interrupt),
                notify: Arc::clone(&notify),
            },
        );
        let guard = SubagentRegistryGuard {
            registry: self,
            sub_run_id: sub_run_id.to_owned(),
        };
        RegisteredChildSignals {
            stop,
            interrupt,
            notify,
            _guard: guard,
        }
    }

    pub(crate) fn spawn_supervised<F: Future<Output = ()> + Send + 'static>(
        &self,
        thread_id: &str,
        sub_run_id: &str,
        fut: F,
    ) {
        let mut st = lock_or_recover(&self.state, "subagent_registry");
        let task_seq = st.next_seq;
        st.next_seq = st.next_seq.wrapping_add(1);
        let (key, state_ref) = (sub_run_id.to_owned(), Arc::clone(&self.state));
        let cleanup_key = key.clone();
        let handle = tokio::spawn(async move {
            fut.await;
            let mut map = lock_or_recover(&state_ref, "subagent_registry");
            if map
                .tasks
                .get(&cleanup_key)
                .is_some_and(|t| t.task_seq == task_seq)
            {
                map.tasks.remove(&cleanup_key);
            }
        });
        let entry = SupervisedTask {
            thread_id: thread_id.to_owned(),
            task_seq,
            handle,
        };
        st.tasks.insert(key, entry);
    }

    #[must_use]
    pub(crate) fn is_active(&self, sub_run_id: &str) -> bool {
        lock_or_recover(&self.state, "subagent_registry")
            .signals
            .contains_key(sub_run_id)
    }

    fn signal_one(&self, sub_run_id: &str, interrupt: bool) -> bool {
        let st = lock_or_recover(&self.state, "subagent_registry");
        let Some(sig) = st.signals.get(sub_run_id) else {
            return false;
        };
        let flag = if interrupt { &sig.interrupt } else { &sig.stop };
        flag.store(true, Ordering::SeqCst);
        sig.notify.notify_waiters();
        true
    }

    pub(crate) fn signal_stop(&self, sub_run_id: &str) -> bool {
        self.signal_one(sub_run_id, false)
    }

    pub(crate) fn signal_interrupt(&self, sub_run_id: &str) -> bool {
        self.signal_one(sub_run_id, true)
    }

    pub(crate) fn signal_thread(&self, thread_id: &str) -> usize {
        lock_or_recover(&self.state, "subagent_registry").signal_matching(Some(thread_id))
    }

    async fn drain_matching(
        &self,
        thread_id: Option<&str>,
        timeout: Duration,
        label: &'static str,
    ) -> bool {
        let handles: Vec<JoinHandle<()>> = {
            let mut st = lock_or_recover(&self.state, "subagent_registry");
            let _signaled = st.signal_matching(thread_id);
            let keys: Vec<_> = st
                .tasks
                .iter()
                .filter(|(_, t)| thread_id.is_none_or(|tid| t.thread_id == tid))
                .map(|(k, _)| k.clone())
                .collect();
            keys.into_iter()
                .filter_map(|k| st.tasks.remove(&k).map(|t| t.handle))
                .collect()
        };
        if handles.is_empty() {
            return true;
        }
        let mut set = tokio::task::JoinSet::new();
        let aborts: Vec<_> = handles.iter().map(JoinHandle::abort_handle).collect();
        for handle in handles {
            set.spawn(async move {
                if let Err(err) = handle.await {
                    tracing::debug!(error = %err, label, "supervised subagent task ended abnormally");
                }
            });
        }
        let clean = crate::agent::bg_task_io::drain_join_set(&mut set, timeout, label).await;
        if !clean {
            for a in aborts {
                a.abort();
            }
        }
        clean
    }

    pub(crate) async fn drain_thread(&self, thread_id: &str, timeout: Duration) -> bool {
        self.drain_matching(Some(thread_id), timeout, "thread_subagents")
            .await
    }

    pub(crate) async fn drain_all(&self, timeout: Duration) -> bool {
        self.drain_matching(None, timeout, "all_subagents").await
    }

    pub(crate) fn unregister(&self, sub_run_id: &str) {
        lock_or_recover(&self.state, "subagent_registry")
            .signals
            .remove(sub_run_id);
    }
}
