//! Sealed BLAKE3 minting, verification, revocation, and monotonic reissuance authority.

use core::fmt;
use std::sync::atomic::{AtomicU64, Ordering};

use super::narrow::{intersect_reissue_claims, narrow_claims, validate_claims_basic};
use super::path_confinement::normalize_roots;
use super::{
    CapabilityClaims, CapabilityError, CapabilityNarrowRequest, CapabilityToken, VerifiedCapability,
};

const CAPABILITY_DOMAIN_SEP: &[u8] = b"bistre.capability.v1\0";

/// Sealed minting and verification authority for per-turn capability tokens.
pub struct CapabilityAuthority {
    mac_key: [u8; 32],
    revision: AtomicU64,
}

impl fmt::Debug for CapabilityAuthority {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("CapabilityAuthority")
            .field("revision", &self.current_revision())
            .finish_non_exhaustive()
    }
}

impl CapabilityAuthority {
    /// Creates an authority sealed with a 32-byte key.
    pub const fn new(mac_key: [u8; 32]) -> Self {
        Self {
            mac_key,
            revision: AtomicU64::new(0),
        }
    }

    /// Returns the active policy revision stamped into newly minted tokens.
    pub fn current_revision(&self) -> u64 {
        self.revision.load(Ordering::Acquire)
    }

    /// Synchronously revokes all previously minted tokens by advancing the policy revision.
    pub fn invalidate(&self) -> u64 {
        self.revision.fetch_add(1, Ordering::AcqRel).wrapping_add(1)
    }

    /// Mints a new unforgeable capability token bound to the current policy revision.
    pub fn mint(&self, mut claims: CapabilityClaims) -> Result<CapabilityToken, CapabilityError> {
        validate_claims_basic(&claims)?;
        claims.policy_revision = self.current_revision();
        claims.workspace_roots = normalize_roots(&claims.workspace_roots);
        claims.network_hosts = claims.network_hosts.normalized();
        let mac = self.compute_mac(&claims)?;
        Ok(CapabilityToken::from_parts(claims, mac))
    }

    /// Verifies MAC authenticity, active policy revision, and non-expiration at `now_ms`.
    pub fn verify<'a>(
        &self,
        token: &'a CapabilityToken,
        now_ms: i64,
    ) -> Result<VerifiedCapability<'a>, CapabilityError> {
        self.verify_mac(token)?;
        let claims = token.claims();
        let current_revision = self.current_revision();
        if claims.policy_revision != current_revision {
            return Err(CapabilityError::Revoked {
                token_revision: claims.policy_revision,
                current_revision,
            });
        }
        if now_ms > claims.expires_at_ms {
            return Err(CapabilityError::Expired {
                expires_at_ms: claims.expires_at_ms,
                now_ms,
            });
        }
        Ok(VerifiedCapability::new(claims))
    }

    /// Derives a strictly narrowed child token from a verified `parent` token.
    /// Any attempt to widen roots, hosts, tools, read-only, risk tier, expiry, or budget fails.
    pub fn narrow(
        &self,
        parent: &CapabilityToken,
        req: &CapabilityNarrowRequest,
        now_ms: i64,
    ) -> Result<CapabilityToken, CapabilityError> {
        let verified = self.verify(parent, now_ms)?;
        let child_claims = narrow_claims(verified.claims(), req, now_ms)?;
        self.mint(child_claims)
    }

    /// Reissues an authenticated `existing` token at the current policy revision by taking the
    /// strict monotonic intersection of `existing` and `fresh_parent` claims.
    ///
    /// Fails closed if `existing` has an invalid MAC or is expired, if `fresh_parent` is invalid
    /// or expired, or if `(thread_id, run_id)` do not match. Never widens any claim beyond
    /// either `existing` or `fresh_parent`.
    pub fn reissue_monotonic(
        &self,
        existing: &CapabilityToken,
        fresh_parent: CapabilityClaims,
        now_ms: i64,
    ) -> Result<CapabilityToken, CapabilityError> {
        self.verify_mac(existing)?;
        let prev = existing.claims();
        if now_ms > prev.expires_at_ms {
            return Err(CapabilityError::Expired {
                expires_at_ms: prev.expires_at_ms,
                now_ms,
            });
        }
        let merged = intersect_reissue_claims(prev, fresh_parent, self.current_revision(), now_ms)?;
        self.mint(merged)
    }

    fn verify_mac(&self, token: &CapabilityToken) -> Result<(), CapabilityError> {
        let expected = self.compute_mac(token.claims())?;
        if blake3::Hash::from(*token.mac()) != blake3::Hash::from(expected) {
            return Err(CapabilityError::InvalidSignature);
        }
        Ok(())
    }

    fn compute_mac(&self, claims: &CapabilityClaims) -> Result<[u8; 32], CapabilityError> {
        let encoded = serde_json::to_vec(claims).map_err(|_| CapabilityError::InvalidClaims {
            field: "serialization",
        })?;
        let mut hasher = blake3::Hasher::new_keyed(&self.mac_key);
        hasher.update(CAPABILITY_DOMAIN_SEP);
        hasher.update(&encoded);
        Ok(*hasher.finalize().as_bytes())
    }
}
