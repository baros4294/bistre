use bistre_protocol::{MoneyMicros, SpendPurpose};
use tempfile::tempdir;

use crate::StorageHandle;

type TestResult = Result<(), Box<dyn std::error::Error>>;

struct SettledRow<'a> {
    tid: Option<&'a str>,
    prov: &'a str,
    model: &'a str,
    micros: i64,
    in_tok: u64,
    out_tok: u64,
    purpose: SpendPurpose,
}

fn record_settled(s: &StorageHandle, row: &SettledRow<'_>) -> TestResult {
    s.record_wallet_entry_with_usage(
        row.tid.map(str::to_owned),
        row.prov.to_owned(),
        row.model.to_owned(),
        MoneyMicros::from_micros(row.micros),
        row.in_tok,
        row.out_tok,
        bistre_protocol::WalletLedgerStatus::Settled,
        row.purpose,
    )?;
    Ok(())
}

fn reserve_open(s: &StorageHandle, tid: Option<&str>, prov: &str, p: SpendPurpose) -> TestResult {
    let _open = s.reserve_wallet_spend_with_chat_cap(
        tid.map(str::to_owned),
        prov.to_owned(),
        "test-local-model".to_owned(),
        MoneyMicros::from_micros(99_000),
        None,
        0,
        None,
        p,
    )?;
    Ok(())
}

fn seed_breakdown_ledger(s: &StorageHandle) -> TestResult {
    record_settled(
        s,
        &SettledRow {
            tid: None,
            prov: "prov-alpha",
            model: "test-chat-model",
            micros: 1_200,
            in_tok: 100,
            out_tok: 50,
            purpose: SpendPurpose::Chat,
        },
    )?;
    record_settled(
        s,
        &SettledRow {
            tid: None,
            prov: "prov-beta",
            model: "test-reasoning-model",
            micros: 4_500,
            in_tok: 300,
            out_tok: 200,
            purpose: SpendPurpose::Helper,
        },
    )?;
    record_settled(
        s,
        &SettledRow {
            tid: None,
            prov: "prov-alpha",
            model: "test-chat-model",
            micros: 800,
            in_tok: 60,
            out_tok: 40,
            purpose: SpendPurpose::Title,
        },
    )?;
    reserve_open(s, None, "prov-gamma", SpendPurpose::Summary)
}

#[test]
fn wallet_breakdown_groups_excludes_reservations() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("breakdown.db"))?;
    seed_breakdown_ledger(&storage)?;

    let b = storage.wallet_spend_breakdown(0)?;
    assert_eq!(b.total_requests, 3);
    assert_eq!(b.total_input_tokens, 460);
    assert_eq!(b.total_output_tokens, 290);
    assert_eq!(b.total_cost, MoneyMicros::from_micros(6_500));

    let models: Vec<_> = b
        .by_model
        .iter()
        .map(|r| {
            (
                r.key.as_str(),
                r.requests,
                r.input_tokens,
                r.output_tokens,
                r.cost.as_micros(),
            )
        })
        .collect();
    assert_eq!(
        models,
        vec![
            ("test-reasoning-model", 1, 300, 200, 4_500),
            ("test-chat-model", 2, 160, 90, 2_000)
        ]
    );

    let providers: Vec<_> = b
        .by_provider
        .iter()
        .map(|r| (r.key.as_str(), r.requests, r.cost.as_micros()))
        .collect();
    assert_eq!(
        providers,
        vec![("prov-beta", 1, 4_500), ("prov-alpha", 2, 2_000)]
    );

    let purposes: Vec<_> = b
        .by_purpose
        .iter()
        .map(|r| (r.purpose, r.requests, r.cost.as_micros()))
        .collect();
    assert_eq!(
        purposes,
        vec![
            (SpendPurpose::Helper, 1, 4_500),
            (SpendPurpose::Chat, 1, 1_200),
            (SpendPurpose::Title, 1, 800)
        ]
    );

    let empty = storage.wallet_spend_breakdown(i64::MAX)?;
    assert_eq!(empty.total_requests, 0);
    assert_eq!(empty.total_cost, MoneyMicros::ZERO);
    assert_eq!(empty.by_model.len(), 0);
    assert_eq!(empty.by_provider.len(), 0);
    assert_eq!(empty.by_purpose.len(), 0);
    Ok(())
}

#[test]
fn wallet_breakdown_breaks_ties_canonically() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("breakdown_ties.db"))?;
    for (p, m) in [
        (SpendPurpose::Voice, 1_000),
        (SpendPurpose::Title, 500),
        (SpendPurpose::Title, 500),
        (SpendPurpose::Chat, 1_000),
    ] {
        record_settled(
            &storage,
            &SettledRow {
                tid: None,
                prov: "prov-alpha",
                model: "test-chat-model",
                micros: m,
                in_tok: 10,
                out_tok: 5,
                purpose: p,
            },
        )?;
    }

    let b = storage.wallet_spend_breakdown(0)?;
    let purposes: Vec<_> = b
        .by_purpose
        .iter()
        .map(|r| (r.purpose, r.requests, r.cost.as_micros()))
        .collect();
    assert_eq!(
        purposes,
        vec![
            (SpendPurpose::Title, 2, 1_000),
            (SpendPurpose::Chat, 1, 1_000),
            (SpendPurpose::Voice, 1, 1_000)
        ]
    );
    Ok(())
}

#[test]
fn wallet_breakdown_buckets_utc_empty_ranges() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("daily.db");
    let storage = StorageHandle::open(db_path.clone())?;
    seed_breakdown_ledger(&storage)?;

    let conn = rusqlite::Connection::open(&db_path)?;
    let (day1_ms, day2_ms) = (1_767_225_600_000_i64, 1_767_312_000_000_i64);
    for (sql, ts) in [
        (
            "UPDATE wallet_ledger SET created_at_ms = ?1 WHERE purpose IN ('chat', 'title')",
            day1_ms,
        ),
        (
            "UPDATE wallet_ledger SET created_at_ms = ?1 WHERE purpose = 'helper'",
            day2_ms,
        ),
        (
            "UPDATE wallet_ledger SET created_at_ms = ?1 WHERE status = 'reserved'",
            day1_ms,
        ),
    ] {
        conn.execute(sql, [ts])?;
    }

    let b = storage.wallet_spend_breakdown(day1_ms)?;
    let days: Vec<_> = b
        .by_day
        .iter()
        .map(|d| {
            (
                d.day_utc.as_str(),
                d.requests,
                d.input_tokens,
                d.output_tokens,
                d.cost.as_micros(),
            )
        })
        .collect();
    assert_eq!(
        days,
        vec![
            ("2026-01-01", 2, 160, 90, 2_000),
            ("2026-01-02", 1, 300, 200, 4_500)
        ]
    );

    let empty = storage.wallet_spend_breakdown(day2_ms + 86_400_000)?;
    assert_eq!(empty.by_day.len(), 0);
    Ok(())
}

#[test]
fn export_wallet_ledger_csv_json_settled() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("export.db"))?;
    record_settled(
        &storage,
        &SettledRow {
            tid: Some("thread-1"),
            prov: "prov, \"quoted\"",
            model: "test-chat-model",
            micros: 2_500,
            in_tok: 120,
            out_tok: 80,
            purpose: SpendPurpose::Chat,
        },
    )?;
    reserve_open(
        &storage,
        Some("thread-1"),
        "prov-reserved",
        SpendPurpose::Helper,
    )?;

    let csv = storage.export_wallet_ledger(0, "csv")?;
    let lines: Vec<&str> = csv.lines().collect();
    assert_eq!(lines.len(), 2, "header + 1 settled row (reserved excluded)");
    assert!(lines.first().is_some_and(|h| {
        h.starts_with("id,created_at_ms,day_utc,thread_id,provider_id,model_id,")
    }));
    assert!(
        lines
            .get(1)
            .is_some_and(|r| r.contains("\"prov, \"\"quoted\"\"\""))
    );
    assert!(!csv.contains("prov-reserved"));

    let json = storage.export_wallet_ledger(0, "JSON")?;
    let parsed: serde_json::Value = serde_json::from_str(&json)?;
    let arr = parsed.as_array().ok_or("expected json array")?;
    assert_eq!(arr.len(), 1);
    let first = arr.first().ok_or("expected first json row")?;
    assert_eq!(
        first.get("provider_id").and_then(serde_json::Value::as_str),
        Some("prov, \"quoted\"")
    );
    assert_eq!(
        first.get("cost_micros").and_then(serde_json::Value::as_i64),
        Some(2_500)
    );

    let bad = storage.export_wallet_ledger(0, "xml");
    assert!(bad.is_err());
    Ok(())
}

#[test]
fn wallet_breakdown_single_query_and_unknown_purpose_error() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("breakdown_single.db");
    let storage = StorageHandle::open_test_ephemeral(&db_path)?;
    seed_breakdown_ledger(&storage)?;

    let (breakdown, queries) =
        crate::query_util::capture_sql_queries(|| storage.wallet_spend_breakdown(0));
    let breakdown = breakdown?;
    assert_eq!(
        queries.len(),
        1,
        "wallet_spend_breakdown must execute one wallet_ledger query, got {}: {queries:?}",
        queries.len()
    );
    assert_eq!(breakdown.total_requests, 3);
    assert_eq!(breakdown.total_cost, MoneyMicros::from_micros(6_500));

    let conn = rusqlite::Connection::open(&db_path)?;
    conn.execute(
        "UPDATE wallet_ledger SET purpose = 'unknown_future_purpose' WHERE status != 'reserved'",
        [],
    )?;
    let err = storage
        .wallet_spend_breakdown(0)
        .err()
        .ok_or("unknown spend purpose must fail")?;
    assert_eq!(
        err.key,
        bistre_protocol::DiagnosticKey::StorageMigrationFailed
    );
    assert_eq!(err.detail_code.as_deref(), Some("wallet_purpose"));
    Ok(())
}
