use super::*;

const LOW_IL: u32 = 0x1000;
const MEDIUM_IL: u32 = 0x2000;
const HIGH_IL: u32 = 0x3000;

#[test]
fn owner_only_pipe_sddl_includes_protected_dacl_and_medium_sacl() {
    let pipe_sddl = owner_only_pipe_sddl("S-1-5-21-100-200-300-1001", "", true);
    assert!(pipe_sddl.starts_with("D:P(A;;GA;;;S-1-5-21-100-200-300-1001)(A;;GA;;;SY)"));
    assert!(pipe_sddl.ends_with("S:(ML;;NW;;;ME)"));

    let dir_sddl = owner_only_pipe_sddl("S-1-5-21-100-200-300-1001", "OICI", false);
    assert_eq!(
        dir_sddl,
        "D:P(A;OICI;GA;;;S-1-5-21-100-200-300-1001)(A;OICI;GA;;;SY)"
    );
}

#[test]
fn peer_identity_policy_accepts_same_user_medium_and_high_rejects_low_and_appcontainer() {
    // Same-user Medium and High peers (including Medium-vs-High elevation pairs) are allowed.
    assert!(peer_identity_allowed(
        true,
        false,
        MEDIUM_IL,
        MIN_REQUIRED_INTEGRITY_RID
    ));
    assert!(peer_identity_allowed(
        true,
        false,
        HIGH_IL,
        MIN_REQUIRED_INTEGRITY_RID
    ));
    // Low integrity, AppContainer, and different-user peers are rejected.
    assert!(!peer_identity_allowed(
        true,
        false,
        LOW_IL,
        MIN_REQUIRED_INTEGRITY_RID
    ));
    assert!(!peer_identity_allowed(
        true,
        true,
        MEDIUM_IL,
        MIN_REQUIRED_INTEGRITY_RID
    ));
    assert!(!peer_identity_allowed(
        true,
        true,
        HIGH_IL,
        MIN_REQUIRED_INTEGRITY_RID
    ));
    assert!(!peer_identity_allowed(
        false,
        false,
        HIGH_IL,
        MIN_REQUIRED_INTEGRITY_RID
    ));
}

#[test]
fn token_info_buffer_layout_checks_bounds() -> BistreResult<()> {
    assert!(token_info_buffer_layout(0).is_err());
    assert_eq!(token_info_buffer_layout(1)?, (1, 8));
    assert_eq!(token_info_buffer_layout(8)?, (1, 8));
    assert_eq!(token_info_buffer_layout(9)?, (2, 16));
    assert_eq!(token_info_buffer_layout(MAX_TOKEN_INFO_BYTES)?, (512, 4096));
    assert!(token_info_buffer_layout(MAX_TOKEN_INFO_BYTES + 1).is_err());
    Ok(())
}
