//! Thin FFI wrappers for Rust-projected Display Frames, unified/split diffs,
//! and stateful incremental `StreamFrameProjector` handles.

use std::collections::BTreeMap;
use std::sync::LazyLock;

use bistre_protocol::StreamFrameProjector;
use parking_lot::Mutex;

const MAX_STREAM_PROJECTORS: usize = 64;

struct StreamRegistry {
    next_id: u64,
    handles: BTreeMap<u64, StreamFrameProjector>,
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
        self.handles.insert(id, StreamFrameProjector::new());
        id
    }
}

static STREAM_REGISTRY: LazyLock<Mutex<StreamRegistry>> =
    LazyLock::new(|| Mutex::new(StreamRegistry::new()));

/// Projects Markdown into a serialized `bistre_protocol::DisplayFrame` JSON payload.
#[must_use]
pub fn project_display_frame_json(markdown: &str, is_streaming: bool) -> String {
    let frame = bistre_protocol::project_markdown_display_frame(markdown, is_streaming);
    serde_json::to_string(&frame)
        .unwrap_or_else(|_| r#"{"schema_version":1,"frame_seq":0,"blocks":[]}"#.to_owned())
}

/// Projects unified diff text into a serialized `bistre_protocol::DiffDisplayFrame` JSON payload.
#[must_use]
pub fn project_diff_frame_json(diff_text: &str) -> String {
    let frame = bistre_protocol::project_diff_frame(diff_text);
    serde_json::to_string(&frame).unwrap_or_else(|_| {
        r#"{"schema_version":1,"added":0,"removed":0,"lines":[],"split_rows":[]}"#.to_owned()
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

/// Pushes a UTF-8 delta chunk into a streaming projector and returns a serialized
/// `bistre_protocol::DisplayFrameDelta` JSON payload.
#[must_use]
pub fn stream_projector_push_json(handle: u64, delta: &str) -> String {
    let mut reg = STREAM_REGISTRY.lock();
    let projector = reg.handles.entry(handle).or_default();
    let frame_delta = projector.push_delta(delta);
    serde_json::to_string(&frame_delta)
        .unwrap_or_else(|_| r#"{"schema_version":1,"frame_seq":0,"ops":[]}"#.to_owned())
}

/// Resets an existing streaming projector handle for a new message.
pub fn stream_projector_reset(handle: u64) {
    if let Some(projector) = STREAM_REGISTRY.lock().handles.get_mut(&handle) {
        projector.reset();
    }
}

/// Destroys a streaming projector handle and releases its buffer.
pub fn stream_projector_destroy(handle: u64) {
    STREAM_REGISTRY.lock().handles.remove(&handle);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn display_frame_diff_json_roundtrip() {
        let md_json = project_display_frame_json("# Hi\n\n> [!TIP]\n> Body", false);
        assert!(md_json.contains(r#""kind":"heading""#));
        assert!(md_json.contains(r#""callout":"tip""#));

        let diff_json = project_diff_frame_json("@@ -1,1 +1,2 @@\n-a\n+b\n+c");
        assert!(diff_json.contains(r#""added":2"#));
        assert!(diff_json.contains(r#""removed":1"#));
        assert!(diff_json.contains(r#""line_range":"L1-2""#));

        assert_eq!(project_markdown_plain_text("**bold** `code`"), "bold code");
    }

    #[test]
    fn stream_projector_handle_lifecycle() {
        let handle = stream_projector_create();
        assert!(handle > 0);
        let d1 = stream_projector_push_json(handle, "Hello\n\n");
        assert!(d1.contains(r#""op":"append""#));
        assert!(d1.contains(r#""committed_count":1"#));

        stream_projector_reset(handle);
        let d2 = stream_projector_push_json(handle, "Fresh");
        assert!(d2.contains(r#""frame_seq":1"#));

        stream_projector_destroy(handle);
    }
}
