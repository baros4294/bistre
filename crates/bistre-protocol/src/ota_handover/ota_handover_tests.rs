//! Unit tests for pure Linux OTA handover argument builders.

use std::ffi::OsString;
use std::path::Path;

use super::{
    APPIMAGE_HANDOVER_SCRIPT, PACKAGE_INSTALL_HANDOVER_SCRIPT, build_appimage_handover_args,
    build_package_install_handover_args,
};

#[test]
fn appimage_handover_uses_positional_args() {
    let args = build_appimage_handover_args(
        &[0, 101, 202],
        Path::new("/opt/app with spaces/Bistre.AppImage.new"),
        Path::new("/opt/app with spaces/Bistre.AppImage"),
        Path::new("/opt/app with spaces/Bistre.AppImage.bak"),
        Path::new("/tmp/rollback.json"),
    );
    assert_eq!(args.first().and_then(|s| s.to_str()), Some("-c"));
    assert_eq!(
        args.get(1).and_then(|s| s.to_str()),
        Some(APPIMAGE_HANDOVER_SCRIPT)
    );
    assert_eq!(args.get(3).and_then(|s| s.to_str()), Some("101 202"));
    assert_eq!(
        args.get(4).and_then(|s| s.to_str()),
        Some("/opt/app with spaces/Bistre.AppImage.new")
    );
    assert_eq!(
        args.get(7).and_then(|s| s.to_str()),
        Some("/tmp/rollback.json")
    );
    assert!(APPIMAGE_HANDOVER_SCRIPT.contains("kill -TERM"));
    assert!(APPIMAGE_HANDOVER_SCRIPT.contains("\"$backup\""));
}

#[test]
fn package_install_handover_positional_args() {
    let stage_dir = Path::new("/tmp/bistre-apt-deadbeef; rm -rf /");
    let receipt = Path::new("/home/user with spaces/.local/share/bistre/ota_staging/staged.json");
    let relaunch = Path::new("/opt/bistre/bistre_app");
    let install_cmd = vec![
        OsString::from("/usr/bin/pkexec"),
        OsString::from("apt-get"),
        OsString::from("install"),
        OsString::from("-y"),
        OsString::from("/tmp/bistre-apt-deadbeef; rm -rf /bistre.deb"),
    ];
    let args = build_package_install_handover_args(
        &[0, 303, 404],
        stage_dir,
        receipt,
        relaunch,
        &install_cmd,
    );
    assert_eq!(args.first().and_then(|s| s.to_str()), Some("-c"));
    assert_eq!(
        args.get(1).and_then(|s| s.to_str()),
        Some(PACKAGE_INSTALL_HANDOVER_SCRIPT)
    );
    assert_eq!(
        args.get(2).and_then(|s| s.to_str()),
        Some("bistre-ota-pkg-handover")
    );
    assert_eq!(args.get(3).and_then(|s| s.to_str()), Some("303 404"));
    assert_eq!(
        args.get(4).and_then(|s| s.to_str()),
        Some("/tmp/bistre-apt-deadbeef; rm -rf /")
    );
    assert_eq!(
        args.get(5).and_then(|s| s.to_str()),
        Some("/home/user with spaces/.local/share/bistre/ota_staging/staged.json")
    );
    assert_eq!(
        args.get(6).and_then(|s| s.to_str()),
        Some("/opt/bistre/bistre_app")
    );
    assert_eq!(
        args.get(7).and_then(|s| s.to_str()),
        Some("/usr/bin/pkexec")
    );
    assert_eq!(args.get(8).and_then(|s| s.to_str()), Some("apt-get"));
    assert_eq!(
        args.get(11).and_then(|s| s.to_str()),
        Some("/tmp/bistre-apt-deadbeef; rm -rf /bistre.deb")
    );
    assert!(PACKAGE_INSTALL_HANDOVER_SCRIPT.contains("trap cleanup EXIT"));
    assert!(PACKAGE_INSTALL_HANDOVER_SCRIPT.contains("kill -TERM"));
    assert!(PACKAGE_INSTALL_HANDOVER_SCRIPT.contains("shift 4"));
    assert!(PACKAGE_INSTALL_HANDOVER_SCRIPT.contains("exec \"$app\""));
}
