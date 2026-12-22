//! Tests for Schema v22 (`steering_queue.lane` migration, lane-scoped draining,
//! non-destructive promotion, and race-safe pull-to-composer).

use bistre_protocol::{SteeringLane, ThreadMode};
use tempfile::tempdir;

use crate::durability::{open_writer_connection, verify_db_integrity};
use crate::{CURRENT_SCHEMA_VERSION, StorageHandle};

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[test]
fn v21_to_v22_migration_defaults_existing_steering_rows_to_follow_up_without_loss() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("upgrade_v21.sqlite");
    let thread_id = {
        let storage = StorageHandle::open(&db_path)?;
        let thread =
            storage.create_thread(None, "Migrate Steering", ThreadMode::Act, None, None)?;
        storage.shutdown()?;
        thread.id
    };
    {
        let conn = open_writer_connection(&db_path, false)?;
        conn.execute_batch(
            "DROP TABLE steering_queue;
             CREATE TABLE steering_queue (
                 id TEXT PRIMARY KEY,
                 thread_id TEXT NOT NULL,
                 run_id TEXT,
                 content TEXT NOT NULL,
                 attachments_json TEXT NOT NULL DEFAULT '[]',
                 status TEXT NOT NULL DEFAULT 'pending',
                 created_at_ms INTEGER NOT NULL,
                 FOREIGN KEY (thread_id) REFERENCES threads(id) ON DELETE CASCADE
             );",
        )?;
        conn.execute(
            "INSERT INTO steering_queue (id, thread_id, run_id, content, attachments_json, status, created_at_ms)
             VALUES ('legacy-1', ?1, NULL, 'Finish tests after reply', '[]', 'pending', 1000)",
            [&thread_id],
        )?;
        conn.pragma_update(None, "user_version", CURRENT_SCHEMA_VERSION - 1)?;
    }

    let upgraded = StorageHandle::open(&db_path)?;
    assert_eq!(upgraded.health()?.schema_version, CURRENT_SCHEMA_VERSION);
    let reader = upgraded.open_reader()?;
    verify_db_integrity(&reader, &db_path)?;
    drop(reader);

    let pending = upgraded.list_pending_steering(&thread_id)?;
    assert_eq!(pending.len(), 1);
    let first = pending.first().ok_or("expected migrated row")?;
    assert_eq!(first.id, "legacy-1");
    assert_eq!(first.content, "Finish tests after reply");
    assert_eq!(first.lane, SteeringLane::FollowUp);
    assert!(!upgraded.has_pending_steering_in_lane(&thread_id, SteeringLane::Steer)?);
    assert!(upgraded.has_pending_steering_in_lane(&thread_id, SteeringLane::FollowUp)?);
    Ok(())
}

#[test]
fn dual_lane_steering_drain_promote_and_race_safe_take() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("dual_lane.sqlite"))?;
    let thread = storage.create_thread(None, "Dual Lane", ThreadMode::Act, None, None)?;

    let f1 = storage.enqueue_steering_message(
        thread.id.clone(),
        None,
        "First follow-up",
        "[]".to_owned(),
        SteeringLane::FollowUp,
    )?;
    let s1 = storage.enqueue_steering_message(
        thread.id.clone(),
        None,
        "Urgent redirect",
        "[]".to_owned(),
        SteeringLane::Steer,
    )?;
    let f2 = storage.enqueue_steering_message(
        thread.id.clone(),
        None,
        "Second follow-up",
        "[]".to_owned(),
        SteeringLane::FollowUp,
    )?;

    // Tool-boundary drain consumes only `steer` lane and leaves `follow_up` queued.
    let drained_steer =
        storage.drain_pending_steering_in_lane(thread.id.clone(), SteeringLane::Steer)?;
    assert_eq!(drained_steer.len(), 1);
    assert_eq!(
        drained_steer.first().map(|m| m.id.as_str()),
        Some(s1.id.as_str())
    );
    assert!(!storage.has_pending_steering_in_lane(&thread.id, SteeringLane::Steer)?);
    assert_eq!(storage.list_pending_steering(&thread.id)?.len(), 2);

    // Race-safe take on an already-drained item returns None cleanly.
    assert_eq!(
        storage.take_pending_steering_message(thread.id.clone(), Some(s1.id))?,
        None
    );

    // Promote f1 to steer lane without removing it.
    let promoted = storage.promote_steering_lane(f1.id.clone(), SteeringLane::Steer)?;
    assert_eq!(promoted.as_ref().map(|m| m.lane), Some(SteeringLane::Steer));
    assert!(storage.has_pending_steering_in_lane(&thread.id, SteeringLane::Steer)?);

    // Pull latest pending item (f2) with steering_id = None.
    let latest = storage.take_pending_steering_message(thread.id.clone(), None)?;
    assert_eq!(latest.as_ref().map(|m| m.id.as_str()), Some(f2.id.as_str()));

    // Pull specific item (f1) with steering_id = Some(f1.id).
    let specific = storage.take_pending_steering_message(thread.id.clone(), Some(f1.id))?;
    assert_eq!(
        specific.as_ref().map(|m| m.content.as_str()),
        Some("First follow-up")
    );
    assert_eq!(storage.list_pending_steering(&thread.id)?, []);
    Ok(())
}
