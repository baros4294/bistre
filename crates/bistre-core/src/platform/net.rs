//! Network address predicates shared by Wallet Shield, providers, and MCP.

pub use bistre_protocol::is_loopback_url;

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
    use super::{is_loopback_url, is_windows_unc_path};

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
}
