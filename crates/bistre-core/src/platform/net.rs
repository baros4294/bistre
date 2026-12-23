//! Network address predicates shared by Wallet Shield, providers, and MCP.

pub use bistre_protocol::is_loopback_url;
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};

/// Parses an `http(s)` URL and rejects embedded userinfo credentials.
pub(crate) fn parse_http_url_without_credentials(
    raw: &str,
    invalid_detail: &str,
    scheme_key: DiagnosticKey,
    scheme_detail: &str,
) -> BistreResult<reqwest::Url> {
    let parsed = reqwest::Url::parse(raw.trim())
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InvalidInput, invalid_detail))?;
    if !matches!(parsed.scheme(), "http" | "https") {
        return Err(BistreError::with_detail(scheme_key, scheme_detail));
    }
    if !parsed.username().is_empty() || parsed.password().is_some() {
        return Err(BistreError::with_detail(
            DiagnosticKey::NetworkDestinationBlocked,
            "embedded_credentials",
        ));
    }
    Ok(parsed)
}

/// Returns `true` for Windows UNC shares, mixed-slash network paths, and NT device/object-manager
/// prefixes (`\\server\share`, `//server/share`, `/\server\share`, `\??\`, `\\?\`, `\\.\`,
/// `GLOBALROOT`, `Global\UNC`, case-insensitive) (`A-130`).
pub fn is_windows_unc_path(raw: &str) -> bool {
    let normalized = raw.trim().replace('\\', "/").to_ascii_lowercase();
    if normalized.starts_with("/??/")
        || normalized.starts_with("//?/")
        || normalized.starts_with("//./")
        || normalized.contains("/globalroot/")
        || normalized.ends_with("/globalroot")
        || normalized.contains("/global/unc/")
        || normalized.ends_with("/global/unc")
    {
        return true;
    }
    let bytes = normalized.as_bytes();
    matches!(bytes, [b'/', b'/', third, ..] if *third != b'/')
}

#[cfg(test)]
mod tests {
    use super::{
        BistreResult, DiagnosticKey, is_loopback_url, is_windows_unc_path,
        parse_http_url_without_credentials,
    };

    #[test]
    fn parse_http_url_rejects_bad_scheme_and_partial_or_full_credentials() -> BistreResult<()> {
        let parsed = parse_http_url_without_credentials(
            "  https://example.com/v1  ",
            "bad_url",
            DiagnosticKey::InvalidInput,
            "bad_scheme",
        )?;
        assert_eq!(parsed.as_str(), "https://example.com/v1");
        let http_parsed = parse_http_url_without_credentials(
            "http://127.0.0.1:8080/v1",
            "bad_url",
            DiagnosticKey::InvalidInput,
            "bad_scheme",
        )?;
        assert_eq!(http_parsed.as_str(), "http://127.0.0.1:8080/v1");

        let invalid = parse_http_url_without_credentials(
            "not a url",
            "bad_url",
            DiagnosticKey::NetworkDestinationBlocked,
            "bad_scheme",
        );
        assert!(matches!(
            invalid,
            Err(err) if err.key == DiagnosticKey::InvalidInput
                && err.detail_code.as_deref() == Some("bad_url")
        ));

        let bad_scheme = parse_http_url_without_credentials(
            "ftp://example.com/v1",
            "bad_url",
            DiagnosticKey::NetworkDestinationBlocked,
            "bad_scheme",
        );
        assert!(matches!(
            bad_scheme,
            Err(err) if err.key == DiagnosticKey::NetworkDestinationBlocked
                && err.detail_code.as_deref() == Some("bad_scheme")
        ));

        for with_creds in [
            "https://user:pass@example.com/v1",
            "https://user@example.com/v1",
            "https://:pass@example.com/v1",
        ] {
            let blocked = parse_http_url_without_credentials(
                with_creds,
                "bad_url",
                DiagnosticKey::InvalidInput,
                "bad_scheme",
            );
            assert!(
                matches!(
                    blocked,
                    Err(ref err) if err.key == DiagnosticKey::NetworkDestinationBlocked
                        && err.detail_code.as_deref() == Some("embedded_credentials")
                ),
                "expected embedded_credentials rejection for {with_creds}, got {blocked:?}"
            );
        }
        Ok(())
    }

    #[test]
    fn unc_detection_covers_both_slash_styles() {
        for blocked in [
            r"\\attacker\share\font.ttf",
            "//attacker/share/font.ttf",
            r"/\attacker\share\font.ttf",
            r"\/attacker/share/font.ttf",
            r"\\?\UNC\attacker\share",
            r"\\.\UNC\attacker\share",
            r"\\?\UNC/attacker/share",
            r"\??\UNC\attacker\share",
            r"\??\C:\Windows\System32",
            r"\\?\GLOBALROOT\Device\Mup\attacker\share",
            r"\\.\Global\UNC\attacker\share",
            r"\\?\C:\Users\me",
        ] {
            assert!(is_windows_unc_path(blocked), "{blocked}");
        }
        for allowed in [
            r"C:\Users\me\font.ttf",
            "media/avatar.png",
            "/usr/share/fonts",
        ] {
            assert!(!is_windows_unc_path(allowed), "{allowed}");
        }
    }

    #[test]
    fn loopback_is_decided_by_parsed_host() {
        for ok in [
            "http://localhost:11434/v1",
            "http://LOCALHOST",
            "https://127.0.0.1:8080",
            "http://127.9.9.9",
            "http://[::1]:8080/v1",
            "http://user:pw@localhost:1234",
        ] {
            assert!(is_loopback_url(ok), "{ok}");
        }
        for bad in [
            "http://localhost.evil.com/v1",
            "http://127.0.0.1.nip.io",
            "https://localhost@evil.com",
            "http://evil.com/?localhost",
            "ftp://127.0.0.1",
            "file:///localhost",
            "localhost:8080",
            "",
        ] {
            assert!(!is_loopback_url(bad), "{bad}");
        }
    }

    #[test]
    fn iana_special_purpose_ranges_are_blocked() {
        let ip = |s: &str| {
            s.parse::<std::net::IpAddr>()
                .unwrap_or(std::net::IpAddr::V4(std::net::Ipv4Addr::UNSPECIFIED))
        };
        for blocked_ip in [
            "0.0.0.0",
            "10.1.2.3",
            "100.64.0.1",
            "100.127.255.254",
            "127.0.0.1",
            "169.254.169.254",
            "172.16.0.1",
            "172.31.255.255",
            "192.0.0.8",
            "192.0.2.1",
            "192.168.1.1",
            "198.18.0.1",
            "198.51.100.7",
            "203.0.113.9",
            "224.0.0.1",
            "240.0.0.1",
            "255.255.255.255",
            "::",
            "::1",
            "::ffff:127.0.0.1",
            "::ffff:10.0.0.1",
            "64:ff9b::a00:1",
            "2001:db8::1",
            "2001::1",
            "2002::1",
            "3fff::1",
            "fc00::1",
            "fd12:3456::1",
            "fe80::1",
            "ff02::1",
        ] {
            assert!(
                !crate::ssrf::is_public_ip(ip(blocked_ip)),
                "{blocked_ip} must be blocked"
            );
        }
        for public_ip in [
            "1.1.1.1",
            "8.8.8.8",
            "100.128.0.1",
            "172.32.0.1",
            "2606:4700::1111",
            "64:ff9b::808:808",
            "::ffff:8.8.8.8",
        ] {
            assert!(
                crate::ssrf::is_public_ip(ip(public_ip)),
                "{public_ip} must be allowed"
            );
        }
    }
}
