//! Single-writer SQLite worker thread execution loop and connection lifecycle helpers.

use std::path::Path;
use std::sync::Arc;
use std::thread::JoinHandle;

use bistre_protocol::{BistreError, BistreResult, CheckpointStats, DiagnosticKey};
use rusqlite::Connection;

use crate::boot_snapshot::WriterBootState;
use crate::read_pool::ReadPool;
use crate::writer::{WorkerAction, WriteTask, WriterActor};
use crate::{boot_snapshot, durability};

#[path = "writer_dispatch.rs"]
mod dispatch;

pub(crate) use dispatch::writer_poisoned_error;

pub(crate) fn shutdown_pending_writer(
    conn: Option<Connection>,
    boot_state: WriterBootState,
    baseline_meta: (u64, bool),
    db_path: &Path,
    read_pool: &ReadPool,
    mark_clean: bool,
) -> BistreResult<CheckpointStats> {
    let has_written = boot_state == WriterBootState::DirtyReady;
    match conn {
        Some(c) => shutdown_writer_conn(
            &c,
            db_path,
            read_pool,
            has_written,
            mark_clean,
            baseline_meta,
        ),
        None => {
            shutdown_unopened_writer(db_path, read_pool, has_written, mark_clean, baseline_meta)
        }
    }
}

pub(crate) fn shutdown_writer_conn(
    conn: &Connection,
    db_path: &Path,
    read_pool: &ReadPool,
    has_written: bool,
    mark_clean: bool,
    baseline_meta: (u64, bool),
) -> BistreResult<CheckpointStats> {
    let stats = if !has_written && durability::wal_is_absent_or_empty(db_path) {
        CheckpointStats {
            busy: 0,
            log_frames: 0,
            checkpointed_frames: 0,
        }
    } else {
        if has_written {
            durability::run_writer_open_optimize(conn);
        }
        durability::checkpoint_truncate_checked_pool(conn, 8, Some(read_pool))?
    };
    if mark_clean {
        let (fts_stale, latest_cursor) = if has_written {
            boot_snapshot::load_boot_readonly_meta(conn)?
        } else {
            (baseline_meta.1, baseline_meta.0)
        };
        durability::write_clean_shutdown_sentinel(db_path, latest_cursor, fts_stale)?;
    } else {
        durability::remove_clean_shutdown_sentinel(db_path);
    }
    Ok(stats)
}

pub(crate) fn shutdown_unopened_writer(
    db_path: &Path,
    read_pool: &ReadPool,
    has_written: bool,
    mark_clean: bool,
    baseline_meta: (u64, bool),
) -> BistreResult<CheckpointStats> {
    if durability::wal_is_absent_or_empty(db_path) && (!has_written || !mark_clean) {
        if mark_clean {
            durability::write_clean_shutdown_sentinel(db_path, baseline_meta.0, baseline_meta.1)?;
        } else {
            durability::remove_clean_shutdown_sentinel(db_path);
        }
        return Ok(CheckpointStats {
            busy: 0,
            log_frames: 0,
            checkpointed_frames: 0,
        });
    }
    let conn = durability::open_configured_writer_clean(db_path)?;
    shutdown_writer_conn(
        &conn,
        db_path,
        read_pool,
        has_written,
        mark_clean,
        baseline_meta,
    )
}

pub(crate) fn evict_pending_conn(
    conn: Connection,
    boot_state: WriterBootState,
    db_path: &Path,
) -> BistreResult<()> {
    let mut deferred_open = false;
    let mut deferred_pragmas = boot_state == WriterBootState::CleanDeferred;
    let has_written = boot_state == WriterBootState::DirtyReady;
    let mut slot = Some(conn);
    shrink_evict_writer(
        &mut slot,
        db_path,
        has_written,
        &mut deferred_open,
        &mut deferred_pragmas,
    )
}

pub(crate) fn shrink_evict_writer(
    slot: &mut Option<Connection>,
    db_path: &Path,
    has_written: bool,
    deferred_open: &mut bool,
    deferred_pragmas: &mut bool,
) -> BistreResult<()> {
    let Some(conn) = slot.as_ref() else {
        return if *deferred_open {
            Ok(())
        } else {
            Err(writer_poisoned_error())
        };
    };
    if has_written {
        durability::run_writer_open_optimize(conn);
        if let Err(err) =
            conn.execute_batch("INSERT INTO nodes_fts(nodes_fts, rank) VALUES('merge', -4);")
        {
            tracing::debug!(error = %err, "idle FTS5 merge skipped during writer eviction");
        }
        if let Err(err) = conn.execute_batch("PRAGMA incremental_vacuum(64);") {
            tracing::debug!(error = %err, "idle incremental_vacuum skipped during writer eviction");
        }
    }
    if !durability::wal_is_absent_or_empty(db_path) {
        conn.query_row("PRAGMA wal_checkpoint(PASSIVE)", [], |_| Ok(()))
            .map_err(durability::map_sqlite_err)?;
    }
    conn.flush_prepared_statement_cache();
    durability::exec_batch(conn, "PRAGMA shrink_memory;")?;
    drop(slot.take());
    *deferred_open = true;
    *deferred_pragmas = true;
    Ok(())
}

fn execute_writer_task(
    actor: &WriterActor,
    task: WriteTask,
    slot: &mut Option<Connection>,
    db_path: &Path,
    deferred_open: &mut bool,
    deferred_pragmas: &mut bool,
    has_written: &mut bool,
) {
    if *deferred_open {
        match durability::open_configured_writer_clean(db_path) {
            Ok(c) => {
                *slot = Some(c);
                *deferred_open = false;
                actor.set_deferred_open(false);
            }
            Err(err) => {
                tracing::warn!(key = err.key.as_key(), "deferred writer open failed");
                task(Err(err));
                return;
            }
        }
    }
    if *deferred_pragmas && let Some(c) = slot.as_ref() {
        match durability::apply_deferred_writer_pragmas(c) {
            Ok(()) => *deferred_pragmas = false,
            Err(err) => {
                tracing::warn!(
                    key = err.key.as_key(),
                    "deferred writer pragma setup failed"
                );
                task(Err(err));
                return;
            }
        }
    }
    *has_written = true;
    task(Ok(slot));
}

pub(crate) fn spawn_writer_thread(
    actor: Arc<WriterActor>,
    conn: Option<Connection>,
    db_path: Arc<Path>,
    read_pool: ReadPool,
    boot_state: WriterBootState,
    baseline_meta: (u64, bool),
) -> BistreResult<JoinHandle<()>> {
    let mut thread_builder = std::thread::Builder::new().name("bistre-sqlite-writer".to_owned());
    if cfg!(target_os = "android") {
        thread_builder = thread_builder.stack_size(512 * 1024);
    }
    thread_builder
        .spawn(move || {
            run_writer_loop(
                &actor,
                conn,
                &db_path,
                &read_pool,
                boot_state,
                baseline_meta,
            );
        })
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "spawn_writer"))
}

struct WorkerExitGuard<'a> {
    actor: &'a WriterActor,
    completed: bool,
}

impl Drop for WorkerExitGuard<'_> {
    fn drop(&mut self) {
        if !self.completed {
            self.actor.finish_shutdown();
        }
    }
}

fn run_writer_loop(
    actor: &WriterActor,
    conn: Option<Connection>,
    db_path: &Path,
    read_pool: &ReadPool,
    boot_state: WriterBootState,
    baseline_meta: (u64, bool),
) {
    let mut exit_guard = WorkerExitGuard {
        actor,
        completed: false,
    };
    let mut slot = conn;
    let mut deferred_open = slot.is_none();
    let mut has_written = boot_state == WriterBootState::DirtyReady;
    let mut deferred_pragmas = slot.is_none() || boot_state == WriterBootState::CleanDeferred;
    loop {
        match actor.next_worker_action() {
            WorkerAction::Execute(task) => execute_writer_task(
                actor,
                task,
                &mut slot,
                db_path,
                &mut deferred_open,
                &mut deferred_pragmas,
                &mut has_written,
            ),
            WorkerAction::Evict => {
                let outcome = shrink_evict_writer(
                    &mut slot,
                    db_path,
                    has_written,
                    &mut deferred_open,
                    &mut deferred_pragmas,
                );
                if actor.finish_eviction(
                    outcome,
                    deferred_open && slot.is_none(),
                    has_written,
                    baseline_meta,
                ) {
                    exit_guard.completed = true;
                    break;
                }
            }
            WorkerAction::Shutdown(req) => {
                let stats = match slot.as_ref() {
                    Some(c) => shutdown_writer_conn(
                        c,
                        db_path,
                        read_pool,
                        has_written,
                        req.mark_clean,
                        baseline_meta,
                    ),
                    None if deferred_open => shutdown_unopened_writer(
                        db_path,
                        read_pool,
                        has_written,
                        req.mark_clean,
                        baseline_meta,
                    ),
                    None => Err(writer_poisoned_error()),
                };
                drop(slot.take());
                if let Some(reply) = req.reply
                    && reply.send(stats).is_err()
                {
                    tracing::debug!("storage shutdown reply receiver dropped");
                }
                actor.finish_shutdown();
                exit_guard.completed = true;
                break;
            }
        }
    }
}

/// Joins retired single-writer threads; a panic there is reported, never swallowed.
pub(crate) fn join_writers(handles: Vec<JoinHandle<()>>) {
    for handle in handles {
        if handle.join().is_err() {
            tracing::error!("storage writer thread panicked");
        }
    }
}
