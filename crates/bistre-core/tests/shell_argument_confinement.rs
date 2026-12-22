//! Integration tests verifying workspace confinement of scoped shell arguments and
//! secret-path risk classification for `shell` commands.

use bistre_core::classify_tool_risk;
use bistre_core::shell_exec::parse_direct_invocation_syntax;
use bistre_protocol::ToolRiskTier;
use serde_json::json;

#[test]
fn scoped_shell_confines_paths_and_symlinks() {
    for exe in ["rg", "fd"] {
        for tail in [
            "p /etc/hosts",
            "p ../outside",
            "p .env",
            "--follow p",
            "-L p",
        ] {
            let cmd = format!("{exe} {tail}");
            assert_eq!(parse_direct_invocation_syntax(&cmd, true), None, "{cmd}");
        }
    }
    for cmd in [
        "rg --search-zip p src",
        "rg --file=.env p",
        "rg -f.env p",
        "rg --glob=../outside p",
        "rg --iglob=/etc/hosts p",
        r"rg p C:\Windows\win.ini",
        "fd --base-directory /etc p",
        "fd --search-path=/etc p",
        "git diff --no-index a.txt /dev/null",
        "git diff --no-ind a.txt /dev/null",
        "git grep --no-index p .env",
        "git diff -- .env",
        "git diff -- ../outside.txt",
        "git diff -- /etc/hosts",
    ] {
        assert_eq!(parse_direct_invocation_syntax(cmd, true), None, "{cmd}");
    }
    for cmd in [
        "rg HELLO_WORKSPACE_LINE src/hello.txt",
        "rg foo/bar src/main.rs",
        "rg a.b src/main.rs",
        "git diff src/hello.txt",
        "git diff --no-color src/hello.txt",
        "git grep HELLO_WORKSPACE_LINE",
        "fd -H pattern src",
    ] {
        assert!(parse_direct_invocation_syntax(cmd, true).is_some(), "{cmd}");
    }
}

#[test]
fn shell_risk_tier_blocks_secret_paths_and_permits_benign_commands() {
    for path in [
        ".env",
        "/home/user/.env.local",
        "~/.aws/credentials",
        "~/.ssh/config",
        ".npmrc",
        ".netrc",
        "config/credentials.json",
        "certs/server.pem",
        "private.key",
    ] {
        let cmd = format!("cat {path}");
        assert_eq!(
            classify_tool_risk("shell", &json!({ "command": cmd })),
            ToolRiskTier::Tier3Blocked,
            "{cmd}"
        );
    }
    for cmd in [
        "rg --file=.env p",
        "git diff --no-index .env /dev/null",
        "cat <.env",
    ] {
        assert_eq!(
            classify_tool_risk("shell", &json!({ "command": cmd })),
            ToolRiskTier::Tier3Blocked,
            "{cmd}"
        );
    }
    for cmd in [
        "rg HELLO src/hello.txt",
        "git diff src/hello.txt",
        "cargo test a::b",
        "echo ok >/dev/null",
    ] {
        assert_eq!(
            classify_tool_risk("shell", &json!({ "command": cmd })),
            ToolRiskTier::Tier2ExternalSideEffect,
            "{cmd}"
        );
    }
}
