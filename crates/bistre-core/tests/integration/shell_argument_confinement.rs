//! Integration tests verifying workspace confinement of scoped shell arguments and
//! secret-path risk classification for `shell` commands.

use bistre_core::classify_tool_risk;
use bistre_core::shell_exec::{parse_direct_invocation_syntax, resolve_direct_shell_invocation};
use bistre_protocol::ToolRiskTier;
use serde_json::json;

#[test]
fn scoped_shell_confines_paths_symlinks() {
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
        "rg -if/etc/hosts .",
        "rg -ig../outside .",
        "rg --glob=../outside p",
        "rg --iglob=/etc/hosts p",
        r"rg p C:\Windows\win.ini",
        "fd --base-directory /etc p",
        "fd --search-path=/etc p",
        "git diff --no-index a.txt /dev/null",
        "git diff --no-ind a.txt /dev/null",
        "git grep --no-index p .env",
        "git grep -if../outside",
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
        "fd pattern src",
    ] {
        assert!(parse_direct_invocation_syntax(cmd, true).is_some(), "{cmd}");
    }
}

#[test]
fn shell_risk_tier_blocks_secret_paths() {
    let risk = |cmd: &str| classify_tool_risk("shell", &json!({ "command": cmd }));
    for path in ".env /home/user/.env.local ~/.aws/credentials ~/.ssh/config .npmrc .netrc \
        config/credentials.json certs/server.pem private.key"
        .split_ascii_whitespace()
    {
        let cmd = format!("cat {path}");
        assert_eq!(risk(&cmd), ToolRiskTier::Tier3Blocked, "{cmd}");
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
        r"cat .e\nv",
        r"cat .g\it/config",
        r"cat .s\sh/id_\rsa",
        r#"cat .e"n"v"#,
        "cat '.e'nv",
        "cat .en?",
        "cat .e*",
        "cat .gi?",
        "cat .ss?/id_*",
        r"cat C:\Users\alice\.env",
    ] {
        assert_eq!(risk(cmd), ToolRiskTier::Tier3Blocked, "{cmd}");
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
        r"cat src\main.rs",
        "ls *.rs",
        "ls *.json",
        "echo *",
    ] {
        assert_eq!(risk(cmd), ToolRiskTier::Tier2ExternalSideEffect, "{cmd}");
    }
}

const SCOPED_TOOL_PREFIXES: &[&str] = &[
    "cargo check",
    "rustc --version",
    "rustup show",
    "flutter test",
    "dart analyze",
    "git status",
    "just test",
    "npm test",
    "pnpm test",
    "yarn test",
    "pytest tests",
    "go build",
    "dotnet build",
    "gradle test",
    "gradlew test",
    "make all",
    "cmake --version",
    "rg pattern",
    "fd pattern",
];

#[test]
fn scoped_tools_block_escape_flags_values() {
    let unsafe_tails = [
        "-o ../out",
        "-o../out",
        "--target-dir=../out",
        "@args.txt",
        "../outside",
        "/etc/hosts",
        r"C:\Windows\win.ini",
        "~/.ssh/config",
        ".env",
    ];
    for prefix in SCOPED_TOOL_PREFIXES {
        for tail in unsafe_tails {
            let cmd = format!("{prefix} {tail}");
            assert_eq!(parse_direct_invocation_syntax(&cmd, false), None, "{cmd}");
            assert_eq!(parse_direct_invocation_syntax(&cmd, true), None, "{cmd}");
        }
    }
    for blocked in [
        "rustc main.rs -o out.bin",
        "rustc main.rs --out-dir=out",
        "rustc main.rs --extern foo=bar.rlib",
        "rustc main.rs -Z unstable-options",
        "rustc main.rs --emit=link",
        "rustc main.rs --dep-info=out.d",
        "cargo check --target-dir out",
        "cargo check --manifest-path Cargo.toml",
        "cargo check --out-dir out",
        "cargo check --artifact-dir out",
        "cargo check --lockfile-path Cargo.lock",
        "cargo check --target x86_64-unknown-linux-gnu",
        "npm test --prefix sub",
        "pnpm test -C sub",
        "yarn test --cwd sub",
        "npm test --dir sub",
        "npm test --cache sub",
        "gradle test -p sub",
        "gradle test -g sub",
        "gradlew test -c settings.gradle",
        "gradlew test --include-build sub",
        "pytest tests --basetemp tmpdir",
        "pytest tests --junitxml out.xml",
        "pytest tests --junit-xml out.xml",
        "pytest tests --junit-xml=out.xml",
        "pytest tests --junit-x=out.xml",
        "pytest tests --log-file out.log",
        "pytest tests --debug out.log",
        "pytest tests --debug=out.log",
        "pytest tests --cache-clear",
        "dotnet build -o out",
        "dotnet build --output=out",
        "dotnet build --artifacts-path out",
        "cmake build -S src",
        "cmake build -B build",
        "just test -d sub",
        "just test --working-directory sub",
        "flutter test -d chrome",
        "dart pub get -C sub",
        "flutter pub get --directory sub",
        "pytest ../outside/test_foo.py::test_bar",
        "pytest tests/test_foo.py:stream",
        "gradle C:test",
        "gradle file:stream",
        "go vet ../outside/...",
    ] {
        assert_eq!(
            parse_direct_invocation_syntax(blocked, true),
            None,
            "{blocked}"
        );
    }
}

#[test]
fn confinement_preserves_benign_tool_selectors() {
    for benign in [
        "cargo test a::b",
        "cargo test my_mod::tests::case_1",
        "go vet ./...",
        "go test ./pkg/...",
        "git diff src/hello.txt",
        "dotnet build -c Release -v minimal",
        "pytest tests/test_foo.py::test_bar",
        "pytest tests/test_foo.py::TestSuite::test_bar",
        "gradle :app:test",
        "gradlew :app:testDebugUnitTest",
    ] {
        assert!(
            parse_direct_invocation_syntax(benign, false).is_some(),
            "{benign}"
        );
        assert!(
            parse_direct_invocation_syntax(benign, true).is_some(),
            "{benign}"
        );
    }
}

#[test]
fn make_blocks_bypass_flags() {
    for blocked in [
        "make test --makefile custom.mk",
        "make test --makef custom.mk",
        "make test --file custom.mk",
        "make test --eval foo",
        "make test --include-dir custom_inc",
        "make test --includ custom_inc",
        "make test --directory sub",
        "make test --environment-overrides",
        "make test --old-file target",
        "make test --assume-old target",
        "make test --what-if target",
        "make test --new-file target",
        "make test --assume-new target",
        "make test -I custom_inc",
        "make test -E foo",
        "make test -sE",
        "make test -sf",
        "make test -o target",
        "make test -W target",
        "make test -e",
        "make test -C sub",
        "make test SHELL=/bin/sh",
        "make -j4",
    ] {
        assert_eq!(
            parse_direct_invocation_syntax(blocked, false),
            None,
            "{blocked}"
        );
        assert_eq!(
            parse_direct_invocation_syntax(blocked, true),
            None,
            "{blocked}"
        );
    }
}

#[test]
fn just_blocks_bypass_flags() {
    for blocked in [
        "just test --command true",
        "just test --comm true",
        "just test -c true",
        "just test -vc true",
        "just test --shell sh --shell-arg -c",
        "just test --shel sh",
        "just test --shell-command true",
        "just test --set SHELL sh",
        "just test --dotenv-path custom.env",
        "just test --doten custom.env",
        "just test --dotenv-filename custom.env",
        "just test --dotenv-load",
        "just test --global-justfile",
        "just test -g",
        "just test --search-directory sub",
        "just test --directory sub",
        "just test --evaluate",
        "just test -e",
        "just test --chooser sh",
        "just test --tempdir tmp",
        "just test -s",
        "just test -f custom.just",
        "just test FOO=bar",
    ] {
        assert_eq!(
            parse_direct_invocation_syntax(blocked, false),
            None,
            "{blocked}"
        );
        assert_eq!(
            parse_direct_invocation_syntax(blocked, true),
            None,
            "{blocked}"
        );
    }
}

#[test]
fn cmake_blocks_bypass_flags() {
    for blocked in [
        "cmake build --toolchain custom.cmake",
        "cmake build --toolc custom.cmake",
        "cmake build --build out",
        "cmake build --install out",
        "cmake build --open out",
        "cmake build --preset custom",
        "cmake build --pres custom",
        "cmake build --install-prefix out",
        "cmake build --trace-redirect out.log",
        "cmake build --profiling-output out.json",
        "cmake build --profiling-format google-trace",
        "cmake build --graphviz out.dot",
        "cmake build --fresh",
        "cmake build --file custom.cmake",
        "cmake build -P script.cmake",
        "cmake build -vP",
        "cmake build -C cache.cmake",
        "cmake build -D FOO",
        "cmake build -DFOO=BAR",
        "cmake build -U FOO",
        "cmake build -G Ninja",
        "cmake build -T host",
        "cmake build -A x64",
        "cmake build -E env",
    ] {
        assert_eq!(
            parse_direct_invocation_syntax(blocked, false),
            None,
            "{blocked}"
        );
        assert_eq!(
            parse_direct_invocation_syntax(blocked, true),
            None,
            "{blocked}"
        );
    }
}

#[test]
fn build_runners_allow_benign_invocations() {
    for (cmd, expected_scope) in [
        ("make test", "make test"),
        ("make test -j4", "make test"),
        ("make test -j 4", "make test"),
        ("make test --jobs 4", "make test"),
        ("make test --jobs=4 -s --no-print-directory", "make test"),
        ("just test", "just test"),
        ("just test --dry-run -q", "just test"),
        (
            "gradle :app:test --info --console=plain",
            "gradle :app:test",
        ),
        (
            "gradlew :app:testDebugUnitTest --offline",
            "gradlew :app:testDebugUnitTest",
        ),
        ("cmake --version", "cmake --version"),
        ("cmake -V", "cmake --version"),
    ] {
        let unix = parse_direct_invocation_syntax(cmd, false);
        assert_eq!(
            unix.as_ref().map(|p| p.scope_key.as_str()),
            Some(expected_scope),
            "{cmd}"
        );
        let win = parse_direct_invocation_syntax(cmd, true);
        assert_eq!(
            win.as_ref().map(|p| p.scope_key.as_str()),
            Some(expected_scope),
            "{cmd}"
        );
    }
}

#[test]
fn git_ref_listings_reject_mutating_flags() -> std::io::Result<()> {
    let repo = tempfile::tempdir()?;
    for cmd in [
        "git branch -D test-branch",
        "git branch -d test-branch",
        "git branch -f main HEAD",
        "git branch -m main main-renamed",
        "git branch -M main main-renamed",
        "git branch -c main copy",
        "git branch -C main copy",
        "git branch -aD test-branch",
        "git branch -ld test-branch",
        "git branch unapproved-new-branch",
        "git branch --delete test-branch",
        "git branch --force main HEAD",
        "git branch --move main other",
        "git branch --copy main other",
        "git branch --set-upstream-to=origin/main",
        "git branch --unset-upstream",
        "git branch --edit-description",
        "git branch --create-reflog",
        "git branch --track new-branch",
        "git branch --no-track new-branch",
        "git branch --color new-branch",
        "git branch --abbrev new-branch",
        "git branch --contains HEAD extra",
        "git branch --points-at HEAD extra",
        "git branch --sort=-committerdate extra",
        "git branch --sort",
        "git branch -- new-branch",
        "git branch -",
        "git tag -d v0.0.1-test",
        "git tag --delete v0.0.1-test",
        "git tag -f v0.0.1-test",
        "git tag --force v0.0.1-test",
        "git tag -a v0.0.2",
        "git tag --annotate v0.0.2",
        "git tag -s v0.0.2",
        "git tag --sign v0.0.2",
        "git tag -u key v0.0.2",
        "git tag --local-user=key v0.0.2",
        "git tag -m msg v0.0.2",
        "git tag --message=msg v0.0.2",
        "git tag -F msg.txt v0.0.2",
        "git tag --file=msg.txt v0.0.2",
        "git tag -v v0.0.1",
        "git tag --verify v0.0.1",
        "git tag -ld v0.0.1-test",
        "git tag -nd v0.0.1-test",
        "git tag -n5d v0.0.1-test",
        "git tag -n new-tag",
        "git tag --column new-tag",
        "git tag --contains HEAD extra",
        "git tag unapproved-new-tag",
        "git tag -- new-tag",
    ] {
        assert_eq!(parse_direct_invocation_syntax(cmd, false), None, "{cmd}");
        assert_eq!(parse_direct_invocation_syntax(cmd, true), None, "{cmd}");
        assert_eq!(
            resolve_direct_shell_invocation(cmd, Some(repo.path())),
            None,
            "{cmd}"
        );
    }
    Ok(())
}

#[test]
fn git_ref_listings_allow_readonly_flags() -> std::io::Result<()> {
    let repo = tempfile::tempdir()?;
    for (cmd, expected_scope) in [
        ("git branch", "git branch"),
        ("git branch -a", "git branch"),
        ("git branch -r", "git branch"),
        ("git branch -v", "git branch"),
        ("git branch -vv", "git branch"),
        ("git branch -avv", "git branch"),
        ("git branch --all --verbose", "git branch"),
        ("git branch --remotes --no-color", "git branch"),
        ("git branch --show-current", "git branch"),
        ("git branch --list main", "git branch"),
        ("git branch -l release", "git branch"),
        ("git branch -al release", "git branch"),
        ("git branch --list -- main", "git branch"),
        ("git branch --merged", "git branch"),
        ("git branch --merged main", "git branch"),
        ("git branch --no-merged=main", "git branch"),
        ("git branch --contains HEAD", "git branch"),
        ("git branch --no-contains HEAD", "git branch"),
        ("git branch --points-at HEAD", "git branch"),
        ("git branch --sort=-committerdate", "git branch"),
        ("git branch --sort -committerdate", "git branch"),
        ("git branch --color=never --abbrev=7", "git branch"),
        ("git branch --no-abbrev", "git branch"),
        ("git tag", "git tag"),
        ("git tag -l v1.0.0", "git tag"),
        ("git tag --list release-1", "git tag"),
        ("git tag -n", "git tag"),
        ("git tag -n5", "git tag"),
        ("git tag -ln10 v1.0.0", "git tag"),
        ("git tag --contains HEAD", "git tag"),
        ("git tag --no-contains HEAD", "git tag"),
        ("git tag --merged main", "git tag"),
        ("git tag --no-merged main", "git tag"),
        ("git tag --points-at HEAD", "git tag"),
        ("git tag --sort=-creatordate", "git tag"),
        ("git tag --sort -creatordate", "git tag"),
        ("git tag --no-color --column=dense", "git tag"),
        ("git tag --color --no-column", "git tag"),
    ] {
        let unix = parse_direct_invocation_syntax(cmd, false);
        assert_eq!(
            unix.as_ref().map(|p| p.scope_key.as_str()),
            Some(expected_scope),
            "{cmd}"
        );
        let win = parse_direct_invocation_syntax(cmd, true);
        assert_eq!(
            win.as_ref().map(|p| p.scope_key.as_str()),
            Some(expected_scope),
            "{cmd}"
        );
        let resolved = resolve_direct_shell_invocation(cmd, Some(repo.path()));
        assert_eq!(
            resolved.as_ref().map(|p| p.scope_key.as_str()),
            Some(expected_scope),
            "{cmd}"
        );
    }
    Ok(())
}

#[test]
fn build_runners_reject_extra_positional_targets() {
    for blocked in [
        "make test deploy",
        "make test canary_target",
        "make test -j4 deploy",
        "make test --jobs 4 deploy",
        "make test --jobs 4 canary_target",
        "make test --jobs deploy",
        "make test -- deploy",
        "just test deploy",
        "just test canary_recipe",
        "just test -- deploy",
        "gradle test publish",
        "gradle test canaryTask",
        "gradle test -- publish",
        "gradle test --console=evil",
        "gradlew :app:test :app:publish",
        "gradlew :app:test :app:canaryTask",
    ] {
        for windows in [false, true] {
            assert_eq!(
                parse_direct_invocation_syntax(blocked, windows),
                None,
                "{blocked}"
            );
        }
    }
}

#[test]
fn dotnet_blocks_bypass_flags() {
    for blocked in [
        "dotnet build -bl",
        "dotnet build /bl:out.binlog",
        "dotnet build --binarylogger",
        "dotnet build -fl1",
        "dotnet build -fl9",
        "dotnet build -flp1:LogFile=canary.log",
        "dotnet build -flp9:LogFile=canary.log",
        "dotnet build --fileloggerparameters:LogFile=canary.log",
        "dotnet build --distributedlogger:foo",
        "dotnet build --distributedfilelogger",
        "dotnet build -dfl",
        "dotnet build --consoleloggerparameters:ErrorsOnly",
        "dotnet build -clp:ErrorsOnly",
        "dotnet build --preprocess:out.xml",
        "dotnet build -pp:out.xml",
        "dotnet build --restoreproperty:Foo=Bar",
        "dotnet build -rp:Foo=Bar",
        "dotnet build --getproperty:OutputPath",
        "dotnet build -getProperty:OutputPath",
        "dotnet restore --configfile canary.config",
        "dotnet restore --source local_feed",
        "dotnet restore -s local_feed",
        "dotnet restore --packages custom_pkgs",
        "dotnet test --settings canary.runsettings",
        "dotnet test -s canary.runsettings",
        "dotnet test --test-adapter-path custom_adapters",
        "dotnet test --diag canary.log",
        "dotnet test -d canary.log",
        "dotnet test --results-directory out_dir",
        "dotnet test -r out_dir",
    ] {
        assert_eq!(
            parse_direct_invocation_syntax(blocked, false),
            None,
            "{blocked}"
        );
        assert_eq!(
            parse_direct_invocation_syntax(blocked, true),
            None,
            "{blocked}"
        );
    }
    for benign in [
        "dotnet build -c Release -v minimal",
        "dotnet build --no-restore",
        "dotnet test --filter MyTest",
        "dotnet restore",
    ] {
        assert!(
            parse_direct_invocation_syntax(benign, false).is_some(),
            "{benign}"
        );
        assert!(
            parse_direct_invocation_syntax(benign, true).is_some(),
            "{benign}"
        );
    }
}

#[test]
fn rustc_blocks_bypass_flags() {
    for blocked in [
        "rustc src/main.rs --crate-name canary",
        "rustc src/main.rs --crate-name=canary",
        "rustc src/main.rs --crate-type dylib",
        "rustc src/main.rs --crate-type=dylib",
        "rustc src/main.rs --crate-n canary",
        "rustc src/main.rs --crate-t dylib",
        "rustc src/main.rs --out-d out",
        "rustc src/main.rs -l foo",
        "rustc src/main.rs -lfoo",
        "rustc main.rs",
        "rustc src/main.rs",
        "rustc src/main.rs --edition 2021",
        "rustc src/main.rs --test",
        "rustc --version src/main.rs",
    ] {
        assert_eq!(
            parse_direct_invocation_syntax(blocked, false),
            None,
            "{blocked}"
        );
        assert_eq!(
            parse_direct_invocation_syntax(blocked, true),
            None,
            "{blocked}"
        );
    }
    for benign in ["rustc --version", "rustc -V"] {
        assert_eq!(
            parse_direct_invocation_syntax(benign, false)
                .as_ref()
                .map(|p| p.scope_key.as_str()),
            Some("rustc --version"),
            "{benign}"
        );
        assert_eq!(
            parse_direct_invocation_syntax(benign, true)
                .as_ref()
                .map(|p| p.scope_key.as_str()),
            Some("rustc --version"),
            "{benign}"
        );
    }
}

#[test]
fn scoped_rg_and_fd_block_hidden_and_no_ignore_flags() {
    for blocked in [
        "rg -u pattern src",
        "rg -uu pattern src",
        "rg -uuu pattern src",
        "rg -. pattern src",
        "rg --hidden pattern src",
        "rg --no-ignore pattern src",
        "rg --no-ignore-dot pattern src",
        "rg --no-ignore-vcs pattern src",
        "rg --no-ignore-parent pattern src",
        "rg --no-ignore-global pattern src",
        "rg --unrestricted pattern src",
        "fd -H pattern src",
        "fd -I pattern src",
        "fd -H -I pattern src",
        "fd -u pattern src",
        "fd -. pattern src",
        "fd --hidden pattern src",
        "fd --no-ignore pattern src",
        "fd --no-ignore-vcs pattern src",
        "fd --unrestricted pattern src",
    ] {
        assert_eq!(
            parse_direct_invocation_syntax(blocked, false),
            None,
            "{blocked}"
        );
        assert_eq!(
            parse_direct_invocation_syntax(blocked, true),
            None,
            "{blocked}"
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
    fn bundled_short_flags_with_secret_or_traversal_paths_fail_closed(prefix in "[a-zA-Z]{1,5}") {
        for secret in [".env", ".env.local", "id_rsa", "credentials.json", "server.pem", ".ssh/config"] {
            for cmd in [format!("rg -{prefix}{secret} ."), format!("git grep -{prefix}{secret}")] {
                let tier = classify_tool_risk("shell", &json!({ "command": cmd }));
                proptest::prop_assert_eq!(tier, ToolRiskTier::Tier3Blocked);
                proptest::prop_assert_eq!(parse_direct_invocation_syntax(&cmd, false), None);
            }
        }
        for trav in ["../outside", "../bistre_canary.txt", "/etc/hosts", "~/.ssh/config"] {
            for cmd in [format!("rg -{prefix}{trav} ."), format!("git grep -{prefix}{trav}")] {
                proptest::prop_assert_eq!(parse_direct_invocation_syntax(&cmd, false), None);
            }
        }
    }

    #[test]
    fn proptest_scoped_tools_reject_unsafe_payloads_in_any_position(
        prefix in proptest::sample::select(SCOPED_TOOL_PREFIXES),
        payload in proptest::sample::select(vec![
            "../outside",
            "/etc/hosts",
            r"C:\Windows\win.ini",
            "~/.ssh/config",
            ".env",
            "@argfile",
        ]),
        form in 0_u8..4,
        insert_before in proptest::bool::ANY,
    ) {
        let token = match form {
            0 => payload.to_owned(),
            1 => format!("-o {payload}"),
            2 => format!("-o{payload}"),
            _ => format!("--target-dir={payload}"),
        };
        let cmd = if insert_before {
            format!("{prefix} {token} safe_arg")
        } else {
            format!("{prefix} safe_arg {token}")
        };
        proptest::prop_assert_eq!(parse_direct_invocation_syntax(&cmd, false), None, "{}", cmd);
        proptest::prop_assert_eq!(parse_direct_invocation_syntax(&cmd, true), None, "{}", cmd);
    }
}

#[test]
fn js_pkg_managers_enforce_fail_closed_flag_allowlist() {
    for blocked in [
        "npm ls --onload-script=evil.js",
        "npm ls --onload-script evil.js",
        "pnpm ls --node-options=--require=./pwn.js",
        "yarn info --userconfig=.npmrc",
        "npm test --globalconfig=.npmrc",
        "npm ls --script-shell=/bin/sh",
        "npm ls --depth=evil",
        "npm ls --loglevel=evil",
        "npm ls --unknown-future-flag",
        "pnpm list --unknown-future-flag",
        "yarn why lodash --unknown-future-flag",
        "npm run evil",
        "npm test -- --evil",
    ] {
        assert_eq!(
            parse_direct_invocation_syntax(blocked, false),
            None,
            "{blocked}"
        );
        assert_eq!(
            parse_direct_invocation_syntax(blocked, true),
            None,
            "{blocked}"
        );
    }
    for (cmd, expected_scope) in [
        ("npm ls --json", "npm ls"),
        ("npm ls --depth=0 --json", "npm ls"),
        ("npm ls --depth 1 --all", "npm ls"),
        ("npm test", "npm test"),
        ("pnpm ls --prod --json", "pnpm ls"),
        ("pnpm outdated --long", "pnpm outdated"),
        ("yarn info lodash --json", "yarn info"),
        ("yarn why react", "yarn why"),
    ] {
        assert_eq!(
            parse_direct_invocation_syntax(cmd, false)
                .as_ref()
                .map(|p| p.scope_key.as_str()),
            Some(expected_scope),
            "{cmd}"
        );
        assert_eq!(
            parse_direct_invocation_syntax(cmd, true)
                .as_ref()
                .map(|p| p.scope_key.as_str()),
            Some(expected_scope),
            "{cmd}"
        );
    }
}

#[test]
fn pytest_binds_single_target_and_rejects_extra_positionals() {
    for blocked in [
        "pytest tests/a.py tests/b.py",
        "pytest -q tests/a.py tests/b.py",
        "pytest tests/a.py -v tests/b.py",
        "pytest tests/a.py --override-ini=addopts=-s",
        "pytest tests/a.py --rootdir=.",
        "pytest tests/a.py --unknown-flag",
        "pytest tests/a.py --maxfail=0",
        "pytest tests/a.py --tb=evil",
        "pytest -- tests/a.py",
        "pytest -k",
    ] {
        assert_eq!(
            parse_direct_invocation_syntax(blocked, false),
            None,
            "{blocked}"
        );
        assert_eq!(
            parse_direct_invocation_syntax(blocked, true),
            None,
            "{blocked}"
        );
    }
    for (cmd, expected_scope) in [
        ("pytest tests/a.py", "pytest tests/a.py"),
        ("pytest -q tests/a.py", "pytest tests/a.py"),
        ("pytest tests/a.py -v --tb=short", "pytest tests/a.py"),
        ("pytest -k test_auth tests/a.py", "pytest tests/a.py"),
        (
            "pytest tests/test_foo.py::test_bar",
            "pytest tests/test_foo.py::test_bar",
        ),
        ("pytest -q -x", "pytest"),
    ] {
        assert_eq!(
            parse_direct_invocation_syntax(cmd, false)
                .as_ref()
                .map(|p| p.scope_key.as_str()),
            Some(expected_scope),
            "{cmd}"
        );
        assert_eq!(
            parse_direct_invocation_syntax(cmd, true)
                .as_ref()
                .map(|p| p.scope_key.as_str()),
            Some(expected_scope),
            "{cmd}"
        );
    }
}

#[test]
fn rg_typed_allowlist_blocks_exec_and_unknown_flags() {
    for blocked in [
        "rg --hyperlink-format=default --hostname-bin=id foo src",
        "rg --hostname-bin id foo src",
        "rg --hostname-bin=sh foo src",
        "rg --hyperlink-format default foo src",
        "rg --pre sh foo src",
        "rg --preprocessor sh foo src",
        "rg --unknown-future-flag foo src",
        "rg --color=evil foo src",
        "rg -Z foo src",
        "rg -Cfoo src/main.rs",
    ] {
        assert_eq!(
            parse_direct_invocation_syntax(blocked, false),
            None,
            "{blocked}"
        );
        assert_eq!(
            parse_direct_invocation_syntax(blocked, true),
            None,
            "{blocked}"
        );
    }
    for benign in [
        "rg -in foo src/main.rs",
        "rg -C3 foo src/main.rs",
        "rg --context=2 --ignore-case foo src/main.rs",
        "rg -t rust -n foo src",
        "rg --color=never --sort=path foo src",
    ] {
        assert_eq!(
            parse_direct_invocation_syntax(benign, false)
                .as_ref()
                .map(|p| p.scope_key.as_str()),
            Some("rg"),
            "{benign}"
        );
        assert_eq!(
            parse_direct_invocation_syntax(benign, true)
                .as_ref()
                .map(|p| p.scope_key.as_str()),
            Some("rg"),
            "{benign}"
        );
    }
}

#[test]
fn cmake_and_rustc_reject_build_and_compile_positionals() {
    for blocked in [
        "cmake .",
        "cmake build",
        "cmake --version .",
        "rustc main.rs",
        "rustc src/main.rs",
        "rustc src/main.rs --test",
        "rustc -V main.rs",
    ] {
        assert_eq!(
            parse_direct_invocation_syntax(blocked, false),
            None,
            "{blocked}"
        );
        assert_eq!(
            parse_direct_invocation_syntax(blocked, true),
            None,
            "{blocked}"
        );
    }
    for (cmd, expected) in [
        ("cmake --version", "cmake --version"),
        ("cmake -V", "cmake --version"),
        ("rustc --version", "rustc --version"),
        ("rustc -V", "rustc --version"),
    ] {
        assert_eq!(
            parse_direct_invocation_syntax(cmd, false)
                .as_ref()
                .map(|p| p.scope_key.as_str()),
            Some(expected),
            "{cmd}"
        );
    }
}

#[test]
fn flutter_and_dart_pub_isolate_scopes_and_reject_upgrade() {
    for blocked in [
        "flutter pub upgrade",
        "dart pub upgrade",
        "flutter pub upgrade --major-versions",
        "dart pub upgrade --dry-run",
    ] {
        assert_eq!(
            parse_direct_invocation_syntax(blocked, false),
            None,
            "{blocked}"
        );
        assert_eq!(
            parse_direct_invocation_syntax(blocked, true),
            None,
            "{blocked}"
        );
    }
    for (cmd, expected_scope) in [
        ("flutter pub deps", "flutter pub deps"),
        ("flutter pub outdated", "flutter pub outdated"),
        ("flutter pub get", "flutter pub get"),
        ("dart pub deps", "dart pub deps"),
        ("dart pub outdated", "dart pub outdated"),
        ("dart pub get", "dart pub get"),
        ("flutter test", "flutter test"),
        ("dart analyze", "dart analyze"),
        ("flutter format lib", "flutter format"),
        ("flutter doctor", "flutter doctor"),
    ] {
        assert_eq!(
            parse_direct_invocation_syntax(cmd, false)
                .as_ref()
                .map(|p| p.scope_key.as_str()),
            Some(expected_scope),
            "{cmd}"
        );
        assert_eq!(
            parse_direct_invocation_syntax(cmd, true)
                .as_ref()
                .map(|p| p.scope_key.as_str()),
            Some(expected_scope),
            "{cmd}"
        );
    }
}
