//! Dual-lane steering queue operations (`steering_queue`).

use bistre_protocol::{BistreResult, DiagnosticKey, SteeringLane, SteeringMessage};
use rusqlite::{Connection, Transaction, params};
use uuid::Uuid;

use crate::durability::err_detail;
use crate::{StorageHandle, now_unix_ms, query_all, query_opt, thread_repo::exec_cached};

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
    /// Enqueues a mid-stream user steering or follow-up message persisted in SQLite WAL.
    pub fn enqueue_steering_message(
        &self,
        thread_id: String,
        run_id: Option<String>,
        content: &str,
        attachments_json: String,
        lane: SteeringLane,
    ) -> BistreResult<SteeringMessage> {
        let clean = content.trim().to_owned();
        let trimmed_att = attachments_json.trim();
        let has_payload = !trimmed_att.is_empty() && trimmed_att != "[]";
        if clean.is_empty() && !has_payload {
            return Err(err_detail(
                DiagnosticKey::InvalidInput,
                "empty_steering_message",
            ));
        }
        let now = now_unix_ms();
        let msg = SteeringMessage {
            id: Uuid::now_v7().to_string(),
            thread_id,
            run_id,
            content: clean,
            attachments_json,
            status: "pending".to_owned(),
            lane,
            created_at_ms: now,
        };
        self.write(move |conn| {
            exec_cached(
                conn,
                "INSERT INTO steering_queue (id, thread_id, run_id, content, attachments_json, status, lane, created_at_ms) VALUES (?1, ?2, ?3, ?4, ?5, 'pending', ?6, ?7)",
                params![msg.id, msg.thread_id, msg.run_id, msg.content, msg.attachments_json, msg.lane.as_str(), now],
            )?;
            Ok(msg)
        })
    }

    /// Lists pending steering messages for a thread in FIFO order.
    pub fn list_pending_steering(&self, thread_id: &str) -> BistreResult<Vec<SteeringMessage>> {
        pending_steering_on(&*self.open_reader()?, thread_id, None)
    }

    /// Atomically pops all pending steering messages for a thread and marks them `injected`.
    pub fn drain_pending_steering(&self, thread_id: String) -> BistreResult<Vec<SteeringMessage>> {
        self.write_tx(move |tx| drain_steering_on(tx, &thread_id, None))
    }

    /// Cancels and removes a pending steering message before it is injected.
    pub fn delete_steering_message(&self, steering_id: String) -> BistreResult<()> {
        let sql = "UPDATE steering_queue SET status = 'cancelled' WHERE id = ?1";
        self.write_exec(sql, [steering_id]).map(|_| ())
    }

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

fn map_steering_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<SteeringMessage> {
    Ok(SteeringMessage {
        id: row.get(0)?,
        thread_id: row.get(1)?,
        run_id: row.get(2)?,
        content: row.get(3)?,
        attachments_json: row.get(4)?,
        status: row.get(5)?,
        lane: crate::query_util::parse_sql_enum(
            6,
            &row.get::<_, String>(6)?,
            SteeringLane::try_parse,
            "steering_lane",
        )?,
        created_at_ms: row.get(7)?,
    })
}
