//! Typed `BistreError` constructors shared across workspace crates.

use bistre_protocol::{BistreError, DiagnosticKey};

fn err_with_detail_owned(key: DiagnosticKey, detail: String) -> BistreError {
    BistreError::with_detail(key, detail)
}

macro_rules! def_err {
    ($($name:ident => $key:ident),+ $(,)?) => {
        $(#[inline]
        pub fn $name(detail: impl Into<String>) -> BistreError {
            err_with_detail_owned(DiagnosticKey::$key, detail.into())
        })+
    };
}

def_err!(
    err_invalid => InvalidInput,
    err_tier => ToolTierBlocked,
    err_provider => ProviderRequestFailed,
    err_internal => InternalError,
    err_mcp => McpRequestFailed,
    err_not_found => StorageNotFound,
    err_stream => ProviderStreamInterrupted,
    err_running => RuntimeAlreadyRunning,
    err_path_denied => ToolPathDenied,
    err_blocked => NetworkDestinationBlocked,
    err_approval => ToolApprovalRequired,
    err_wallet => WalletCheckUnavailable,
    err_io => StorageIoError,
    err_price_unknown => WalletPriceUnknown,
    err_export => ExportFailed,
    err_ota_check => OtaCheckFailed,
    err_ota_integrity => OtaIntegrityFailed,
    err_stale_read => ToolStaleRead,
);
