//! Property tests for bounded IPC wire framing (`decode_frame_header` and stream roundtrips).

use std::time::Duration;

use proptest::prelude::*;

use super::{
    IPC_CHUNK_FINAL_FLAG, IPC_CHUNKED_FLAG, IPC_FRAME_LEN_MASK, MAX_INLINE_IPC_FRAME_BYTES,
    decode_frame_header, read_ipc_frame_within, write_ipc_frame,
};

proptest! {
    /// Any arbitrary `u32` header either fails closed with `ipc_invalid_frame_len` or yields
    /// a bounded non-zero length `<= MAX_INLINE_IPC_FRAME_BYTES` with valid finality flags.
    #[test]
    fn decode_frame_header_never_panics_and_enforces_invariants(raw in any::<u32>()) {
        let chunked = (raw & IPC_CHUNKED_FLAG) != 0;
        let final_flag = (raw & IPC_CHUNK_FINAL_FLAG) != 0;
        let len = (raw & IPC_FRAME_LEN_MASK) as usize;
        let expected_ok = (chunked || !final_flag) && len > 0 && len <= MAX_INLINE_IPC_FRAME_BYTES;

        match decode_frame_header(raw) {
            Ok(header) => {
                prop_assert!(expected_ok);
                prop_assert_eq!(header.len, len);
                prop_assert_eq!(header.is_final, !chunked || final_flag);
            }
            Err(err) => {
                prop_assert!(!expected_ok);
                prop_assert_eq!(err.detail_code.as_deref(), Some("ipc_invalid_frame_len"));
            }
        }
    }

    /// Arbitrary JSON-serializable strings round-trip identically through `write_ipc_frame` and
    /// `read_ipc_frame_within`.
    #[test]
    fn inline_ipc_frame_roundtrips_arbitrary_strings(payload in ".*") {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_time()
            .build()
            .map_err(|e| TestCaseError::fail(e.to_string()))?;
        let decoded = rt.block_on(async {
            let mut wire = Vec::new();
            write_ipc_frame(&mut wire, &payload).await?;
            let mut cursor = std::io::Cursor::new(wire);
            read_ipc_frame_within::<_, String>(&mut cursor, Duration::from_secs(2)).await
        });
        let value = decoded.map_err(|e| TestCaseError::fail(format!("{e:?}")))?;
        prop_assert_eq!(value, payload);
    }

    /// Arbitrary raw byte streams (truncated headers, bad lengths, malformed JSON) never panic
    /// in `read_ipc_frame_within` and always terminate cleanly.
    #[test]
    fn read_ipc_frame_handles_arbitrary_untrusted_bytes(raw in prop::collection::vec(any::<u8>(), 0..512)) {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_time()
            .build()
            .map_err(|e| TestCaseError::fail(e.to_string()))?;
        let res = rt.block_on(async {
            let mut cursor = std::io::Cursor::new(raw);
            read_ipc_frame_within::<_, serde_json::Value>(&mut cursor, Duration::from_millis(500)).await
        });
        if let Ok(val) = res {
            // If random bytes happened to form a valid framed JSON value, it must re-serialize cleanly.
            prop_assert!(serde_json::to_vec(&val).is_ok());
        }
    }
}
