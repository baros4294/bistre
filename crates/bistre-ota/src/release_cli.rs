//! Release CLI logic for the OTA manifest v2 binary (`src/bin/ota_manifest.rs`).

use std::path::{Path, PathBuf};
use std::process::ExitCode;

use super::ota_manifest::build_release_manifest;
use super::release_notes::{RenderNotesInput, extract_changelog_section, render_release_notes};
use super::release_verify::{verify_post_sign, verify_pre_sign};
use super::updater::OFFICIAL_RELEASE_PUBKEY_B64;

/// Maximum release notes markdown size (512 KiB) embedded in an OTA manifest.
const MAX_RELEASE_NOTES_BYTES: usize = 512 * 1024;
/// Maximum raw GitHub notes file size (2 MiB).
const MAX_RAW_NOTES_BYTES: usize = 2 * 1024 * 1024;

#[expect(
    clippy::print_stderr,
    reason = "release CLI reports the diagnostic key of a failure to the CI log"
)]
fn fail(what: &str, err: &dyn std::fmt::Display) -> ExitCode {
    eprintln!("ota_manifest {what} failed: {err}");
    ExitCode::FAILURE
}

#[expect(
    clippy::print_stdout,
    reason = "release CLI prints confirmation or rendered release notes to stdout"
)]
fn print_stdout_raw(text: &str) -> ExitCode {
    print!("{text}");
    ExitCode::SUCCESS
}

#[expect(
    clippy::print_stdout,
    reason = "release CLI prints one confirmation line to the CI log"
)]
fn done(line: &str) -> ExitCode {
    println!("{line}");
    ExitCode::SUCCESS
}

fn next_flag_value<'a>(
    args: &'a [&'a str],
    idx: &mut usize,
    flag: &str,
) -> Result<&'a str, String> {
    *idx += 1;
    args.get(*idx)
        .copied()
        .ok_or_else(|| format!("option `{flag}` requires a value"))
}

fn run_build(args: &[&str]) -> ExitCode {
    let [dist, tag, repo, rest @ ..] = args else {
        return fail("usage", &"build <dist> <tag> <repo> [notes_file]");
    };
    let notes = match rest.first() {
        Some(path) => {
            match bistre_protocol::read_bounded_to_string(Path::new(path), MAX_RELEASE_NOTES_BYTES)
            {
                Ok(text) => text,
                Err(err) => return fail("build", &err),
            }
        }
        None => String::new(),
    };
    let manifest =
        match build_release_manifest(Path::new(dist), tag, crate::OTA_VERSION, repo, &notes) {
            Ok(m) => m,
            Err(err) => return fail("build", &err),
        };
    let compact = match serde_json::to_vec(&manifest) {
        Ok(b) => b,
        Err(err) => return fail("build", &err),
    };
    let json = bistre_protocol::indent_compact_json(&compact);
    if let Err(err) = bistre_protocol::atomic_write_bytes(
        &Path::new(dist).join("manifest.json"),
        (json + "\n").as_bytes(),
    ) {
        return fail("build", &err);
    }
    let expiry = manifest.expires_at_unix_ms.unwrap_or(0);
    done(&format!(
        "manifest.json written for {tag} (expires_at_unix_ms={expiry})"
    ))
}

fn run_render_notes(args: &[&str]) -> ExitCode {
    let mut dist_dir: Option<PathBuf> = None;
    let mut tag: Option<String> = None;
    let mut repo: Option<String> = None;
    let mut raw_notes_path: Option<PathBuf> = None;
    let mut changelog_path = PathBuf::from("CHANGELOG.md");
    let mut output_path: Option<PathBuf> = None;
    let mut idx = 0_usize;
    while let Some(&flag) = args.get(idx) {
        let parsed = match flag {
            "--dist-dir" => {
                next_flag_value(args, &mut idx, flag).map(|v| dist_dir = Some(v.into()))
            }
            "--tag" => {
                next_flag_value(args, &mut idx, flag).map(|v| tag = Some(v.trim().to_owned()))
            }
            "--repo" => {
                next_flag_value(args, &mut idx, flag).map(|v| repo = Some(v.trim().to_owned()))
            }
            "--raw-notes" => {
                next_flag_value(args, &mut idx, flag).map(|v| raw_notes_path = Some(v.into()))
            }
            "--changelog" => {
                next_flag_value(args, &mut idx, flag).map(|v| changelog_path = PathBuf::from(v))
            }
            "--output" => {
                next_flag_value(args, &mut idx, flag).map(|v| output_path = Some(v.into()))
            }
            other => Err(format!("unknown render-notes option `{other}`")),
        };
        if let Err(err) = parsed {
            return fail("render-notes", &err);
        }
        idx += 1;
    }
    let (Some(dist), Some(tag), Some(repo)) = (dist_dir, tag, repo) else {
        return fail(
            "usage",
            &"render-notes --dist-dir <dir> --tag <tag> --repo <repo> [--raw-notes <file>] [--changelog <file>] [--output <file>]",
        );
    };
    let raw_notes = match raw_notes_path {
        Some(path)
            if !path.as_os_str().is_empty()
                && std::fs::metadata(&path).is_ok_and(|m| m.is_file()) =>
        {
            match bistre_protocol::read_bounded_to_string(&path, MAX_RAW_NOTES_BYTES) {
                Ok(text) => text,
                Err(err) => return fail("render-notes", &err),
            }
        }
        Some(_) | None => String::new(),
    };
    let curated = if changelog_path.as_os_str().is_empty() {
        String::new()
    } else {
        extract_changelog_section(&changelog_path, &tag)
    };
    let rendered = render_release_notes(&RenderNotesInput {
        dist_dir: &dist,
        tag: &tag,
        repo: &repo,
        raw_notes: &raw_notes,
        pubkey: OFFICIAL_RELEASE_PUBKEY_B64,
        curated_section: &curated,
    });
    if let Some(out) = output_path {
        if let Some(parent) = out.parent()
            && !parent.as_os_str().is_empty()
            && let Err(err) = std::fs::create_dir_all(parent)
        {
            return fail("render-notes", &err);
        }
        if let Err(err) = bistre_protocol::atomic_write_bytes(&out, rendered.as_bytes()) {
            return fail("render-notes", &err);
        }
        return done(&format!("release notes written to {}", out.display()));
    }
    print_stdout_raw(&rendered)
}

fn env_var_or_empty(key: &str) -> String {
    match std::env::var(key) {
        Ok(val) if !val.trim().is_empty() => val,
        Ok(_) | Err(_) => String::new(),
    }
}

fn run_verify_pre_sign(args: &[&str]) -> ExitCode {
    let mut manifest = PathBuf::from("unsigned-manifest/manifest.json");
    let mut dist_dir = PathBuf::from("dist");
    let mut tag = env_var_or_empty("RELEASE_TAG");
    let mut repo = env_var_or_empty("GITHUB_REPOSITORY");
    let mut idx = 0_usize;
    while let Some(&flag) = args.get(idx) {
        let parsed = match flag {
            "--manifest" => next_flag_value(args, &mut idx, flag).map(|v| manifest = v.into()),
            "--dist-dir" => next_flag_value(args, &mut idx, flag).map(|v| dist_dir = v.into()),
            "--tag" => next_flag_value(args, &mut idx, flag).map(|v| v.clone_into(&mut tag)),
            "--repo" => next_flag_value(args, &mut idx, flag).map(|v| v.clone_into(&mut repo)),
            other => Err(format!("unknown verify-pre-sign option `{other}`")),
        };
        if let Err(err) = parsed {
            return fail("verify-pre-sign", &err);
        }
        idx += 1;
    }
    let now_ms = bistre_runtime::time::utc_now_unix_ms();
    match verify_pre_sign(&manifest, &dist_dir, &tag, &repo, now_ms) {
        Ok(msg) => done(&msg),
        Err(err) => fail("verify-pre-sign", &err),
    }
}

fn run_verify_post_sign(args: &[&str]) -> ExitCode {
    let mut manifest = PathBuf::from("dist/manifest.json");
    let mut signature = PathBuf::from("dist/manifest.json.minisig");
    let mut minisign_bin: Option<PathBuf> = None;
    let mut idx = 0_usize;
    while let Some(&flag) = args.get(idx) {
        let parsed = match flag {
            "--manifest" => next_flag_value(args, &mut idx, flag).map(|v| manifest = v.into()),
            "--signature" => next_flag_value(args, &mut idx, flag).map(|v| signature = v.into()),
            "--minisign-bin" => {
                next_flag_value(args, &mut idx, flag).map(|v| minisign_bin = Some(v.into()))
            }
            other => Err(format!("unknown verify-post-sign option `{other}`")),
        };
        if let Err(err) = parsed {
            return fail("verify-post-sign", &err);
        }
        idx += 1;
    }
    match verify_post_sign(
        &manifest,
        &signature,
        OFFICIAL_RELEASE_PUBKEY_B64,
        minisign_bin.as_deref(),
    ) {
        Ok(msg) => done(&msg),
        Err(err) => fail("verify-post-sign", &err),
    }
}

/// Runs the OTA manifest v2 release tool (`build`, `render-notes`, `verify-pre-sign`,
/// `verify-post-sign`).
#[doc(hidden)]
pub fn run_ota_manifest_cli(args: &[String]) -> ExitCode {
    let borrowed: Vec<&str> = args.iter().map(String::as_str).collect();
    match borrowed.as_slice() {
        ["build", rest @ ..] => run_build(rest),
        ["render-notes", rest @ ..] => run_render_notes(rest),
        ["verify-pre-sign", rest @ ..] => run_verify_pre_sign(rest),
        ["verify-post-sign", rest @ ..] => run_verify_post_sign(rest),
        _ => fail(
            "usage",
            &"build | render-notes | verify-pre-sign | verify-post-sign",
        ),
    }
}

#[cfg(test)]
#[path = "release_cli_tests.rs"]
mod tests;
