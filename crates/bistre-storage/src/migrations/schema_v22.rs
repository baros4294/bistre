//! Idempotent `v21 -> v22` SQLite Expand migration and dual-lane steering queue operations.

use bistre_protocol::{BistreResult, SteeringLane, SteeringMessage};
use rusqlite::{OptionalExtension, Params, Transaction, params};

use crate::{StorageHandle, durability::map_sqlite_err, harness::map_steering_row};

const COLS: &str = "id, thread_id, run_id, content, attachments_json, status, lane, created_at_ms";

pub(crate) fn apply_v21_to_v22_tx(tx: &Transaction<'_>) -> BistreResult<()> {
    crate::schema::add_column_if_missing(
        tx,
        "steering_queue",
        "lane",
        "TEXT NOT NULL DEFAULT 'follow_up'",
    )?;
    tx.execute_batch("CREATE INDEX IF NOT EXISTS idx_steering_queue_thread_status_lane ON steering_queue (thread_id, status, lane, created_at_ms ASC);")
        .map_err(map_sqlite_err)
}

fn query_one(
    tx: &Transaction<'_>,
    clause: &str,
    p: impl Params,
) -> BistreResult<Option<SteeringMessage>> {
    tx.query_row(
        &format!("SELECT {COLS} FROM steering_queue WHERE {clause}"),
        p,
        map_steering_row,
    )
    .optional()
    .map_err(map_sqlite_err)
}

pub(crate) fn drain_steering_on(
    tx: &Transaction<'_>,
    tid: &str,
    lane: Option<SteeringLane>,
) -> BistreResult<Vec<SteeringMessage>> {
    let l = lane.map(SteeringLane::as_str);
    let mut items = crate::query_all(
        tx,
        &format!(
            "SELECT {COLS} FROM steering_queue WHERE thread_id = ?1 AND status = 'pending' AND (?2 IS NULL OR lane = ?2) ORDER BY created_at_ms ASC, rowid ASC"
        ),
        params![tid, l],
        map_steering_row,
    )?;
    if !items.is_empty() {
        tx.execute(
            "UPDATE steering_queue SET status = 'injected' WHERE thread_id = ?1 AND status = 'pending' AND (?2 IS NULL OR lane = ?2)",
            params![tid, l],
        )
        .map_err(map_sqlite_err)?;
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
        self.open_reader()?
            .query_row("SELECT EXISTS(SELECT 1 FROM steering_queue WHERE thread_id = ?1 AND status = 'pending' AND lane = ?2)", params![tid, lane.as_str()], |r| r.get(0))
            .map_err(map_sqlite_err)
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
        self.write_tx(move |tx| {
            let Some(mut msg) = query_one(tx, "id = ?1 AND status = 'pending'", [&id])? else {
                return Ok(None);
            };
            let n = tx
                .execute(
                    "UPDATE steering_queue SET lane = ?2 WHERE id = ?1 AND status = 'pending'",
                    params![&id, lane.as_str()],
                )
                .map_err(map_sqlite_err)?;
            msg.lane = lane;
            Ok((n > 0).then_some(msg))
        })
    }

    pub fn take_pending_steering_message(
        &self,
        tid: String,
        sid: Option<String>,
    ) -> BistreResult<Option<SteeringMessage>> {
        self.write_tx(move |tx| {
            let target = match sid.as_deref() {
                Some(id) => query_one(tx, "id = ?1 AND thread_id = ?2 AND status = 'pending'", params![id, &tid])?,
                None => query_one(tx, "thread_id = ?1 AND status = 'pending' ORDER BY created_at_ms DESC, rowid DESC LIMIT 1", [&tid])?,
            };
            let Some(mut msg) = target else { return Ok(None) };
            let n = tx.execute("UPDATE steering_queue SET status = 'cancelled' WHERE id = ?1 AND status = 'pending'", [&msg.id]).map_err(map_sqlite_err)?;
            "cancelled".clone_into(&mut msg.status);
            Ok((n > 0).then_some(msg))
        })
    }
}
