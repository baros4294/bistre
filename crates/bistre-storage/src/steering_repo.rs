//! Dual-lane steering queue operations (`steering_queue`).

use bistre_protocol::{BistreResult, SteeringLane, SteeringMessage};
use rusqlite::{Connection, Transaction, params};

use crate::{
    StorageHandle, harness::map_steering_row, query_all, query_opt, thread_repo::exec_cached,
};

pub(crate) const PENDING_STEERING_ALL_SQL: &str = "SELECT id, thread_id, run_id, content, attachments_json, status, lane, created_at_ms FROM steering_queue WHERE thread_id = ?1 AND status = 'pending' ORDER BY created_at_ms ASC, rowid ASC";
pub(crate) const PENDING_STEERING_BY_LANE_SQL: &str = "SELECT id, thread_id, run_id, content, attachments_json, status, lane, created_at_ms FROM steering_queue WHERE thread_id = ?1 AND status = 'pending' AND lane = ?2 ORDER BY created_at_ms ASC, rowid ASC";
pub(crate) const DRAIN_STEERING_ALL_SQL: &str =
    "UPDATE steering_queue SET status = 'injected' WHERE thread_id = ?1 AND status = 'pending'";
pub(crate) const DRAIN_STEERING_BY_LANE_SQL: &str = "UPDATE steering_queue SET status = 'injected' WHERE thread_id = ?1 AND status = 'pending' AND lane = ?2";
const PROMOTE_STEERING_LANE_SQL: &str = "UPDATE steering_queue SET lane = ?2 WHERE id = ?1 AND status = 'pending' RETURNING id, thread_id, run_id, content, attachments_json, status, lane, created_at_ms";
pub(crate) const TAKE_PENDING_STEERING_LATEST_SQL: &str = "UPDATE steering_queue SET status = 'cancelled' WHERE id = (SELECT id FROM steering_queue WHERE thread_id = ?1 AND status = 'pending' ORDER BY created_at_ms DESC, rowid DESC LIMIT 1) RETURNING id, thread_id, run_id, content, attachments_json, status, lane, created_at_ms";
pub(crate) const TAKE_PENDING_STEERING_BY_ID_SQL: &str = "UPDATE steering_queue SET status = 'cancelled' WHERE id = ?2 AND thread_id = ?1 AND status = 'pending' RETURNING id, thread_id, run_id, content, attachments_json, status, lane, created_at_ms";

pub(crate) fn pending_steering_on(
    conn: &Connection,
    tid: &str,
    lane: Option<SteeringLane>,
) -> BistreResult<Vec<SteeringMessage>> {
    match lane {
        Some(l) => query_all(
            conn,
            PENDING_STEERING_BY_LANE_SQL,
            params![tid, l.as_str()],
            map_steering_row,
        ),
        None => query_all(conn, PENDING_STEERING_ALL_SQL, [tid], map_steering_row),
    }
}

pub(crate) fn drain_steering_on(
    tx: &Transaction<'_>,
    tid: &str,
    lane: Option<SteeringLane>,
) -> BistreResult<Vec<SteeringMessage>> {
    let mut items = pending_steering_on(tx, tid, lane)?;
    if !items.is_empty() {
        match lane {
            Some(l) => exec_cached(tx, DRAIN_STEERING_BY_LANE_SQL, params![tid, l.as_str()])?,
            None => exec_cached(tx, DRAIN_STEERING_ALL_SQL, [tid])?,
        };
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
        self.write(move |c| {
            query_opt(
                c,
                PROMOTE_STEERING_LANE_SQL,
                params![id, lane.as_str()],
                map_steering_row,
            )
        })
    }

    pub fn take_pending_steering_message(
        &self,
        tid: String,
        sid: Option<String>,
    ) -> BistreResult<Option<SteeringMessage>> {
        self.write(move |c| match sid {
            Some(id) => query_opt(
                c,
                TAKE_PENDING_STEERING_BY_ID_SQL,
                params![tid, id],
                map_steering_row,
            ),
            None => query_opt(c, TAKE_PENDING_STEERING_LATEST_SQL, [tid], map_steering_row),
        })
    }
}
