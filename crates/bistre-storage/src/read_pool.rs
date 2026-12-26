//! Bounded persistent read-only SQLite connection pool with explicit WAL-quiesce support.
//!
//! Keeps up to 4 warm `SQLITE_OPEN_READ_ONLY` connections configured via
//! [`crate::configure_sqlite_connection`] (`ConnectionRole::ReadOnly`) with per-connection
//! prepared-statement caches (`prepare_cached`). Connections are opened lazily on demand and
//! warmed asynchronously to [`INITIAL_READ_POOL_SIZE`] during post-boot maintenance. Before any
//! `PRAGMA wal_checkpoint(TRUNCATE)` (forensic delete, reclaim, or shutdown), callers acquire
//! [`ReadPoolQuiesceGuard`] so all cached statements and read handles are dropped cleanly and
//! never leave `busy = 1`.

use std::ops::Deref;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Condvar, Mutex, PoisonError};

use bistre_protocol::BistreResult;
use rusqlite::{Connection, InterruptHandle};

use crate::durability::{open_readonly_connection, sqlite_stmt_cache_cap};

/// Returns the ceiling on simultaneously open read-only connections for the target OS.
#[must_use]
pub(crate) const fn max_read_pool_size(is_android: bool) -> usize {
    if is_android { 2 } else { 4 }
}

/// Hard ceiling on simultaneously open read-only connections in the pool.
pub(crate) const MAX_READ_POOL_SIZE: usize = max_read_pool_size(cfg!(target_os = "android"));
/// Cached prepared statements retained per pooled reader connection.
const PREPARED_STMT_CACHE_CAP: usize = sqlite_stmt_cache_cap(cfg!(target_os = "android"));

struct PoolState {
    idle: Vec<Connection>,
    checked_out: usize,
    quiescing: usize,
    next_bg_id: u64,
    background_interrupts: Vec<(u64, InterruptHandle)>,
}

impl std::fmt::Debug for PoolState {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("PoolState")
            .field("idle_len", &self.idle.len())
            .field("checked_out", &self.checked_out)
            .field("quiescing", &self.quiescing)
            .field("next_bg_id", &self.next_bg_id)
            .field(
                "background_interrupts_len",
                &self.background_interrupts.len(),
            )
            .finish()
    }
}

#[derive(Debug)]
struct ReadPoolInner {
    db_path: PathBuf,
    state: Mutex<PoolState>,
    cvar: Condvar,
}

/// Bounded pool of warm read-only SQLite connections.
#[derive(Debug, Clone)]
pub(crate) struct ReadPool {
    inner: Arc<ReadPoolInner>,
}

/// Borrowed pooled read-only connection; returns to the pool (or drops if quiescing) on [`Drop`].
#[derive(Debug)]
pub(crate) struct PooledReader {
    inner: Arc<ReadPoolInner>,
    conn: Option<Connection>,
}

/// Borrowed pooled read-only connection registered for immediate `sqlite3_interrupt` when
/// [`ReadPool::quiesce`] starts.
#[derive(Debug)]
pub(crate) struct InterruptibleReader {
    id: u64,
    reader: PooledReader,
}

/// Active quiesce barrier preventing new checkouts while all pooled readers stay closed.
#[derive(Debug)]
pub struct ReadPoolQuiesceGuard {
    inner: Arc<ReadPoolInner>,
}

fn open_pooled_reader(db_path: &Path) -> BistreResult<Connection> {
    let conn = open_readonly_connection(db_path)?;
    conn.set_prepared_statement_cache_capacity(PREPARED_STMT_CACHE_CAP);
    Ok(conn)
}

fn lock_state(inner: &ReadPoolInner) -> std::sync::MutexGuard<'_, PoolState> {
    bistre_protocol::lock_or_recover(&inner.state, "read_pool")
}

fn wait_cvar<'a>(
    inner: &'a ReadPoolInner,
    state: std::sync::MutexGuard<'a, PoolState>,
) -> std::sync::MutexGuard<'a, PoolState> {
    inner
        .cvar
        .wait(state)
        .unwrap_or_else(PoisonError::into_inner)
}

impl ReadPool {
    /// Creates a bounded read-only pool with zero synchronous reader opens; readers are created
    /// lazily on [`Self::checkout`] and warmed asynchronously via [`Self::rewarm`].
    pub(crate) fn new(db_path: PathBuf) -> Self {
        let state = PoolState {
            idle: Vec::with_capacity(MAX_READ_POOL_SIZE),
            checked_out: 0,
            quiescing: 0,
            next_bg_id: 1,
            background_interrupts: Vec::new(),
        };
        Self {
            inner: Arc::new(ReadPoolInner {
                db_path,
                state: Mutex::new(state),
                cvar: Condvar::new(),
            }),
        }
    }

    /// Borrows a warm read-only connection, blocking cleanly when saturated or quiescing.
    pub(crate) fn checkout(&self) -> BistreResult<PooledReader> {
        let existing = {
            let mut s = lock_state(&self.inner);
            while s.quiescing > 0 || (s.idle.is_empty() && s.checked_out >= MAX_READ_POOL_SIZE) {
                s = wait_cvar(&self.inner, s);
            }
            s.checked_out += 1;
            s.idle.pop()
        };
        let conn = match existing {
            Some(c) => c,
            None => match open_pooled_reader(&self.inner.db_path) {
                Ok(c) => c,
                Err(err) => {
                    let mut s = lock_state(&self.inner);
                    s.checked_out = s.checked_out.saturating_sub(1);
                    self.inner.cvar.notify_all();
                    return Err(err);
                }
            },
        };
        Ok(PooledReader {
            inner: Arc::clone(&self.inner),
            conn: Some(conn),
        })
    }

    /// Borrows a pooled read-only connection for background housekeeping, returning `Ok(None)`
    /// immediately if [`Self::quiesce`] is active, and registering its `InterruptHandle` so a
    /// subsequent quiesce aborts any in-flight scan without stalling `wal_checkpoint(TRUNCATE)`.
    pub(crate) fn try_checkout_interruptible(&self) -> BistreResult<Option<InterruptibleReader>> {
        let existing = {
            let mut s = lock_state(&self.inner);
            loop {
                if s.quiescing > 0 {
                    return Ok(None);
                }
                if !s.idle.is_empty() || s.checked_out < MAX_READ_POOL_SIZE {
                    s.checked_out += 1;
                    break s.idle.pop();
                }
                s = wait_cvar(&self.inner, s);
            }
        };
        let conn = match existing {
            Some(c) => c,
            None => match open_pooled_reader(&self.inner.db_path) {
                Ok(c) => c,
                Err(err) => {
                    let mut s = lock_state(&self.inner);
                    s.checked_out = s.checked_out.saturating_sub(1);
                    self.inner.cvar.notify_all();
                    return Err(err);
                }
            },
        };
        let interrupt = conn.get_interrupt_handle();
        let reader = PooledReader {
            inner: Arc::clone(&self.inner),
            conn: Some(conn),
        };
        let id = {
            let mut s = lock_state(&self.inner);
            if s.quiescing > 0 {
                drop(s);
                drop(reader);
                return Ok(None);
            }
            let id = s.next_bg_id;
            s.next_bg_id = s.next_bg_id.saturating_add(1);
            s.background_interrupts.push((id, interrupt));
            id
        };
        Ok(Some(InterruptibleReader { id, reader }))
    }

    /// Blocks new checkouts, interrupts any active background readers, and waits until zero
    /// readers are checked out while keeping idle readers warm. Idle connections are only drained
    /// via [`Self::drain_idle`] if `PRAGMA wal_checkpoint(TRUNCATE)` actually reports `busy != 0`.
    pub(crate) fn quiesce(&self) -> ReadPoolQuiesceGuard {
        let mut s = lock_state(&self.inner);
        s.quiescing = s.quiescing.saturating_add(1);
        for (_, handle) in &s.background_interrupts {
            handle.interrupt();
        }
        while s.checked_out > 0 {
            s = wait_cvar(&self.inner, s);
        }
        drop(s);
        ReadPoolQuiesceGuard {
            inner: Arc::clone(&self.inner),
        }
    }

    /// Drops idle pooled connections immediately without blocking future checkouts.
    pub(crate) fn drain_idle(&self) {
        let drained = core::mem::take(&mut lock_state(&self.inner).idle);
        drop(drained);
    }

    /// Executes `PRAGMA shrink_memory` across all idle pooled reader connections to release
    /// transient SQLite pager and statement caches without closing warm handles.
    pub(crate) fn shrink_memory(&self) -> usize {
        let state = lock_state(&self.inner);
        let mut shrunk = 0_usize;
        for conn in &state.idle {
            match conn.execute_batch("PRAGMA shrink_memory;") {
                Ok(()) => shrunk = shrunk.saturating_add(1),
                Err(err) => {
                    tracing::warn!(%err, "failed to shrink idle pooled sqlite reader memory");
                }
            }
        }
        drop(state);
        shrunk
    }

    /// Returns `(idle_count, checked_out_count)` for pool lifecycle diagnostics and tests.
    #[cfg(test)]
    pub(crate) fn counts(&self) -> (usize, usize) {
        let state = lock_state(&self.inner);
        (state.idle.len(), state.checked_out)
    }
}

impl Deref for PooledReader {
    type Target = Connection;

    fn deref(&self) -> &Self::Target {
        match self.conn.as_ref() {
            Some(conn) => conn,
            None => unreachable!("PooledReader always holds a Connection until Drop"),
        }
    }
}

impl Deref for InterruptibleReader {
    type Target = Connection;

    fn deref(&self) -> &Self::Target {
        &self.reader
    }
}

impl Drop for InterruptibleReader {
    fn drop(&mut self) {
        let mut state = lock_state(&self.reader.inner);
        state.background_interrupts.retain(|(id, _)| *id != self.id);
    }
}

impl Drop for PooledReader {
    fn drop(&mut self) {
        let conn = self.conn.take();
        let drop_before_notify = {
            let mut state = lock_state(&self.inner);
            if state.quiescing == 0 {
                if let Some(c) = conn {
                    state.idle.push(c);
                }
                state.checked_out = state.checked_out.saturating_sub(1);
                self.inner.cvar.notify_all();
                None
            } else {
                conn
            }
        };
        // Close the SQLite Connection BEFORE decrementing `checked_out` and waking `quiesce()`
        // waiters so `wal_checkpoint(TRUNCATE)` never races a closing reader.
        if let Some(closing) = drop_before_notify {
            drop(closing);
            let mut state = lock_state(&self.inner);
            state.checked_out = state.checked_out.saturating_sub(1);
            self.inner.cvar.notify_all();
        }
    }
}

impl Drop for ReadPoolQuiesceGuard {
    fn drop(&mut self) {
        let mut state = lock_state(&self.inner);
        state.quiescing = state.quiescing.saturating_sub(1);
        self.inner.cvar.notify_all();
    }
}

#[cfg(test)]
mod tests {
    use crate::StorageHandle;

    #[test]
    fn shrink_memory_runs_across_writer_and_idle_pooled_readers()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("bistre.sqlite"))?;
        let commits_before = storage.write_commit_count();
        {
            let reader_a = storage.read_pool.checkout()?;
            let reader_b = storage.read_pool.checkout()?;
            assert_eq!(
                reader_a.query_row("SELECT 1", [], |row| row.get::<_, i64>(0))?,
                1
            );
            assert_eq!(
                reader_b.query_row("SELECT 1", [], |row| row.get::<_, i64>(0))?,
                1
            );
        }
        assert_eq!(storage.read_pool.counts(), (2, 0));
        assert_eq!(storage.read_pool.shrink_memory(), 2);
        storage.shrink_memory()?;
        assert_eq!(storage.write_commit_count(), commits_before);
        assert_eq!(storage.read_pool.counts(), (2, 0));
        storage.shutdown()?;
        Ok(())
    }
}
