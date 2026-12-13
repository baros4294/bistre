//! Path normalization helpers for untrusted imports (Spec 06 / Spec 07).
//!
//! Windows UNC paths (`\\server\share`, `//server/share`, `\\?\UNC\...`) are rejected before
//! filesystem access so probing an imported path never leaks SMB credentials.

/// Returns `true` for Windows UNC / device network paths in either or mixed slash styles.
pub(crate) fn is_windows_unc_path(raw: &str) -> bool {
    let normalized = raw.trim().replace('\\', "/").to_ascii_lowercase();
    if normalized.starts_with("//?/unc/") || normalized.starts_with("//./unc/") {
        return true;
    }
    if normalized.starts_with("//?/") || normalized.starts_with("//./") {
        // Local device namespace (`\\?\C:\...`) is not a network share.
        return false;
    }
    let bytes = normalized.as_bytes();
    bytes.len() > 2 && bytes[0] == b'/' && bytes[1] == b'/' && bytes[2] != b'/'
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unc_detection_covers_both_slash_styles() {
        assert!(is_windows_unc_path(r"\\attacker\share\font.ttf"));
        assert!(is_windows_unc_path("//attacker/share/font.ttf"));
        assert!(is_windows_unc_path(r"\\?\UNC\attacker\share"));
        assert!(is_windows_unc_path(r"\\.\UNC\attacker\share"));
        assert!(is_windows_unc_path(r"\\?\UNC/attacker/share"));
        assert!(!is_windows_unc_path(r"\\?\C:\Users\me"));
        assert!(!is_windows_unc_path(r"C:\Users\me\font.ttf"));
        assert!(!is_windows_unc_path("media/avatar.png"));
        assert!(!is_windows_unc_path("/usr/share/fonts"));
    }
}
