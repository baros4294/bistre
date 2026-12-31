//! Thin FFI wrappers for Rust-projected Display Frames, unified/split diffs,
//! and stateful incremental `StreamFrameProjector` handles using compact binary encoding.

use std::sync::LazyLock;

use bistre_protocol::{
    DiffDisplayFrame, DisplayFrame, DisplayFrameDelta, StreamFrameProjector,
    encode_diff_display_frame, encode_display_frame, encode_display_frame_delta,
    encode_display_frame_delta_into,
};
use parking_lot::Mutex;

const MAX_STREAM_PROJECTORS: usize = 64;

struct StreamEntry {
    projector: StreamFrameProjector,
    encode_scratch: Vec<u8>,
    last_out: Vec<u8>,
}

impl Default for StreamEntry {
    fn default() -> Self {
        Self {
            projector: StreamFrameProjector::new(),
            encode_scratch: Vec::new(),
            last_out: Vec::new(),
        }
    }
}

struct StreamRegistry {
    next_id: u64,
    handles: Vec<(u64, StreamEntry)>,
}

impl StreamRegistry {
    const fn new() -> Self {
        Self {
            next_id: 1,
            handles: Vec::new(),
        }
    }

    fn create(&mut self) -> u64 {
        while self.handles.len() >= MAX_STREAM_PROJECTORS {
            self.handles.remove(0);
        }
        let id = self.next_id;
        self.next_id = self.next_id.wrapping_add(1).max(1);
        self.handles.push((id, StreamEntry::default()));
        id
    }

    fn get_mut(&mut self, handle: u64) -> Option<&mut StreamEntry> {
        self.handles
            .iter_mut()
            .find_map(|(id, entry)| (*id == handle).then_some(entry))
    }

    fn get_or_insert_mut(&mut self, handle: u64) -> &mut StreamEntry {
        if let Some(idx) = self.handles.iter().position(|(id, _)| *id == handle) {
            // SAFETY-FREE: `idx` comes directly from `position` on `self.handles`.
            #[expect(
                clippy::indexing_slicing,
                reason = "idx was just returned by Iterator::position on self.handles"
            )]
            return &mut self.handles[idx].1;
        }
        while self.handles.len() >= MAX_STREAM_PROJECTORS {
            self.handles.remove(0);
        }
        self.handles.push((handle, StreamEntry::default()));
        let last_idx = self.handles.len() - 1;
        #[expect(
            clippy::indexing_slicing,
            reason = "self.handles was just pushed to so last_idx is in bounds"
        )]
        &mut self.handles[last_idx].1
    }

    fn remove(&mut self, handle: u64) {
        if let Some(idx) = self.handles.iter().position(|(id, _)| *id == handle) {
            self.handles.remove(idx);
        }
        if self.handles.is_empty() && self.handles.capacity() > 4 {
            self.handles.shrink_to(4);
        }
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
    let entry = reg.get_or_insert_mut(handle);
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
    let entry = reg.get_or_insert_mut(handle);
    let frame_delta = entry.projector.push_delta(delta);
    if encode_display_frame_delta_into(&frame_delta, &mut entry.encode_scratch).is_err()
        && encode_display_frame_delta_into(&DisplayFrameDelta::default(), &mut entry.encode_scratch)
            .is_err()
    {
        entry.encode_scratch.clear();
    }
    let len = entry.encode_scratch.len();
    if let Some(dst) = out.get_mut(..len) {
        dst.copy_from_slice(&entry.encode_scratch);
        entry.last_out = Vec::new();
        Ok(len)
    } else {
        entry.last_out = std::mem::take(&mut entry.encode_scratch);
        Err(len)
    }
}

/// Copies the cached output payload from the last [`stream_projector_push_into`] call into `out`,
/// then releases the cached buffer so burst allocations are not pinned across idle periods.
pub fn stream_projector_read_last_out(handle: u64, out: &mut [u8]) -> usize {
    let mut reg = STREAM_REGISTRY.lock();
    let Some(entry) = reg.get_mut(handle) else {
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
    entry.last_out = Vec::new();
    len
}

/// Resets an existing streaming projector handle for a new message.
pub fn stream_projector_reset(handle: u64) {
    if let Some(entry) = STREAM_REGISTRY.lock().get_mut(handle) {
        entry.projector.reset();
        entry.encode_scratch = Vec::new();
        entry.last_out = Vec::new();
    }
}

/// Destroys a streaming projector handle and releases its buffer.
pub fn stream_projector_destroy(handle: u64) {
    STREAM_REGISTRY.lock().remove(handle);
}

/// Releases cached scratch and overflow output buffers retained across active projector handles.
pub(crate) fn shrink_idle_buffers() {
    let mut reg = STREAM_REGISTRY.lock();
    for (_, entry) in &mut reg.handles {
        entry.projector.shrink_scratch();
        entry.encode_scratch = Vec::new();
        entry.last_out = Vec::new();
    }
    if reg.handles.is_empty() && reg.handles.capacity() > 4 {
        reg.handles.shrink_to(4);
    }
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

    #[test]
    fn stream_projector_releases_overflow_buffer_after_read_reset()
    -> Result<(), Box<dyn std::error::Error>> {
        let handle = stream_projector_create();
        let burst = format!("# Burst\n\n{}\n\n", "word ".repeat(2000));
        let mut tiny = [0_u8; 8];
        let required = match stream_projector_push_into(handle, &burst, &mut tiny) {
            Err(len) => len,
            Ok(len) => return Err(format!("expected overflow for {len}-byte payload").into()),
        };
        assert!(required > tiny.len());
        let mut grown = vec![0_u8; required];
        assert_eq!(stream_projector_read_last_out(handle, &mut grown), required);
        assert_eq!(
            STREAM_REGISTRY
                .lock()
                .get_mut(handle)
                .map(|e| e.last_out.capacity()),
            Some(0),
            "last_out must release capacity after read"
        );
        assert_eq!(
            stream_projector_push_into(handle, "small\n\n", &mut grown),
            Ok(stream_projector_push_into(handle, "small\n\n", &mut grown)
                .map_err(|req| format!("unexpected overflow {req}"))?)
        );
        assert_eq!(
            STREAM_REGISTRY
                .lock()
                .get_mut(handle)
                .map(|e| e.last_out.capacity()),
            Some(0),
            "in-place push must not retain last_out capacity"
        );
        let scratch_ptr_before = STREAM_REGISTRY
            .lock()
            .get_mut(handle)
            .map(|e| (e.encode_scratch.as_ptr(), e.encode_scratch.capacity()));
        assert!(stream_projector_push_into(handle, "next\n\n", &mut grown).is_ok());
        let scratch_ptr_after = STREAM_REGISTRY
            .lock()
            .get_mut(handle)
            .map(|e| (e.encode_scratch.as_ptr(), e.encode_scratch.capacity()));
        assert_eq!(
            scratch_ptr_after, scratch_ptr_before,
            "steady-state push_into must reuse encode_scratch without reallocating"
        );
        shrink_idle_buffers();
        assert_eq!(
            STREAM_REGISTRY
                .lock()
                .get_mut(handle)
                .map(|e| e.encode_scratch.capacity()),
            Some(0),
            "shrink_idle_buffers must release encode_scratch capacity"
        );
        stream_projector_reset(handle);
        stream_projector_destroy(handle);
        Ok(())
    }
}
