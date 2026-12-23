//! Idempotent `v22 -> v23` SQLite Expand migration and dual-lane steering queue operations.

use bistre_protocol::{BistreResult, SteeringLane, SteeringMessage};
use rusqlite::{Connection, Transaction, params};

use crate::{
    StorageHandle, durability::map_sqlite_err, harness::map_steering_row, query_all, query_opt,
    thread_repo::exec_cached,
};

const COLS: &str = "id, thread_id, run_id, content, attachments_json, status, lane, created_at_ms";

pub(crate) fn apply_v22_to_v23_tx(tx: &Transaction<'_>) -> BistreResult<()> {
    let col = "TEXT NOT NULL DEFAULT 'follow_up'";
    crate::schema::add_column_if_missing(tx, "steering_queue", "lane", col)?;
    tx.execute_batch("CREATE INDEX IF NOT EXISTS idx_steering_queue_thread_status_lane ON steering_queue (thread_id, status, lane, created_at_ms ASC);")
        .map_err(map_sqlite_err)
}

pub(crate) fn pending_steering_on(
    conn: &Connection,
    tid: &str,
    lane: Option<SteeringLane>,
) -> BistreResult<Vec<SteeringMessage>> {
    let sql = format!(
        "SELECT {COLS} FROM steering_queue WHERE thread_id = ?1 AND status = 'pending' AND (?2 IS NULL OR lane = ?2) ORDER BY created_at_ms ASC, rowid ASC"
    );
    query_all(
        conn,
        &sql,
        params![tid, lane.map(SteeringLane::as_str)],
        map_steering_row,
    )
}

pub(crate) fn drain_steering_on(
    tx: &Transaction<'_>,
    tid: &str,
    lane: Option<SteeringLane>,
) -> BistreResult<Vec<SteeringMessage>> {
    let mut items = pending_steering_on(tx, tid, lane)?;
    if !items.is_empty() {
        exec_cached(
            tx,
            "UPDATE steering_queue SET status = 'injected' WHERE thread_id = ?1 AND status = 'pending' AND (?2 IS NULL OR lane = ?2)",
            params![tid, lane.map(SteeringLane::as_str)],
        )?;
        for m in &mut items {
            "injected".clone_into(&mut m.status);
        }
    }
    Ok(items)
}

impl StorageHandle {
    pub fn has_pending_steering_in_lane(
        &self,
        tid: &str,
        lane: SteeringLane,
    ) -> BistreResult<bool> {
        let sql = "SELECT EXISTS(SELECT 1 FROM steering_queue WHERE thread_id = ?1 AND status = 'pending' AND lane = ?2)";
        crate::query_one(
            &*self.open_reader()?,
            sql,
            params![tid, lane.as_str()],
            |r| r.get(0),
        )
    }

    pub fn drain_pending_steering_in_lane(
        &self,
        tid: String,
        lane: SteeringLane,
    ) -> BistreResult<Vec<SteeringMessage>> {
        self.write_tx(move |tx| drain_steering_on(tx, &tid, Some(lane)))
    }

    pub fn promote_steering_lane(
        &self,
        id: String,
        lane: SteeringLane,
    ) -> BistreResult<Option<SteeringMessage>> {
        let sql = format!(
            "UPDATE steering_queue SET lane = ?2 WHERE id = ?1 AND status = 'pending' RETURNING {COLS}"
        );
        self.write(move |c| query_opt(c, &sql, params![id, lane.as_str()], map_steering_row))
    }

    pub fn take_pending_steering_message(
        &self,
        tid: String,
        sid: Option<String>,
    ) -> BistreResult<Option<SteeringMessage>> {
        let sql = format!(
            "UPDATE steering_queue SET status = 'cancelled' WHERE id = (SELECT id FROM steering_queue WHERE thread_id = ?1 AND status = 'pending' AND (?2 IS NULL OR id = ?2) ORDER BY created_at_ms DESC, rowid DESC LIMIT 1) RETURNING {COLS}"
        );
        self.write(move |c| query_opt(c, &sql, params![tid, sid], map_steering_row))
    }
}
