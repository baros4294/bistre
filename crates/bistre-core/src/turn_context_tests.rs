use super::*;

/// A daily or per-chat limit, or one that cannot be read, holds back the provider's
/// tools.
#[test]
fn any_spending_limit_counts_and_an_unreadable_one_counts_too()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("cap.sqlite"))?;
    assert!(
        spending_capped(&storage, "t1"),
        "the default daily limit counts"
    );
    let mut settings = storage.load_settings()?;
    settings.wallet_daily_ceiling_micros = None;
    storage.save_settings(settings)?;
    assert!(!spending_capped(&storage, "t1"));
    storage.set_kv_meta("thread_spend_limit:t1".to_owned(), "500000".to_owned())?;
    assert!(spending_capped(&storage, "t1"));
    assert!(!spending_capped(&storage, "t2"));
    storage.set_kv_meta("thread_spend_limit:t2".to_owned(), "lots".to_owned())?;
    assert!(
        spending_capped(&storage, "t2"),
        "a malformed limit fails closed"
    );
    settings = storage.load_settings()?;
    settings.wallet_daily_ceiling_micros = Some(MoneyMicros::from_micros(1_000_000));
    storage.save_settings(settings)?;
    assert!(spending_capped(&storage, "t3"));
    Ok(())
}
