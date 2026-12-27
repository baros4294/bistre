//! Release CLI logic for the OTA manifest v2 binary (`src/bin/ota_manifest.rs`).

use std::path::Path;
use std::process::ExitCode;

use super::ota_manifest::build_release_manifest;

/// Maximum release notes markdown size (512 KiB) embedded in an OTA manifest.
const MAX_RELEASE_NOTES_BYTES: usize = 512 * 1024;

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
    reason = "release CLI prints one confirmation line to the CI log"
)]
fn done(line: &str) -> ExitCode {
    println!("{line}");
    ExitCode::SUCCESS
}

/// Runs the OTA manifest v2 release tool (`build`).
#[doc(hidden)]
pub fn run_ota_manifest_cli(args: &[String]) -> ExitCode {
    match args
        .iter()
        .map(String::as_str)
        .collect::<Vec<_>>()
        .as_slice()
    {
        ["build", dist, tag, repo, rest @ ..] => {
            let notes = match rest.first() {
                Some(path) => match bistre_protocol::read_bounded_to_string(
                    Path::new(path),
                    MAX_RELEASE_NOTES_BYTES,
                ) {
                    Ok(text) => text,
                    Err(err) => return fail("build", &err),
                },
                None => String::new(),
            };
            let manifest = match build_release_manifest(
                Path::new(dist),
                tag,
                crate::CORE_VERSION,
                repo,
                &notes,
            ) {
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
        _ => fail("usage", &"build <dist> <tag> <repo> [notes_file]"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ota::ota_manifest::{OtaManifestV2, OtaTarget};

    fn stage_dist(dir: &Path, tag: &str) -> Result<(), Box<dyn std::error::Error>> {
        for target in OtaTarget::ALL {
            bistre_protocol::atomic_write_bytes(
                &dir.join(target.asset_file_name(tag)),
                format!("payload-{}", target.name()).as_bytes(),
            )?;
        }
        Ok(())
    }

    fn argv(items: &[&str]) -> Vec<String> {
        items.iter().map(|s| (*s).to_owned()).collect()
    }

    #[test]
    fn cli_build_writes_valid_manifest_with_notes() -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let tag = format!("v{}", crate::CORE_VERSION);
        stage_dist(dir.path(), &tag)?;
        let notes_path = dir.path().join("notes.md");
        bistre_protocol::atomic_write_bytes(&notes_path, b"Release notes body.\n")?;

        let dist_str = dir.path().to_str().ok_or("utf-8 dist path")?;
        let notes_str = notes_path.to_str().ok_or("utf-8 notes path")?;
        let rc = run_ota_manifest_cli(&argv(&[
            "build",
            dist_str,
            &tag,
            "baros4294/bistre",
            notes_str,
        ]));
        assert_eq!(rc, ExitCode::SUCCESS);

        let bytes = std::fs::read(dir.path().join("manifest.json"))?;
        let parsed = OtaManifestV2::parse(&bytes)?;
        assert_eq!(parsed.semver, crate::CORE_VERSION);
        assert_eq!(parsed.release_notes, "Release notes body.\n");
        assert_eq!(parsed.targets.len(), OtaTarget::ALL.len());
        Ok(())
    }

    #[test]
    fn cli_build_fails_on_missing_notes_or_tag_mismatch() -> Result<(), Box<dyn std::error::Error>>
    {
        let dir = tempfile::tempdir()?;
        let tag = format!("v{}", crate::CORE_VERSION);
        stage_dist(dir.path(), &tag)?;
        let dist_str = dir.path().to_str().ok_or("utf-8 dist path")?;
        let missing_notes = dir.path().join("does-not-exist.md");
        let missing_str = missing_notes.to_str().ok_or("utf-8 missing path")?;

        assert_eq!(
            run_ota_manifest_cli(&argv(&[
                "build",
                dist_str,
                &tag,
                "baros4294/bistre",
                missing_str,
            ])),
            ExitCode::FAILURE
        );
        assert_eq!(
            run_ota_manifest_cli(&argv(&["build", dist_str, "v0.0.1", "baros4294/bistre"])),
            ExitCode::FAILURE
        );
        Ok(())
    }

    #[test]
    fn cli_rejects_invalid_or_removed_arguments() {
        assert_eq!(run_ota_manifest_cli(&argv(&[])), ExitCode::FAILURE);
        assert_eq!(
            run_ota_manifest_cli(&argv(&["verify", "dist", "RWQx"])),
            ExitCode::FAILURE
        );
        assert_eq!(
            run_ota_manifest_cli(&argv(&["build", "dist", "v1.0.0"])),
            ExitCode::FAILURE
        );
    }
}
