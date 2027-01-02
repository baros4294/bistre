//! Cryptographic verification (`minisign-verify`), SHA-256 digest checks,
//! OS secret vault implementations, and child-process containment shims for Bistre (ADR-0010).
//!
//! Invariants:
//! - Offline Ed25519 signature verification via zero-dependency `minisign-verify 0.3`.
//! - Zero secret values logged; secrets wrapped in `Zeroizing<Vec<u8>>`.
//! - API keys remain locked to the execution node's `SecretVault`.

pub mod containment;
#[cfg(not(target_os = "android"))]
mod daemon_env;
#[cfg(windows)]
mod daemon_env_win32;
pub mod dpapi;
pub mod env_scrub;
pub mod fs_confinement;
pub mod pipe_identity;
pub mod s3_sigv4;
pub mod sealed;
pub mod snapshot_cipher;
#[cfg(unix)]
mod unix_guard;
#[cfg(windows)]
mod windows_child_win32;

use std::path::Path;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
#[cfg(feature = "minisign")]
use minisign_verify::{PublicKey, Signature};
use sha2::{Digest, Sha256};
#[cfg(windows)]
use zeroize::Zeroizing;

pub use bistre_protocol::VaultState;
pub use dpapi::DPAPI_PREFIX;
pub use sealed::VaultKey;

/// Filename of the local sealed secret vault inside `<data_dir>`.
pub const LOCAL_VAULT_FILE: &str = "bistre_vault.local.json";

/// Filename of the Windows DPAPI secret vault inside `<data_dir>`.
pub const DPAPI_VAULT_FILE: &str = "bistre_vault.dpapi.json";

fn file_exists_fail_closed(path: &Path) -> bool {
    match std::fs::symlink_metadata(path) {
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => false,
        Ok(_) | Err(_) => true,
    }
}

/// Returns the vault filename that [`LocalSecretVault::open`] uses for `has_explicit_key` on the
/// current platform (`bistre_vault.dpapi.json` on Windows without an explicit key, otherwise
/// `bistre_vault.local.json`).
#[must_use]
pub const fn vault_file_for_key(has_explicit_key: bool) -> &'static str {
    if cfg!(windows) && !has_explicit_key {
        DPAPI_VAULT_FILE
    } else {
        LOCAL_VAULT_FILE
    }
}

/// Returns `true` when the active vault file for `has_explicit_key` already exists in `data_dir`
/// (or cannot be proven absent due to an I/O error, failing closed).
pub fn vault_file_exists_for_key(data_dir: &Path, has_explicit_key: bool) -> bool {
    file_exists_fail_closed(&data_dir.join(vault_file_for_key(has_explicit_key)))
}

/// Returns `true` when `bistre_vault.local.json` already exists in `data_dir` (or cannot be
/// proven absent due to an I/O error, failing closed).
pub fn local_vault_exists(data_dir: &Path) -> bool {
    file_exists_fail_closed(&data_dir.join(LOCAL_VAULT_FILE))
}

/// Computes lowercase hex-encoded SHA-256 digest of `payload`.
pub fn sha256_hex(payload: &[u8]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(payload);
    hex::encode(hasher.finalize())
}

/// Generates a 128-bit cryptographic random lowercase hex nonce (32 hex chars).
pub fn random_nonce_hex() -> BistreResult<String> {
    let mut bytes = [0_u8; 16];
    getrandom::fill(&mut bytes)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "csprng_failed"))?;
    Ok(hex::encode(bytes))
}

/// Incremental SHA-256 for streamed payloads (OTA downloads hash 64 KiB chunks as they arrive).
#[derive(Debug, Clone, Default)]
pub struct Sha256Stream {
    hasher: Sha256,
}

impl Sha256Stream {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn update(&mut self, chunk: &[u8]) {
        self.hasher.update(chunk);
    }

    /// Finishes the digest as lowercase hex.
    pub fn finalize_hex(self) -> String {
        hex::encode(self.hasher.finalize())
    }
}

/// Streams a file in 64 KiB chunks and returns `(lowercase_sha256_hex, size_bytes)`.
pub fn sha256_file(path: &Path) -> std::io::Result<(String, u64)> {
    use std::io::Read as _;
    let mut file = std::fs::File::open(path)?;
    let mut hasher = Sha256Stream::new();
    let mut buf = vec![0_u8; 64 * 1024];
    let mut size = 0_u64;
    loop {
        let n = file.read(&mut buf)?;
        if n == 0 {
            return Ok((hasher.finalize_hex(), size));
        }
        if let Some(chunk) = buf.get(..n) {
            hasher.update(chunk);
        }
        size = size.saturating_add(u64::try_from(n).unwrap_or(u64::MAX));
    }
}

/// Verifies a Minisign Ed25519 signature over `payload` against a base64-encoded public key.
///
/// Rejects legacy (non-prehashed) signatures unless explicitly encoded as valid minisign format,
/// enforcing strict Ed25519 verification with zero external C crypto dependencies.
#[cfg(feature = "minisign")]
pub fn verify_minisign_bytes(
    public_key_b64: &str,
    payload: &[u8],
    signature_text: &str,
) -> BistreResult<()> {
    let pk = PublicKey::from_base64(public_key_b64.trim()).map_err(|_| {
        BistreError::with_detail(DiagnosticKey::CryptoSignatureInvalid, "invalid_public_key")
    })?;
    let sig = Signature::decode(signature_text.trim()).map_err(|_| {
        BistreError::with_detail(
            DiagnosticKey::CryptoSignatureInvalid,
            "invalid_signature_format",
        )
    })?;
    pk.verify(payload, &sig, false).map_err(|_| {
        BistreError::with_detail(DiagnosticKey::CryptoSignatureInvalid, "signature_mismatch")
    })?;
    Ok(())
}

/// Reserved entry holding a sealed constant, used to detect that the vault key changed.
pub(crate) const KEY_CHECK_ENTRY: &str = "__bistre_vault_check__";
pub(crate) const KEY_CHECK_PLAIN: &[u8] = b"bistre-vault-check-v1";
pub(crate) const RESERVED_PREFIX: &str = "__bistre_";

mod local_vault;
mod local_vault_txn;
pub use local_vault::{LocalSecretVault, VaultProtection};
pub use local_vault_txn::VaultSnapshot;

/// Atomically replaces `path` with `bytes`: owner-only (`0o600` on Unix / owner-only DACL on
/// Windows) temp file with random suffix (`create_new`), `sync_all`, drop-guard `.tmp` cleanup
/// on rename failure, then rename over the target.
pub(crate) fn write_atomic_restricted(path: &Path, bytes: &[u8]) -> BistreResult<()> {
    let vault_err = || BistreError::new(DiagnosticKey::CryptoVaultUnavailable);
    bistre_protocol::atomic_write_bytes_private(path, bytes).map_err(|_| vault_err())?;
    pipe_identity::restrict_path_owner_only(path).map_err(|_| vault_err())
}

#[cfg(windows)]
#[expect(
    unsafe_code,
    reason = "Audited Win32 DPAPI FFI wrapper for CurrentUser secret protection (ADR-0010)."
)]
pub(crate) fn dpapi_protect_bytes(plain: &[u8], entropy: Option<&[u8]>) -> BistreResult<Vec<u8>> {
    use core::ptr;
    use windows_sys::Win32::Foundation::LocalFree;
    use windows_sys::Win32::Security::Cryptography::{
        CRYPT_INTEGER_BLOB, CRYPTPROTECT_UI_FORBIDDEN, CryptProtectData,
    };

    let len = u32::try_from(plain.len())
        .map_err(|_| BistreError::new(DiagnosticKey::CryptoVaultUnavailable))?;
    let mut input_buf = Zeroizing::new(plain.to_vec());
    let in_blob = CRYPT_INTEGER_BLOB {
        cbData: len,
        pbData: input_buf.as_mut_ptr(),
    };
    let mut entropy_buf = entropy.map(<[u8]>::to_vec);
    let entropy_blob = match entropy_buf.as_mut() {
        Some(buf) => Some(CRYPT_INTEGER_BLOB {
            cbData: u32::try_from(buf.len())
                .map_err(|_| BistreError::new(DiagnosticKey::CryptoVaultUnavailable))?,
            pbData: buf.as_mut_ptr(),
        }),
        None => None,
    };
    let entropy_ptr = entropy_blob.as_ref().map_or(ptr::null(), |b| &raw const *b);
    let mut out_blob = CRYPT_INTEGER_BLOB {
        cbData: 0,
        pbData: ptr::null_mut(),
    };
    // SAFETY: `in_blob` and optional `entropy_blob` point to live buffers for their lengths;
    // `out_blob` is populated by Windows DPAPI and freed via `LocalFree` after copy.
    let ok = unsafe {
        CryptProtectData(
            &raw const in_blob,
            ptr::null(),
            entropy_ptr,
            ptr::null_mut(),
            ptr::null(),
            CRYPTPROTECT_UI_FORBIDDEN,
            &raw mut out_blob,
        )
    };
    if ok == 0 || out_blob.pbData.is_null() {
        return Err(BistreError::new(DiagnosticKey::CryptoVaultUnavailable));
    }
    let out_len = usize::try_from(out_blob.cbData)
        .map_err(|_| BistreError::new(DiagnosticKey::CryptoVaultUnavailable))?;
    // SAFETY: `out_blob.pbData` is valid for `out_len` bytes allocated by `LocalAlloc`.
    let result = unsafe {
        let vec = core::slice::from_raw_parts(out_blob.pbData, out_len).to_vec();
        let freed = LocalFree(out_blob.pbData.cast());
        debug_assert!(freed.is_null(), "LocalFree failed for a DPAPI buffer");
        vec
    };
    Ok(result)
}

#[cfg(windows)]
#[expect(
    unsafe_code,
    reason = "Audited Win32 DPAPI FFI wrapper for CurrentUser secret unprotection (ADR-0010)."
)]
pub(crate) fn dpapi_unprotect_bytes(
    cipher: &[u8],
    entropy: Option<&[u8]>,
) -> BistreResult<Zeroizing<Vec<u8>>> {
    use core::ptr;
    use windows_sys::Win32::Foundation::LocalFree;
    use windows_sys::Win32::Security::Cryptography::{
        CRYPT_INTEGER_BLOB, CRYPTPROTECT_UI_FORBIDDEN, CryptUnprotectData,
    };

    let len = u32::try_from(cipher.len())
        .map_err(|_| BistreError::new(DiagnosticKey::CryptoVaultUnavailable))?;
    let mut cipher_buf = cipher.to_vec();
    let in_blob = CRYPT_INTEGER_BLOB {
        cbData: len,
        pbData: cipher_buf.as_mut_ptr(),
    };
    let mut entropy_buf = entropy.map(<[u8]>::to_vec);
    let entropy_blob = match entropy_buf.as_mut() {
        Some(buf) => Some(CRYPT_INTEGER_BLOB {
            cbData: u32::try_from(buf.len())
                .map_err(|_| BistreError::new(DiagnosticKey::CryptoVaultUnavailable))?,
            pbData: buf.as_mut_ptr(),
        }),
        None => None,
    };
    let entropy_ptr = entropy_blob.as_ref().map_or(ptr::null(), |b| &raw const *b);
    let mut out_blob = CRYPT_INTEGER_BLOB {
        cbData: 0,
        pbData: ptr::null_mut(),
    };
    // SAFETY: `in_blob` and optional `entropy_blob` point to live buffers for their lengths;
    // `out_blob` is populated by Windows DPAPI, copied into `Zeroizing`, zeroed, and freed.
    let ok = unsafe {
        CryptUnprotectData(
            &raw const in_blob,
            ptr::null_mut(),
            entropy_ptr,
            ptr::null_mut(),
            ptr::null(),
            CRYPTPROTECT_UI_FORBIDDEN,
            &raw mut out_blob,
        )
    };
    if ok == 0 || out_blob.pbData.is_null() {
        return Err(BistreError::new(DiagnosticKey::CryptoVaultUnavailable));
    }
    let out_len = usize::try_from(out_blob.cbData)
        .map_err(|_| BistreError::new(DiagnosticKey::CryptoVaultUnavailable))?;
    // SAFETY: `out_blob.pbData` is valid for `out_len` bytes; zeroed in place and freed.
    let plain = unsafe {
        let slice = core::slice::from_raw_parts_mut(out_blob.pbData, out_len);
        let owned = Zeroizing::new(slice.to_vec());
        zeroize::Zeroize::zeroize(slice);
        let freed = LocalFree(out_blob.pbData.cast());
        debug_assert!(freed.is_null(), "LocalFree failed for a DPAPI buffer");
        owned
    };
    Ok(plain)
}

/// Tunes the glibc Linux allocator before worker threads spawn (`M_ARENA_MAX = 2`,
/// `M_MMAP_THRESHOLD = 128 KiB`, `M_TRIM_THRESHOLD = 128 KiB`) so daemon bursts release
/// freed native memory promptly. No-op on non-glibc platforms.
pub fn tune_process_allocator() {
    #[cfg(all(target_os = "linux", target_env = "gnu"))]
    {
        const M_TRIM_THRESHOLD: core::ffi::c_int = -1;
        const M_MMAP_THRESHOLD: core::ffi::c_int = -3;
        const M_ARENA_MAX: core::ffi::c_int = -8;
        #[expect(
            unsafe_code,
            reason = "Standard glibc mallopt(M_ARENA_MAX, M_MMAP_THRESHOLD, M_TRIM_THRESHOLD) bounds per-thread arenas before worker threads start."
        )]
        unsafe extern "C" {
            fn mallopt(param: core::ffi::c_int, value: core::ffi::c_int) -> core::ffi::c_int;
        }
        #[expect(
            unsafe_code,
            reason = "Invoked once on the main thread before spawning Tokio workers with documented glibc mallopt constants."
        )]
        // SAFETY: Documented glibc mallopt option codes called before worker threads spawn.
        unsafe {
            let _arena_ok = mallopt(M_ARENA_MAX, 2);
            let _mmap_ok = mallopt(M_MMAP_THRESHOLD, 128 * 1024);
            let _trim_ok = mallopt(M_TRIM_THRESHOLD, 128 * 1024);
        }
    }
}

/// Returns freed native heap pages back to the OS via Android Bionic Scudo `mallopt`
/// (`M_DECAY_TIME` + `M_PURGE`), glibc Linux `malloc_trim(0)`, or Win32 `HeapCompact`.
/// No-op on other platforms.
pub fn purge_os_allocator() {
    #[cfg(windows)]
    {
        use windows_sys::Win32::System::Memory::{GetProcessHeap, HeapCompact};

        #[expect(
            unsafe_code,
            reason = "Standard Win32 HeapCompact releases free heap blocks to Windows without evicting active working-set pages."
        )]
        // SAFETY: `GetProcessHeap` returns a valid process-scoped Win32 handle;
        // `HeapCompact` is a thread-safe OS heap compaction call.
        unsafe {
            let heap = GetProcessHeap();
            if !heap.is_null() {
                let _compacted = HeapCompact(heap, 0);
            }
        }
    }
    #[cfg(target_os = "android")]
    {
        const M_DECAY_TIME: core::ffi::c_int = -100;
        const M_PURGE: core::ffi::c_int = -101;
        const M_PURGE_ALL: core::ffi::c_int = -104;
        #[expect(
            unsafe_code,
            reason = "Standard Android Bionic libc mallopt(M_DECAY_TIME/M_PURGE/M_PURGE_ALL) returns freed native heap pages to the OS."
        )]
        unsafe extern "C" {
            fn mallopt(param: core::ffi::c_int, value: core::ffi::c_int) -> core::ffi::c_int;
        }
        #[expect(
            unsafe_code,
            reason = "mallopt with documented Android Bionic M_DECAY_TIME, M_PURGE, and M_PURGE_ALL constants is thread-safe."
        )]
        // SAFETY: `mallopt` is a thread-safe Bionic libc function taking integer option codes.
        unsafe {
            let _decay_rc = mallopt(M_DECAY_TIME, 1);
            let _purge_rc = mallopt(M_PURGE, 0);
            let _purge_all_rc = mallopt(M_PURGE_ALL, 0);
        }
    }
    #[cfg(all(target_os = "linux", target_env = "gnu"))]
    {
        #[expect(
            unsafe_code,
            reason = "Standard glibc malloc_trim(0) returns freed native heap pages back to Linux."
        )]
        unsafe extern "C" {
            fn malloc_trim(pad: usize) -> core::ffi::c_int;
        }
        #[expect(
            unsafe_code,
            reason = "malloc_trim(0) is a thread-safe glibc function that releases free heap pages to the OS."
        )]
        // SAFETY: `malloc_trim(0)` takes a byte padding count and is safe to call from any thread.
        unsafe {
            let _trimmed = malloc_trim(0);
        }
    }
}

#[cfg(test)]
mod vault_tests;
