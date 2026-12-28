//! Single-writer per-thread active run registry.
//!
//! Replaces separate cancellation, waker, and completion maps with one atomic
//! `ActiveRunSlot` per `thread_id` so teardown cannot leave partial visibility
//! windows where a new worker overlaps a finalizing run.

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex};

use bistre_protocol::lock_or_recover;
use tokio::sync::{Notify, watch};

use crate::providers::AtomicStopSignal;

/// All coordination handles for the single active run worker on a thread.
pub(crate) struct ActiveRunSlot {
    pub(crate) run_id: String,
    pub(crate) stop_signal: Arc<AtomicStopSignal>,
    pub(crate) wake: Arc<Notify>,
    pub(crate) done_tx: Arc<watch::Sender<bool>>,
    pub(crate) done_rx: watch::Receiver<bool>,
}

/// RAII completion handle returned by [`ThreadRunRegistry::detach_slot`].
///
/// Signals `done_tx` when [`DetachedRunSlot::complete`] or [`Drop`] runs, letting teardown remove
/// the active slot before emitting terminal events while guaranteeing waiters on `done_rx` always
/// wake even if event emission unwinds.
#[must_use = "hold until terminal events are emitted, then call complete() or drop"]
pub(crate) struct DetachedRunSlot {
    done_tx: Arc<watch::Sender<bool>>,
}

impl DetachedRunSlot {
    /// Signals completion to all waiters on `done_rx`.
    pub(crate) fn complete(self) {
        drop(self);
    }
}

impl Drop for DetachedRunSlot {
    fn drop(&mut self) {
        self.done_tx.send_replace(true);
    }
}

/// Atomic registry mapping each active `thread_id` to its single [`ActiveRunSlot`].
#[derive(Default)]
pub(crate) struct ThreadRunRegistry {
    slots: Mutex<HashMap<String, ActiveRunSlot>>,
}

impl ThreadRunRegistry {
    /// Creates an empty run registry.
    pub(crate) fn new() -> Self {
        Self::default()
    }

    /// Registers a new active run slot for `thread_id`, cancelling and waking any displaced slot.
    pub(crate) fn register(
        &self,
        thread_id: &str,
        run_id: String,
        wake: Arc<Notify>,
    ) -> (Arc<AtomicStopSignal>, Arc<watch::Sender<bool>>) {
        let stop_signal = Arc::new(AtomicStopSignal::new());
        let (done_tx, done_rx) = watch::channel(false);
        let done_tx = Arc::new(done_tx);
        let slot = ActiveRunSlot {
            run_id,
            stop_signal: Arc::clone(&stop_signal),
            wake,
            done_tx: Arc::clone(&done_tx),
            done_rx,
        };
        let prev = lock_or_recover(&self.slots, "run_registry").insert(thread_id.to_owned(), slot);
        if let Some(prev) = prev {
            crate::providers::trigger_cancel(&prev.stop_signal);
            prev.wake.notify_one();
        }
        (stop_signal, done_tx)
    }

    /// Atomically registers a new active run slot for `thread_id` only when no slot is currently
    /// active, returning `None` without disturbing any existing worker.
    pub(crate) fn try_register_if_vacant(
        &self,
        thread_id: &str,
        run_id: String,
        wake: Arc<Notify>,
    ) -> Option<(Arc<AtomicStopSignal>, Arc<watch::Sender<bool>>)> {
        let mut slots = lock_or_recover(&self.slots, "run_registry");
        if slots.contains_key(thread_id) {
            return None;
        }
        let stop_signal = Arc::new(AtomicStopSignal::new());
        let (done_tx, done_rx) = watch::channel(false);
        let done_tx = Arc::new(done_tx);
        let slot = ActiveRunSlot {
            run_id,
            stop_signal: Arc::clone(&stop_signal),
            wake,
            done_tx: Arc::clone(&done_tx),
            done_rx,
        };
        slots.insert(thread_id.to_owned(), slot);
        Some((stop_signal, done_tx))
    }

    /// Atomically removes the active slot for `thread_id` if it still belongs to `run_id`,
    /// returning a [`DetachedRunSlot`] that signals `done_tx` once terminal events are emitted.
    pub(crate) fn detach_slot(
        &self,
        thread_id: &str,
        run_id: &str,
        done_tx: Arc<watch::Sender<bool>>,
    ) -> DetachedRunSlot {
        let mut slots = lock_or_recover(&self.slots, "run_registry");
        let done_tx = if slots
            .get(thread_id)
            .is_some_and(|slot| slot.run_id == run_id)
        {
            slots.remove(thread_id).map_or(done_tx, |slot| slot.done_tx)
        } else {
            done_tx
        };
        DetachedRunSlot { done_tx }
    }

    /// Returns `true` while a live run slot is registered for `thread_id`.
    pub(crate) fn is_active(&self, thread_id: &str) -> bool {
        lock_or_recover(&self.slots, "run_registry").contains_key(thread_id)
    }

    /// Returns `true` when no thread has an active run slot.
    #[cfg(test)]
    pub(crate) fn is_empty(&self) -> bool {
        lock_or_recover(&self.slots, "run_registry").is_empty()
    }

    /// Returns the active stop signal for `thread_id`, if registered.
    #[cfg(test)]
    pub(crate) fn stop_signal(&self, thread_id: &str) -> Option<Arc<AtomicStopSignal>> {
        lock_or_recover(&self.slots, "run_registry")
            .get(thread_id)
            .map(|slot| Arc::clone(&slot.stop_signal))
    }

    /// Snapshots every `thread_id` that currently has a live worker slot.
    pub(crate) fn live_thread_ids(&self) -> HashSet<String> {
        lock_or_recover(&self.slots, "run_registry")
            .keys()
            .cloned()
            .collect()
    }

    /// Wakes a waiting run on `thread_id`, returning `true` if a slot existed.
    pub(crate) fn wake(&self, thread_id: &str) -> bool {
        let wake = lock_or_recover(&self.slots, "run_registry")
            .get(thread_id)
            .map(|slot| Arc::clone(&slot.wake));
        wake.is_some_and(|notify| {
            notify.notify_one();
            true
        })
    }

    /// Cancels and wakes the active run on `thread_id`, returning `true` if one existed.
    pub(crate) fn cancel_and_wake(&self, thread_id: &str) -> bool {
        let slots = lock_or_recover(&self.slots, "run_registry");
        let Some(slot) = slots.get(thread_id) else {
            return false;
        };
        crate::providers::trigger_cancel(&slot.stop_signal);
        slot.wake.notify_one();
        true
    }

    /// Cancels and wakes every active run across all threads (used during shutdown).
    pub(crate) fn cancel_and_wake_all(&self) {
        let slots = lock_or_recover(&self.slots, "run_registry");
        for slot in slots.values() {
            crate::providers::trigger_cancel(&slot.stop_signal);
            slot.wake.notify_one();
        }
    }

    /// Atomically cancels, wakes, and returns a completion receiver for `thread_id`
    /// if an unfinished run is active on that thread.
    pub(crate) fn cancel_wake_and_waiter(&self, thread_id: &str) -> Option<watch::Receiver<bool>> {
        let slots = lock_or_recover(&self.slots, "run_registry");
        let slot = slots.get(thread_id)?;
        if *slot.done_rx.borrow() {
            return None;
        }
        crate::providers::trigger_cancel(&slot.stop_signal);
        slot.wake.notify_one();
        Some(slot.done_rx.clone())
    }

    /// Atomically signals `SuspendPause`, wakes, and collects unfinished completion receivers for
    /// all matching `threads` before OS suspend.
    pub(crate) fn signal_suspend_workers(&self, threads: &[String]) -> Vec<watch::Receiver<bool>> {
        if threads.is_empty() {
            return Vec::new();
        }
        let slots = lock_or_recover(&self.slots, "run_registry");
        let mut waiters = Vec::new();
        for tid in threads {
            if let Some(slot) = slots.get(tid) {
                crate::providers::trigger_suspend_pause(&slot.stop_signal);
                slot.wake.notify_one();
                if !*slot.done_rx.borrow() {
                    waiters.push(slot.done_rx.clone());
                }
            }
        }
        waiters
    }

    /// Clones the completion watch receiver for `thread_id`, if a slot is registered.
    #[cfg(test)]
    pub(crate) fn done_receiver(&self, thread_id: &str) -> Option<watch::Receiver<bool>> {
        lock_or_recover(&self.slots, "run_registry")
            .get(thread_id)
            .map(|slot| slot.done_rx.clone())
    }
}
