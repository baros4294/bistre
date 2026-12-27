//! Thin FFI wrappers for Rust-projected Display Frames, unified/split diffs,
//! and stateful incremental `StreamFrameProjector` handles using compact binary encoding.

use std::collections::BTreeMap;
use std::sync::LazyLock;

use bistre_protocol::{
    DiffDisplayFrame, DisplayFrame, DisplayFrameDelta, StreamFrameProjector,
    encode_diff_display_frame, encode_display_frame, encode_display_frame_delta,
};
use parking_lot::Mutex;

const MAX_STREAM_PROJECTORS: usize = 64;

struct StreamEntry {
    projector: StreamFrameProjector,
    last_out: Vec<u8>,
}

impl Default for StreamEntry {
    fn default() -> Self {
        Self {
            projector: StreamFrameProjector::new(),
            last_out: Vec::with_capacity(4096),
        }
    }
}

struct StreamRegistry {
    next_id: u64,
    handles: BTreeMap<u64, StreamEntry>,
}

impl StreamRegistry {
    const fn new() -> Self {
        Self {
            next_id: 1,
            handles: BTreeMap::new(),
        }
    }

    fn create(&mut self) -> u64 {
        while self.handles.len() >= MAX_STREAM_PROJECTORS {
            let Some(&oldest) = self.handles.keys().next() else {
                break;
            };
            self.handles.remove(&oldest);
        }
        let id = self.next_id;
        self.next_id = self.next_id.wrapping_add(1).max(1);
        self.handles.insert(id, StreamEntry::default());
        id
    }
}

static STREAM_REGISTRY: LazyLock<Mutex<StreamRegistry>> =
    LazyLock::new(|| Mutex::new(StreamRegistry::new()));

/// Projects Markdown into a compact binary `bistre_protocol::DisplayFrame` payload.
#[must_use]
pub fn project_display_frame_bin(markdown: &str, is_streaming: bool) -> Vec<u8> {
    let frame = bistre_protocol::project_markdown_display_frame(markdown, is_streaming);
    encode_display_frame(&frame).unwrap_or_else(|_| {
        encode_display_frame(&DisplayFrame::default()).unwrap_or_else(|_| Vec::new())
    })
}

/// Projects unified diff text into a compact binary `bistre_protocol::DiffDisplayFrame` payload.
#[must_use]
pub fn project_diff_frame_bin(diff_text: &str) -> Vec<u8> {
    let frame = bistre_protocol::project_diff_frame(diff_text);
    encode_diff_display_frame(&frame).unwrap_or_else(|_| {
        encode_diff_display_frame(&DiffDisplayFrame::default()).unwrap_or_else(|_| Vec::new())
    })
}

/// Flattens Markdown to plain text using the Rust `pulldown-cmark` projection.
#[must_use]
pub fn project_markdown_plain_text(markdown: &str) -> String {
    bistre_protocol::project_markdown_plain_text(markdown)
}

/// Allocates a stateful incremental [`StreamFrameProjector`] handle.
#[must_use]
pub fn stream_projector_create() -> u64 {
    STREAM_REGISTRY.lock().create()
}

/// Pushes a UTF-8 delta chunk into a streaming projector and returns a compact binary
/// `bistre_protocol::DisplayFrameDelta` payload.
#[must_use]
pub fn stream_projector_push_bin(handle: u64, delta: &str) -> Vec<u8> {
    let mut reg = STREAM_REGISTRY.lock();
    let entry = reg.handles.entry(handle).or_default();
    let frame_delta = entry.projector.push_delta(delta);
    encode_display_frame_delta(&frame_delta).unwrap_or_else(|_| {
        encode_display_frame_delta(&DisplayFrameDelta::default()).unwrap_or_else(|_| Vec::new())
    })
}

/// Pushes a UTF-8 delta chunk into a streaming projector and writes the compact binary
/// `DisplayFrameDelta` directly into caller-owned `out` if it fits.
///
/// Returns `Ok(written)` when `out` had sufficient capacity, or `Err(required_len)` when
/// the caller must grow `out` and call [`stream_projector_read_last_out`].
pub fn stream_projector_push_into(
    handle: u64,
    delta: &str,
    out: &mut [u8],
) -> Result<usize, usize> {
    let mut reg = STREAM_REGISTRY.lock();
    let entry = reg.handles.entry(handle).or_default();
    let frame_delta = entry.projector.push_delta(delta);
    entry.last_out.clear();
    let encoded = encode_display_frame_delta(&frame_delta).unwrap_or_else(|_| {
        encode_display_frame_delta(&DisplayFrameDelta::default()).unwrap_or_else(|_| Vec::new())
    });
    entry.last_out.extend_from_slice(&encoded);
    let len = entry.last_out.len();
    if let Some(dst) = out.get_mut(..len) {
        dst.copy_from_slice(&entry.last_out);
        Ok(len)
    } else {
        Err(len)
    }
}

/// Copies the cached output payload from the last [`stream_projector_push_into`] call into `out`.
pub fn stream_projector_read_last_out(handle: u64, out: &mut [u8]) -> usize {
    let reg = STREAM_REGISTRY.lock();
    let Some(entry) = reg.handles.get(&handle) else {
        return 0;
    };
    let len = entry.last_out.len();
    if len == 0 {
        return 0;
    }
    let Some(dst) = out.get_mut(..len) else {
        return 0;
    };
    dst.copy_from_slice(&entry.last_out);
    len
}

/// Resets an existing streaming projector handle for a new message.
pub fn stream_projector_reset(handle: u64) {
    if let Some(entry) = STREAM_REGISTRY.lock().handles.get_mut(&handle) {
        entry.projector.reset();
        entry.last_out.clear();
    }
}

/// Destroys a streaming projector handle and releases its buffer.
pub fn stream_projector_destroy(handle: u64) {
    STREAM_REGISTRY.lock().handles.remove(&handle);
}

#[cfg(test)]
mod tests {
    use bistre_protocol::{
        CalloutKind, DisplayBlockKind, DisplayFrameOp, decode_diff_display_frame,
        decode_display_frame, decode_display_frame_delta,
    };

    use super::*;

    #[test]
    fn display_frame_diff_bin_roundtrip() -> Result<(), Box<dyn std::error::Error>> {
        let md_bin = project_display_frame_bin("# Hi\n\n> [!TIP]\n> Body", false);
        let frame = decode_display_frame(&md_bin)?;
        assert!(matches!(
            frame.blocks.first().map(|b| &b.kind),
            Some(DisplayBlockKind::Heading { level: 1, .. })
        ));
        assert!(matches!(
            frame.blocks.get(1).map(|b| &b.kind),
            Some(DisplayBlockKind::BlockQuote {
                callout: Some(CalloutKind::Tip),
                ..
            })
        ));

        let diff_bin = project_diff_frame_bin("@@ -1,1 +1,2 @@\n-a\n+b\n+c");
        let diff = decode_diff_display_frame(&diff_bin)?;
        assert_eq!(diff.added, 2);
        assert_eq!(diff.removed, 1);
        assert_eq!(diff.line_range.as_deref(), Some("L1-2"));

        assert_eq!(project_markdown_plain_text("**bold** `code`"), "bold code");
        Ok(())
    }

    #[test]
    fn stream_projector_handle_lifecycle() -> Result<(), Box<dyn std::error::Error>> {
        let handle = stream_projector_create();
        assert!(handle > 0);
        let d1 = decode_display_frame_delta(&stream_projector_push_bin(handle, "Hello\n\n"))?;
        assert!(matches!(
            d1.ops.first(),
            Some(DisplayFrameOp::Append { .. })
        ));
        assert_eq!(d1.committed_count, 1);

        stream_projector_reset(handle);
        let d2 = decode_display_frame_delta(&stream_projector_push_bin(handle, "Fresh"))?;
        assert_eq!(d2.frame_seq, 1);

        stream_projector_destroy(handle);
        Ok(())
    }
}
