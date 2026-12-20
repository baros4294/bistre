use bistre_protocol::{MoneyMicros, SpendPurpose};
use tempfile::tempdir;

use crate::StorageHandle;

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn seed_breakdown_ledger(storage: &StorageHandle) -> TestResult {
    storage.record_wallet_entry_with_usage(
        None,
        "prov-alpha".to_owned(),
        "test-chat-model".to_owned(),
        MoneyMicros::from_micros(1_200),
        100,
        50,
        "settled".to_owned(),
        SpendPurpose::Chat,
    )?;
    storage.record_wallet_entry_with_usage(
        None,
        "prov-beta".to_owned(),
        "test-reasoning-model".to_owned(),
        MoneyMicros::from_micros(4_500),
        300,
        200,
        "settled".to_owned(),
        SpendPurpose::Helper,
    )?;
    storage.record_wallet_entry_with_usage(
        None,
        "prov-alpha".to_owned(),
        "test-chat-model".to_owned(),
        MoneyMicros::from_micros(800),
        60,
        40,
        "settled".to_owned(),
        SpendPurpose::Title,
    )?;
    // Open reservation must be excluded from breakdown totals and every grouping.
    let _open = storage.reserve_wallet_spend_with_chat_cap(
        None,
        "prov-gamma".to_owned(),
        "test-local-model".to_owned(),
        MoneyMicros::from_micros(99_000),
        None,
        0,
        None,
        SpendPurpose::Summary,
    )?;
    Ok(())
}

#[test]
fn wallet_spend_breakdown_groups_sorts_and_excludes_open_reservations() -> TestResult {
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
            ("test-chat-model", 2, 160, 90, 2_000),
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
            (SpendPurpose::Title, 1, 800),
        ]
    );

    // Future window yields empty breakdown.
    let empty = storage.wallet_spend_breakdown(i64::MAX)?;
    assert_eq!(empty.total_requests, 0);
    assert_eq!(empty.total_cost, MoneyMicros::ZERO);
    assert_eq!(empty.by_model.len(), 0);
    assert_eq!(empty.by_provider.len(), 0);
    assert_eq!(empty.by_purpose.len(), 0);
    Ok(())
}

#[test]
fn wallet_spend_breakdown_breaks_purpose_ties_by_requests_then_canonical_order() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("breakdown_ties.db"))?;
    let record = |purpose: SpendPurpose, micros: i64| {
        storage.record_wallet_entry_with_usage(
            None,
            "prov-alpha".to_owned(),
            "test-chat-model".to_owned(),
            MoneyMicros::from_micros(micros),
            10,
            5,
            "settled".to_owned(),
            purpose,
        )
    };
    // Insert in reverse canonical order so SQLite row order cannot accidentally match SpendPurpose::ALL.
    record(SpendPurpose::Voice, 1_000)?;
    record(SpendPurpose::Title, 500)?;
    record(SpendPurpose::Title, 500)?;
    record(SpendPurpose::Chat, 1_000)?;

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
            (SpendPurpose::Voice, 1, 1_000),
        ]
    );
    Ok(())
}
