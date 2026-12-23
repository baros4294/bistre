use super::*;

#[test]
fn normalized_cwd_matches_canonical_current_dir() -> Result<(), Box<dyn std::error::Error>> {
    let cwd = std::env::current_dir()?;
    let expected = canonicalize_or_normalize(&cwd);
    let actual = normalized_cwd().ok_or("normalized_cwd returned None")?;
    assert!(!actual.as_os_str().is_empty());
    assert!(actual.is_absolute());
    assert_eq!(actual, expected);
    assert!(same_dir(&actual, &cwd));
    Ok(())
}

#[test]
fn canonicalize_helpers_and_same_dir_distinguish_existing_and_missing_paths()
-> Result<(), Box<dyn std::error::Error>> {
    let dir_a = tempfile::tempdir()?;
    let dir_b = tempfile::tempdir()?;
    let missing = dir_a.path().join("does-not-exist");

    let canon_a = canonicalize_norm(dir_a.path()).ok_or("expected canonical path for dir_a")?;
    assert_eq!(canonicalize_or_normalize(dir_a.path()), canon_a);
    assert!(canonicalize_norm(&missing).is_none());
    assert_eq!(canonicalize_or_normalize(&missing), missing);
    assert!(same_dir(dir_a.path(), &canon_a));
    assert!(!same_dir(dir_a.path(), dir_b.path()));
    Ok(())
}
