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
use rusqlite::Connection;

use crate::durability::open_readonly_connection;

/// Hard ceiling on simultaneously open read-only connections in the pool.
pub(crate) const MAX_READ_POOL_SIZE: usize = 4;
/// Cached prepared statements retained per pooled reader connection.
const PREPARED_STMT_CACHE_CAP: usize = if cfg!(target_os = "android") { 32 } else { 64 };

#[derive(Debug)]
struct PoolState {
    idle: Vec<Connection>,
    checked_out: usize,
    quiescing: usize,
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

    /// Blocks new checkouts and waits until zero readers are checked out while keeping idle
    /// readers warm. Idle connections are only drained via [`Self::drain_idle`] if
    /// `PRAGMA wal_checkpoint(TRUNCATE)` actually reports `busy != 0`.
    pub(crate) fn quiesce(&self) -> ReadPoolQuiesceGuard {
        let mut s = lock_state(&self.inner);
        s.quiescing = s.quiescing.saturating_add(1);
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
