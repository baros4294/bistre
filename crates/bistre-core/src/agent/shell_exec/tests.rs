//! Red-team security regression tests for direct-argv syntax validation and flag-injection defenses.

use super::{is_script_shim_path, parse_direct_invocation_syntax, validate_bare_exe_name};
use std::path::Path;

#[test]
fn direct_argv_blocks_dotnet_env_and_adapter_injection() {
    assert!(parse_direct_invocation_syntax("dotnet test --no-build", false).is_some());
    for evil in [
        "dotnet test -e LD_PRELOAD=/tmp/x.so",
        "dotnet test --environment LD_PRELOAD=/tmp/x.so",
        "dotnet test -a /tmp/evil_adapter",
        "dotnet test --test-adapter-path=/tmp/evil_adapter",
        "dotnet test --run-settings evil.runsettings",
        "dotnet test --collect EvilCollector",
        "dotnet build --additional-deps evil.json",
        "dotnet build /p:PreBuildEvent=calc",
    ] {
        assert!(
            parse_direct_invocation_syntax(evil, false).is_none(),
            "expected dotnet flag injection rejection: {evil}"
        );
    }
}

#[test]
fn direct_argv_blocks_fd_exec_and_list_details_and_cargo_open() {
    assert!(parse_direct_invocation_syntax("fd main src", false).is_some());
    for evil in [
        "fd -l",
        "fd --list-details",
        "fd --ignore-file .env",
        "fd -x sh",
        "fd --exec sh",
        "fd -X sh",
        "cargo doc --open",
        "cargo test -C /tmp",
        "cargo test --config net.offline=false",
        "cargo test -Z unstable-options",
    ] {
        assert!(
            parse_direct_invocation_syntax(evil, false).is_none(),
            "expected rejection: {evil}"
        );
    }
    assert!(parse_direct_invocation_syntax("cargo doc --no-deps", false).is_some());
}

#[test]
fn direct_argv_blocks_git_readonly_list_mutations_and_script_shims() {
    assert!(parse_direct_invocation_syntax("git branch --list", false).is_some());
    assert!(parse_direct_invocation_syntax("git tag -l", false).is_some());
    for evil in [
        "git branch new-branch",
        "git branch -D main",
        "git tag v1.0.0",
        "git -c core.fsmonitor=sh status",
        "git diff --ext-diff",
        "git diff --output=out.txt",
        "git.bat status",
        "cargo.cmd test",
        "pytest.ps1",
    ] {
        assert!(
            parse_direct_invocation_syntax(evil, true).is_none(),
            "expected rejection: {evil}"
        );
    }
    assert!(is_script_shim_path(Path::new("wrapper.CMD")));
    assert!(!validate_bare_exe_name("../cargo"));
    assert!(!validate_bare_exe_name("cargo.bat"));
    assert!(validate_bare_exe_name("cargo.exe"));
}
