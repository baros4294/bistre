//! Unit tests for shared thread blob validation and opening (`tools/tool_spill.rs`).

use std::path::Path;

use bistre_protocol::{BistreResult, DiagnosticKey};
use tempfile::tempdir;

use super::{grep_thread_blob, read_thread_blob, thread_blob_prefix, write_blob_atomically};
use crate::tools::ToolExecutionOutput;

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn seed_blob(
    data_dir: &Path,
    thread_id: &str,
    suffix: &str,
    body: &str,
) -> Result<String, Box<dyn std::error::Error>> {
    let filename = format!("{}{suffix}", thread_blob_prefix(thread_id));
    write_blob_atomically(&data_dir.join("tool_blobs"), &filename, body.as_bytes())?;
    Ok(filename)
}

fn assert_blob_err(
    res: BistreResult<ToolExecutionOutput>,
    expected_key: DiagnosticKey,
    expected_detail: &str,
) -> TestResult {
    let Err(err) = res else {
        return Err(format!("expected {expected_key:?} ({expected_detail}), got Ok").into());
    };
    assert_eq!(err.key, expected_key);
    assert_eq!(err.detail_code.as_deref(), Some(expected_detail));
    Ok(())
}

#[test]
fn same_thread_read_and_grep_handle_optional_blob_prefix() -> TestResult {
    let dir = tempdir()?;
    let filename = seed_blob(
        dir.path(),
        "thread-a",
        "call_1.txt",
        "alpha\nbeta needle\ngamma\n",
    )?;

    let read_out = read_thread_blob(dir.path(), "thread-a", &filename, Some(1), Some(2))?;
    assert!(read_out.ok);
    assert_eq!(read_out.summary, format!("read blob:{filename} L1-2"));
    assert!(read_out.output_text.contains("1: alpha\n2: beta needle\n"));

    let trimmed_read = read_thread_blob(
        dir.path(),
        "thread-a",
        &format!("  {filename}  "),
        Some(2),
        Some(2),
    )?;
    assert!(trimmed_read.output_text.contains("2: beta needle\n"));

    let grep_plain = grep_thread_blob(dir.path(), "thread-a", &filename, "needle", None)?;
    assert!(grep_plain.ok);
    assert!(grep_plain.output_text.contains("2: beta needle\n"));

    let grep_prefixed = grep_thread_blob(
        dir.path(),
        "thread-a",
        &format!("  blob:{filename}  "),
        "needle",
        None,
    )?;
    assert!(grep_prefixed.ok);
    assert!(grep_prefixed.output_text.contains("2: beta needle\n"));
    Ok(())
}

#[test]
fn cross_thread_and_double_blob_prefix_are_denied() -> TestResult {
    let dir = tempdir()?;
    let filename = seed_blob(dir.path(), "thread-a", "call_2.txt", "secret line\n")?;

    assert_blob_err(
        read_thread_blob(dir.path(), "thread-b", &filename, None, None),
        DiagnosticKey::ToolPathDenied,
        "blob_access_denied",
    )?;
    assert_blob_err(
        grep_thread_blob(
            dir.path(),
            "thread-b",
            &format!("blob:{filename}"),
            "secret",
            None,
        ),
        DiagnosticKey::ToolPathDenied,
        "blob_access_denied",
    )?;
    // `read` strips one `blob:` prefix at dispatch, so a remaining `blob:` prefix must be denied.
    assert_blob_err(
        read_thread_blob(
            dir.path(),
            "thread-a",
            &format!("blob:{filename}"),
            None,
            None,
        ),
        DiagnosticKey::ToolPathDenied,
        "blob_access_denied",
    )?;
    assert_blob_err(
        grep_thread_blob(
            dir.path(),
            "thread-a",
            &format!("blob:blob:{filename}"),
            "secret",
            None,
        ),
        DiagnosticKey::ToolPathDenied,
        "blob_access_denied",
    )?;
    Ok(())
}

#[test]
fn invalid_blob_names_and_extensions_are_denied() -> TestResult {
    let dir = tempdir()?;
    let prefix = thread_blob_prefix("thread-a");
    let too_long = format!("{prefix}{}.txt", "a".repeat(120));
    let invalid_names = [
        String::new(),
        "   ".to_owned(),
        format!("{prefix}call.log"),
        format!("{prefix}call"),
        format!("{prefix}../escape.txt"),
        format!("{prefix}sub/file.txt"),
        format!("{prefix}bad name.txt"),
        format!("{prefix}bad:name.txt"),
        too_long,
    ];

    for bad in &invalid_names {
        assert_blob_err(
            read_thread_blob(dir.path(), "thread-a", bad, None, None),
            DiagnosticKey::ToolPathDenied,
            "blob_access_denied",
        )?;
        assert_blob_err(
            grep_thread_blob(dir.path(), "thread-a", bad, "x", None),
            DiagnosticKey::ToolPathDenied,
            "blob_access_denied",
        )?;
    }
    Ok(())
}

#[test]
fn missing_blob_and_missing_directory_return_not_found() -> TestResult {
    let dir = tempdir()?;
    let missing = format!("{}missing.txt", thread_blob_prefix("thread-a"));

    assert_blob_err(
        read_thread_blob(dir.path(), "thread-a", &missing, None, None),
        DiagnosticKey::StorageNotFound,
        "blob_not_found",
    )?;
    assert_blob_err(
        grep_thread_blob(
            dir.path(),
            "thread-a",
            &format!("blob:{missing}"),
            "x",
            None,
        ),
        DiagnosticKey::StorageNotFound,
        "blob_not_found",
    )?;

    let _existing = seed_blob(dir.path(), "thread-a", "present.txt", "ok\n")?;
    assert_blob_err(
        read_thread_blob(dir.path(), "thread-a", &missing, None, None),
        DiagnosticKey::StorageNotFound,
        "blob_not_found",
    )?;
    assert_blob_err(
        grep_thread_blob(dir.path(), "thread-a", &missing, "x", None),
        DiagnosticKey::StorageNotFound,
        "blob_not_found",
    )?;
    Ok(())
}

#[test]
fn write_blob_atomically_enforces_filename_confinement_and_utf8_spill_bounds() -> TestResult {
    let dir = tempdir()?;
    let blobs = dir.path().join("tool_blobs");
    for bad in ["../escape.txt", "sub/file.txt", "bad.log", "a..b.txt", ""] {
        let err = write_blob_atomically(&blobs, bad, b"data");
        assert!(err.is_err(), "expected confinement error for {bad}");
    }

    let utf8_body = "a\u{1EA1}\u{1F680}".repeat(2_000);
    let preview = super::spill_large_output_with_cap(dir.path(), "thread-u", "///", &utf8_body, 17);
    assert!(preview.contains("blob:"));
    assert!(preview.contains("[..."));

    let entries: Vec<_> = std::fs::read_dir(&blobs)?.collect::<Result<Vec<_>, _>>()?;
    assert_eq!(entries.len(), 1);
    let saved_path = entries
        .first()
        .map(std::fs::DirEntry::path)
        .ok_or("missing spilled file")?;
    let saved_text = std::fs::read_to_string(&saved_path)?;
    assert!(saved_text.len() <= 17);
    assert!(utf8_body.starts_with(&saved_text));
    Ok(())
}

#[test]
fn copy_thread_blobs_for_fork_copies_regular_files_and_skips_symlinks() -> TestResult {
    let dir = tempdir()?;
    let filename = seed_blob(dir.path(), "src-thread", "call_fork.txt", "hello fork\n")?;

    #[cfg(unix)]
    {
        let target = dir.path().join("outside.txt");
        bistre_protocol::atomic_write_bytes_private(&target, b"secret")?;
        let link_name = format!("{}link.txt", thread_blob_prefix("src-thread"));
        std::os::unix::fs::symlink(&target, dir.path().join("tool_blobs").join(link_name))?;
    }

    let copied = super::copy_thread_blobs_for_fork(dir.path(), "src-thread", "dst-thread");
    assert_eq!(copied, 1);

    let dst_name = filename.replace(
        &thread_blob_prefix("src-thread"),
        &thread_blob_prefix("dst-thread"),
    );
    let read_out = read_thread_blob(dir.path(), "dst-thread", &dst_name, Some(1), Some(5))?;
    assert!(read_out.output_text.contains("1: hello fork"));
    Ok(())
}
