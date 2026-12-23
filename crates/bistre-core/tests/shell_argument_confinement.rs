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
        "rg -if.env .",
        "rg -Ff.env .",
        "rg -if../outside .",
        "rg -if../bistre_canary.txt .",
        "rg -if/etc/hosts .",
        "rg -ig../outside .",
        "rg -ig../bistre_canary.txt .",
        "rg --glob=../outside p",
        "rg --iglob=/etc/hosts p",
        r"rg p C:\Windows\win.ini",
        "fd --base-directory /etc p",
        "fd --search-path=/etc p",
        "git diff --no-index a.txt /dev/null",
        "git diff --no-ind a.txt /dev/null",
        "git grep --no-index p .env",
        "git grep -if../outside",
        "git grep -if../bistre_marker.txt",
        "git grep -if.env",
        "git diff -- .env",
        "git diff -- ../outside.txt",
        "git diff -- /etc/hosts",
    ] {
        assert_eq!(parse_direct_invocation_syntax(cmd, true), None, "{cmd}");
    }
    for cmd in [
        "rg HELLO_WORKSPACE_LINE src/hello.txt",
        "rg -in foo src/main.rs",
        "rg -C3 foo src/main.rs",
        "rg foo/bar src/main.rs",
        "rg a.b src/main.rs",
        "git diff src/hello.txt",
        "git diff --no-color src/hello.txt",
        "git diff -U3 src/hello.txt",
        "git log -n10",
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
        "rg -if.env .",
        "rg -Ff.env .",
        r#"rg -if".env" ."#,
        "rg -if'.env' .",
        "git grep -if.env",
        "grep -if.env .",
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
        "rg -in foo src/main.rs",
        "rg -C3 foo src/main.rs",
        "git log -n10",
        "fd -H pattern src",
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

proptest::proptest! {
    #![proptest_config(proptest::test_runner::Config {
        cases: 64,
        rng_seed: proptest::test_runner::RngSeed::Fixed(0x5E11_F1A6),
        failure_persistence: None,
        ..proptest::test_runner::Config::default()
    })]

    #[test]
    fn bundled_short_flags_with_secret_or_traversal_paths_fail_closed(
        prefix in "[a-zA-Z]{1,5}",
    ) {
        for secret in [".env", ".env.local", "credentials.json", "server.pem", ".ssh/config"] {
            let rg_cmd = format!("rg -{prefix}{secret} .");
            proptest::prop_assert_eq!(
                classify_tool_risk("shell", &json!({ "command": rg_cmd })),
                ToolRiskTier::Tier3Blocked
            );
            proptest::prop_assert_eq!(parse_direct_invocation_syntax(&rg_cmd, false), None);

            let git_cmd = format!("git grep -{prefix}{secret}");
            proptest::prop_assert_eq!(
                classify_tool_risk("shell", &json!({ "command": git_cmd })),
                ToolRiskTier::Tier3Blocked
            );
            proptest::prop_assert_eq!(parse_direct_invocation_syntax(&git_cmd, false), None);
        }
        for traversal in ["../outside", "../bistre_canary.txt", "/etc/hosts", "~/.ssh/config"] {
            let rg_cmd = format!("rg -{prefix}{traversal} .");
            proptest::prop_assert_eq!(parse_direct_invocation_syntax(&rg_cmd, false), None);

            let git_cmd = format!("git grep -{prefix}{traversal}");
            proptest::prop_assert_eq!(parse_direct_invocation_syntax(&git_cmd, false), None);
        }
    }
}
