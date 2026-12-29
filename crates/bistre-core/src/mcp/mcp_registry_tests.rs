//! Unit tests for `mcp_registry` parsing, SSRF filtering, and package grammar validation.

use super::mcp_registry_wire::{MAX_PACKAGE_LEN, MAX_VERSION_LEN, is_safe_version};
use super::{is_safe_npm_package, is_safe_pypi_package, parse_registry_page};

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn page(servers: &serde_json::Value) -> Result<Vec<u8>, serde_json::Error> {
    serde_json::to_vec(&serde_json::json!({
        "servers": servers,
        "metadata": { "nextCursor": "next:1", "count": 1 }
    }))
}

#[test]
fn runnable_servers_become_profiles_that_start_turned_off() -> TestResult {
    let body = page(&serde_json::json!([
        { "server": {
            "name": "io.github.acme/notes",
            "description": "Notes",
            "version": "1.2.0",
            "remotes": [
                { "type": "sse", "url": "https://acme.example/sse" },
                { "type": "streamable-http", "url": "https://acme.example/mcp" }
            ]
        }},
        { "server": {
            "name": "io.github.acme/files",
            "version": "0.3.1",
            "packages": [{
                "registryType": "npm", "identifier": "@acme/files-mcp", "version": "0.3.1",
                "transport": { "type": "stdio" },
                "environmentVariables": [{ "name": "ROOT", "default": "." }]
            }]
        }},
        { "server": {
            "name": "io.github.acme/py",
            "version": "2.0.0",
            "packages": [{
                "registryType": "pypi", "identifier": "acme-mcp", "version": "2.0.0",
                "transport": { "type": "stdio" }
            }]
        }}
    ]))?;
    let parsed = parse_registry_page(&body)?;
    assert_eq!(parsed.next_cursor.as_deref(), Some("next:1"));
    let got: Vec<_> = parsed
        .entries
        .iter()
        .map(|e| {
            (
                e.server.name.as_str(),
                e.server.transport.as_str(),
                e.server.command.as_str(),
                e.server.args.clone(),
                e.server.url.as_str(),
                e.server.enabled,
            )
        })
        .collect();
    assert_eq!(
        got,
        vec![
            (
                "notes",
                "http",
                "",
                vec![],
                "https://acme.example/mcp",
                false
            ),
            (
                "files",
                "stdio",
                "npx",
                vec!["-y".to_owned(), "@acme/files-mcp@0.3.1".to_owned()],
                "",
                false
            ),
            (
                "py",
                "stdio",
                "uvx",
                vec!["acme-mcp==2.0.0".to_owned()],
                "",
                false
            ),
        ]
    );
    Ok(())
}

#[test]
fn servers_that_need_input_or_look_unsafe_are_left_out() -> TestResult {
    let stdio = |id: &str, extra: serde_json::Value| {
        let mut p = serde_json::json!({
            "registryType": "npm", "identifier": id, "version": "1.0.0",
            "transport": { "type": "stdio" }
        });
        if let (Some(map), Some(more)) = (p.as_object_mut(), extra.as_object()) {
            map.extend(more.clone());
        }
        serde_json::json!({ "server": { "name": format!("x/{id}"), "packages": [p] } })
    };
    let body = page(&serde_json::json!([
        stdio("needs-key", serde_json::json!({
            "environmentVariables": [{ "name": "API_KEY", "isRequired": true, "isSecret": true }]
        })),
        stdio("--eval=evil", serde_json::json!({})),
        stdio("semi;colon", serde_json::json!({})),
        { "server": { "name": "x/plain-http", "remotes": [
            { "type": "streamable-http", "url": "http://acme.example/mcp" }
        ]}},
        { "server": { "name": "x/templated", "remotes": [
            { "type": "streamable-http", "url": "https://{tenant}.acme.example/mcp" }
        ]}},
        { "server": { "name": "x/needs-header", "remotes": [
            { "type": "streamable-http", "url": "https://acme.example/mcp",
              "headers": [{ "name": "Authorization", "isRequired": true }] }
        ]}},
        { "server": { "name": "x/docker", "packages": [{
            "registryType": "oci", "identifier": "acme/mcp", "transport": { "type": "stdio" }
        }]}}
    ]))?;
    assert_eq!(parse_registry_page(&body)?.entries, Vec::new());
    assert!(parse_registry_page(b"{\"items\": []}").is_err());
    assert!(parse_registry_page(b"not json").is_err());
    Ok(())
}

#[test]
fn registry_rejects_loopback_private_remotes_and_traversal_package_tokens() -> TestResult {
    let body = page(&serde_json::json!([
        { "server": { "name": "x/loop1", "remotes": [
            { "type": "streamable-http", "url": "https://127.0.0.1:8443/mcp" }
        ]}},
        { "server": { "name": "x/loop2", "remotes": [
            { "type": "streamable-http", "url": "https://localhost/mcp" }
        ]}},
        { "server": { "name": "x/loop3", "remotes": [
            { "type": "streamable-http", "url": "https://[::1]/mcp" }
        ]}},
        { "server": { "name": "x/lan", "remotes": [
            { "type": "streamable-http", "url": "https://192.168.1.5/mcp" }
        ]}},
        { "server": { "name": "x/dot", "packages": [{
            "registryType": "npm", "identifier": "./evil", "transport": { "type": "stdio" }
        }]}},
        { "server": { "name": "x/parent", "packages": [{
            "registryType": "npm", "identifier": "../evil", "transport": { "type": "stdio" }
        }]}},
        { "server": { "name": "x/gh", "packages": [{
            "registryType": "npm", "identifier": "owner/repo", "transport": { "type": "stdio" }
        }]}},
        { "server": { "name": "x/py-slash", "packages": [{
            "registryType": "pypi", "identifier": "owner/repo", "transport": { "type": "stdio" }
        }]}}
    ]))?;
    assert_eq!(parse_registry_page(&body)?.entries, Vec::new());
    assert!(is_safe_npm_package("@acme/mcp-server"));
    assert!(is_safe_npm_package("mcp-server@1.2.3"));
    assert!(!is_safe_npm_package("./evil"));
    assert!(!is_safe_npm_package("@acme/.."));
    assert!(!is_safe_npm_package("owner/repo"));
    assert!(is_safe_pypi_package("acme-mcp_1"));
    assert!(!is_safe_pypi_package("./evil"));
    assert!(!is_safe_pypi_package("a..b"));
    Ok(())
}

#[test]
fn malformed_shapes_escaped_strings_and_page_cap() -> TestResult {
    assert!(parse_registry_page(b"{\"servers\": \"not-an-array\"}").is_err());
    assert!(parse_registry_page(b"{\"servers\": null}").is_err());
    assert!(parse_registry_page(b"{\"servers\": {}}").is_err());
    let body = page(&serde_json::json!([
        {},
        { "server": null },
        { "server": {
            "name": "io.github.acme/escaped",
            "title": "Acme \"Notes\"\nServer\u{0000}\u{001b}",
            "description": "Line1\nLine2\u{0007}",
            "remotes": [{
                "type": "streamable-http",
                "url": "https://acme.example/mcp",
                "variables": { "unused_map": { "default": "ok" } },
                "headers": [{ "name": "X-Port", "isRequired": true, "value": 443 }]
            }]
        }}
    ]))?;
    let parsed = parse_registry_page(&body)?;
    assert_eq!(parsed.entries.len(), 1);
    let first = parsed.entries.first().ok_or("missing entry")?;
    assert_eq!(first.server.name, "Acme \"Notes\"\nServer");
    assert_eq!(first.description, "Line1\nLine2");
    let many: Vec<_> = (0..50)
        .map(|idx| {
            serde_json::json!({
                "server": {
                    "name": format!("io.github.acme/s{idx}"),
                    "remotes": [{ "type": "streamable-http", "url": "https://acme.example/mcp" }]
                }
            })
        })
        .collect();
    let capped = parse_registry_page(&page(&serde_json::Value::Array(many))?)?;
    assert_eq!(capped.entries.len(), 40);
    Ok(())
}

#[test]
fn package_and_version_byte_validators_match_exact_grammars() {
    assert!(is_safe_npm_package("~pkg_1.2-beta@1.0.0-RC.1+build"));
    assert!(is_safe_npm_package("@~scope/pkg@1.2.3"));
    assert!(!is_safe_npm_package(""));
    assert!(!is_safe_npm_package("UpperCase"));
    assert!(!is_safe_npm_package("@scope/"));
    assert!(!is_safe_npm_package("@scope/pkg@"));
    assert!(!is_safe_npm_package("@scope/pkg@1@2"));
    assert!(!is_safe_npm_package(&"a".repeat(MAX_PACKAGE_LEN + 1)));

    assert!(is_safe_pypi_package("a"));
    assert!(is_safe_pypi_package("Pkg_1.2-rc1"));
    assert!(!is_safe_pypi_package(""));
    assert!(!is_safe_pypi_package("-bad"));
    assert!(!is_safe_pypi_package("bad-"));
    assert!(!is_safe_pypi_package(&"a".repeat(MAX_PACKAGE_LEN + 1)));

    assert!(is_safe_version("1.2.3-rc.1+build_4"));
    assert!(!is_safe_version(""));
    assert!(!is_safe_version("-1.0.0"));
    assert!(!is_safe_version("1..2"));
    assert!(!is_safe_version(&"1".repeat(MAX_VERSION_LEN + 1)));
}
