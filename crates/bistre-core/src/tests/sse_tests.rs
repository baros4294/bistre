//! Unit tests for `providers::sse` (split out to keep `sse.rs` <= 450 SLOC).

use std::borrow::Cow;

use super::*;

fn frames(chunks: &[&[u8]]) -> Vec<String> {
    let mut framer = SseFramer::new();
    let mut out = Vec::new();
    for c in chunks {
        out.extend(framer.push_bytes(c).unwrap_or_default());
    }
    out.extend(framer.finish());
    out
}

/// A long line arriving in many chunks is scanned once, not once per chunk (a quadratic
/// rescan made a 64 MiB line take minutes). 16 MiB in 16 KiB chunks must take well under
/// two seconds even in a debug build.
#[test]
fn a_long_line_in_many_chunks_is_scanned_in_linear_time() -> BistreResult<()> {
    let mut framer = SseFramer::new();
    framer.push_bytes(b"data: ")?;
    let chunk = vec![b'a'; 16 * 1024];
    for _ in 0..1024 {
        framer.push_bytes(&chunk)?;
        // The next search starts after every byte already searched, so each byte is
        // scanned once and the whole line costs time linear in its length.
        assert_eq!(framer.scanned, framer.pending.len());
    }
    let got = framer.push_bytes(b"\n\n")?;
    assert_eq!(got.len(), 1);
    assert_eq!(got.first().map(String::len), Some(16 * 1024 * 1024));
    Ok(())
}

#[test]
fn single_line_json_dispatches_without_blank_separator() {
    let mut framer = SseFramer::new();
    // Single `data:` line waits for event boundary so trailing `event:`/`id:` fields are not dropped.
    let first = framer.push_bytes(b"data: {\"a\":1}\n").unwrap_or_default();
    assert_eq!(first, Vec::<String>::new());
    // When a proxy coalesces the next single-line JSON `data:` without a blank line, the first
    // frame dispatches immediately without stalling.
    let second = framer
        .push_bytes(b"data: [1,{\"b\":2}]\n")
        .unwrap_or_default();
    assert_eq!(second, vec!["{\"a\":1}".to_owned()]);
    assert_eq!(framer.finish(), vec!["[1,{\"b\":2}]".to_owned()]);
}

#[test]
fn unbalanced_multiline_json_with_outer_braces_buffers_until_blank_line() {
    let mut framer = SseFramer::new();
    // Line 1 starts with `{` and ends with `}`, but nesting depth is still 1.
    let first = framer
        .push_bytes(b"data: {\"nested\":{\"k\":1}\n")
        .unwrap_or_default();
    assert_eq!(first, Vec::<String>::new());
    let second = framer
        .push_bytes(b"data: ,\"tail\":2}\n\n")
        .unwrap_or_default();
    assert_eq!(
        second,
        vec!["{\"nested\":{\"k\":1}\n,\"tail\":2}".to_owned()]
    );
}

#[test]
fn escaped_quotes_and_braces_in_strings_dispatch_on_next_data_line() {
    let mut framer = SseFramer::new();
    let payload = r#"{"t":"quote \" and brace } and slash \\","ok":true}"#;
    let line = format!("data: {payload}\n");
    let buffered = framer.push_bytes(line.as_bytes()).unwrap_or_default();
    assert_eq!(buffered, Vec::<String>::new());
    // Next `data:` line flushes the balanced JSON frame; unterminated string stays buffered.
    let partial = framer
        .push_bytes(b"data: {\"t\":\"unterminated}\n")
        .unwrap_or_default();
    assert_eq!(partial, vec![payload.to_owned()]);
    let rest = framer
        .push_bytes(b"data: still_str\"}\n\n")
        .unwrap_or_default();
    assert_eq!(
        rest,
        vec!["{\"t\":\"unterminated}\nstill_str\"}".to_owned()]
    );
}

#[test]
fn multi_line_frames_wait_for_blank_line_and_bom_is_stripped_once() {
    let got = frames(&[
        b"\xEF\xBB\xBFdata: {\"a\":\n",
        b"data: 1}\n\n",
        b"data: [DONE]\n\n",
    ]);
    assert_eq!(got, vec!["{\"a\":\n1}".to_owned(), "[DONE]".to_owned()]);
}

#[test]
fn split_crlf_and_split_utf8_never_corrupt_frames() {
    let got = frames(&[
        b"data: {\"t\":\"\xE1",
        b"\xBA\xA1\"}\r",
        b"\n\r\n",
        b": ping\r\n",
    ]);
    assert_eq!(got, vec!["{\"t\":\"\u{1EA1}\"}".to_owned()]);
}

#[test]
fn plain_json_body_fallback_when_stream_is_ignored() {
    let got = frames(&[b"{\"choices\":[{\"message\":", b"{\"content\":\"hi\"}}]}\n"]);
    assert_eq!(got.len(), 1);
    assert!(got.first().is_some_and(|s| s.contains("\"hi\"")));
}

#[test]
fn buffer_cap_is_enforced() {
    let mut framer = SseFramer::new();
    let big = vec![b'x'; MAX_SSE_BUFFER_BYTES + 1];
    assert!(framer.push_bytes(&big).is_err());
}

#[test]
fn typed_sse_frames_preserve_event_id_and_ignore_non_json_eof() -> BistreResult<()> {
    let mut framer = SseFramer::new();
    let emitted = framer.push_frames(
        b"event: error\nid: evt-1\ndata: {\"ok\":false}\n\n\
          event: error\nevent:   \nid:   \ndata: {\"ok\":true}\n\n\
          id: bad\0id\ndata: {\"n\":3}\n\n",
    )?;
    assert_eq!(emitted.len(), 3);
    assert_eq!(
        emitted.first().and_then(|f| f.event.as_deref()),
        Some("error")
    );
    assert_eq!(emitted.first().and_then(|f| f.id.as_deref()), Some("evt-1"));
    assert_eq!(emitted.get(1).and_then(|f| f.event.as_deref()), None);
    assert_eq!(emitted.get(1).and_then(|f| f.id.as_deref()), None);
    assert_eq!(emitted.get(2).and_then(|f| f.id.as_deref()), None);

    let mut plain = SseFramer::new();
    assert_eq!(plain.push_frames(b"not json\n")?, Vec::<SseFrame>::new());
    assert_eq!(plain.finish_frames(), Vec::<SseFrame>::new());

    let mut comment = SseFramer::new();
    assert_eq!(
        comment.push_frames(b": keepalive\n")?,
        Vec::<SseFrame>::new()
    );
    assert!(comment.saw_sse_field);
    assert_eq!(comment.plain_body, "");

    let mut retry = SseFramer::new();
    assert_eq!(retry.push_frames(b"retry: 1000\n")?, Vec::<SseFrame>::new());
    assert!(retry.saw_sse_field);
    assert_eq!(retry.plain_body, "");
    Ok(())
}

#[test]
fn streaming_text_buffer_holds_back_split_crlf() {
    let mut buf = StreamingTextBuffer::new();
    let plain = buf.push("plain lf\nline");
    assert!(matches!(plain, Cow::Borrowed("plain lf\nline")));

    let mut text = String::new();
    for d in ["line one\r", "\nline two\r", "line three\r"] {
        let chunk = buf.push(d);
        assert!(matches!(chunk, Cow::Owned(_)));
        text.push_str(&chunk);
    }
    text.push_str(&buf.finish());
    assert_eq!(text, "line one\nline two\nline three\n");
}

#[test]
fn id_field_validates_event_id_bounds() -> BistreResult<()> {
    let mut framer = SseFramer::new();
    assert_eq!(framer.last_event_id(), None);
    framer.push_bytes(b"id: evt-1\n")?;
    assert_eq!(framer.last_event_id(), Some("evt-1"));
    framer.push_bytes(b"id: bad\0id\n")?;
    assert_eq!(framer.last_event_id(), Some("evt-1"));
    let oversized = format!("id: {}\n", "x".repeat(4097));
    framer.push_bytes(oversized.as_bytes())?;
    assert_eq!(framer.last_event_id(), Some("evt-1"));
    let max_valid = "y".repeat(4096);
    let at_cap = format!("id: {max_valid}\n");
    framer.push_bytes(at_cap.as_bytes())?;
    assert_eq!(framer.last_event_id(), Some(max_valid.as_str()));
    assert_eq!(framer.finish(), Vec::<String>::new());
    Ok(())
}

#[test]
fn sse_control_lines_set_sse_flag() -> BistreResult<()> {
    for sample in [
        b": keepalive\n".as_slice(),
        b"event: ping\n",
        b"retry: 3000\n",
    ] {
        let mut framer = SseFramer::new();
        assert_eq!(framer.push_bytes(sample)?, Vec::<String>::new());
        assert!(framer.saw_sse_field);
        assert_eq!(framer.plain_body, "");
        assert_eq!(framer.finish(), Vec::<String>::new());
    }
    Ok(())
}

fn collect_typed_frames(chunks: &[&[u8]]) -> BistreResult<(Vec<SseFrame>, Option<String>)> {
    let mut framer = SseFramer::new();
    let mut out = Vec::new();
    for chunk in chunks {
        out.extend(framer.push_frames(chunk)?);
    }
    out.extend(framer.finish_frames());
    Ok((out, framer.last_event_id().map(str::to_owned)))
}

fn assert_all_chunk_splits(stream: &[u8], expected: &[SseFrame]) -> BistreResult<()> {
    let (whole, _) = collect_typed_frames(&[stream])?;
    assert_eq!(whole, expected);
    for size in [1_usize, 2, 3, 5, 7, 13] {
        let chunks: Vec<&[u8]> = stream.chunks(size).collect();
        let (got, _) = collect_typed_frames(&chunks)?;
        assert_eq!(got, expected, "chunk_size={size}");
    }
    for cut in 1..stream.len() {
        let (left, right) = stream.split_at(cut);
        let (got, _) = collect_typed_frames(&[left, right])?;
        assert_eq!(got, expected, "split_at={cut}");
    }
    Ok(())
}

#[test]
fn data_before_event_attaches_without_leaking_across_all_chunk_splits() -> BistreResult<()> {
    let stream = concat!(
        "data: {\"ok\":false}\n",
        "event: error\n",
        "\n",
        "data: {\"ok\":true}\n",
        "\n",
    )
    .as_bytes();
    let expected = [
        SseFrame {
            event: Some("error".to_owned()),
            id: None,
            data: "{\"ok\":false}".to_owned(),
        },
        SseFrame {
            event: None,
            id: None,
            data: "{\"ok\":true}".to_owned(),
        },
    ];
    assert_all_chunk_splits(stream, &expected)
}

#[test]
fn data_before_id_attaches_and_tracks_last_event_id_across_all_chunk_splits() -> BistreResult<()> {
    let stream = concat!(
        "data: {\"n\":1}\n",
        "id: evt-42\n",
        "event: delta\n",
        "\n",
        "data: {\"n\":2}\n",
        "\n",
    )
    .as_bytes();
    let expected = [
        SseFrame {
            event: Some("delta".to_owned()),
            id: Some("evt-42".to_owned()),
            data: "{\"n\":1}".to_owned(),
        },
        SseFrame {
            event: None,
            id: None,
            data: "{\"n\":2}".to_owned(),
        },
    ];
    assert_all_chunk_splits(stream, &expected)?;
    let (_, last_id) = collect_typed_frames(&[stream])?;
    assert_eq!(last_id.as_deref(), Some("evt-42"));
    Ok(())
}

#[test]
fn multiline_data_and_proxy_coalesced_json_across_all_chunk_splits() -> BistreResult<()> {
    let multiline = concat!(
        "data: {\"a\":\n",
        "data: 1}\n",
        "event: chunk\n",
        "id: m-1\n",
        "\n",
        "data: plain-1\n",
        "data: plain-2\n",
        "\n",
    )
    .as_bytes();
    let expected_multi = [
        SseFrame {
            event: Some("chunk".to_owned()),
            id: Some("m-1".to_owned()),
            data: "{\"a\":\n1}".to_owned(),
        },
        SseFrame {
            event: None,
            id: None,
            data: "plain-1\nplain-2".to_owned(),
        },
    ];
    assert_all_chunk_splits(multiline, &expected_multi)?;

    let coalesced = concat!(
        "event: first\n",
        "data: {\"a\":1}\n",
        "data: {\"b\":2}\n",
        "id: second-id\n",
        "data: [DONE]\n",
    )
    .as_bytes();
    let expected_coalesced = [
        SseFrame {
            event: Some("first".to_owned()),
            id: None,
            data: "{\"a\":1}".to_owned(),
        },
        SseFrame {
            event: None,
            id: Some("second-id".to_owned()),
            data: "{\"b\":2}".to_owned(),
        },
        SseFrame {
            event: None,
            id: None,
            data: "[DONE]".to_owned(),
        },
    ];
    assert_all_chunk_splits(coalesced, &expected_coalesced)
}

#[test]
fn split_utf8_and_crlf_boundaries_preserve_frames_across_all_chunk_splits() -> BistreResult<()> {
    let stream = concat!(
        "\u{FEFF}: keepalive\r\n",
        "data: {\"t\":\"\u{1EA1}\u{1F680}\"}\r\n",
        "event: msg\r\n",
        "id: crlf-1\r\n",
        "\r\n",
        "retry: 1500\r",
        "data: {\"t\":\"lone-cr\"}\r",
        "\r",
    )
    .as_bytes();
    let expected = [
        SseFrame {
            event: Some("msg".to_owned()),
            id: Some("crlf-1".to_owned()),
            data: "{\"t\":\"\u{1EA1}\u{1F680}\"}".to_owned(),
        },
        SseFrame {
            event: None,
            id: None,
            data: "{\"t\":\"lone-cr\"}".to_owned(),
        },
    ];
    assert_all_chunk_splits(stream, &expected)
}

proptest::proptest! {
    /// However the network splits the bytes, the framer yields the same events.
    #[test]
    fn chunk_boundaries_never_change_the_events(
        events in proptest::collection::vec("[a-z0-9 ]{0,24}", 1..8),
        cuts in proptest::collection::vec(0_usize..400, 0..12),
    ) {
        let stream = events
            .iter()
            .map(|e| format!("data: {{\"t\":\"{e}\"}}\n\n"))
            .collect::<Vec<_>>()
            .concat();
        let bytes = stream.as_bytes();
        let whole = frames(&[bytes]);
        let mut points: Vec<usize> = cuts.into_iter().map(|c| c % (bytes.len() + 1)).collect();
        points.sort_unstable();
        points.dedup();
        let mut pieces: Vec<&[u8]> = Vec::new();
        let mut start = 0;
        for p in points {
            if let Some(slice) = bytes.get(start..p) {
                pieces.push(slice);
            }
            start = p;
        }
        if let Some(tail) = bytes.get(start..) {
            pieces.push(tail);
        }
        proptest::prop_assert_eq!(frames(&pieces), whole.clone());
        proptest::prop_assert_eq!(whole.len(), events.len());
    }
}

#[test]
fn split_bom_and_incomplete_utf8_at_eof_flush_cleanly_and_idempotently() -> BistreResult<()> {
    let mut framer = SseFramer::new();
    assert_eq!(framer.push_frames(&[0xEF, 0xBB])?, Vec::<SseFrame>::new());
    assert_eq!(
        framer.push_frames(b"\xBFdata: hi\xE1\xBA")?,
        Vec::<SseFrame>::new()
    );
    let flushed = framer.finish_frames();
    assert_eq!(flushed.len(), 1);
    assert_eq!(flushed.first().map(|f| f.data.as_str()), Some("hi\u{FFFD}"));
    assert_eq!(framer.finish_frames(), Vec::<SseFrame>::new());
    Ok(())
}

#[test]
fn line_and_event_caps_and_oversized_event_names_are_enforced() -> BistreResult<()> {
    let mut line_framer = SseFramer::with_limits(SseLimits {
        buffer: 1024,
        line: 32,
        event: 1024,
    });
    let line_err = line_framer.push_frames(b"data: 0123456789012345678901234567890123\n");
    assert_eq!(
        line_err.err().and_then(|e| e.detail_code),
        Some("sse_line_cap".to_owned())
    );

    let mut event_framer = SseFramer::with_limits(SseLimits {
        buffer: 1024,
        line: 128,
        event: 20,
    });
    let event_err = event_framer.push_frames(b"data: 123456789012\ndata: 123456789012\n");
    assert_eq!(
        event_err.err().and_then(|e| e.detail_code),
        Some("sse_event_cap".to_owned())
    );

    let mut oversized_name = SseFramer::new();
    let long_event = format!("event: {}\ndata: ok\n\n", "e".repeat(4097));
    let out = oversized_name.push_frames(long_event.as_bytes())?;
    assert_eq!(out.len(), 1);
    assert_eq!(out.first().and_then(|f| f.event.as_deref()), None);
    assert_eq!(out.first().map(|f| f.data.as_str()), Some("ok"));
    Ok(())
}

#[test]
fn trailing_cr_and_unterminated_coalesced_events_flush_at_eof() -> BistreResult<()> {
    let mut framer = SseFramer::new();
    let first = framer.push_frames(b"data: {\"a\":1}\rdata: {\"b\":2}\r")?;
    assert_eq!(first, Vec::<SseFrame>::new());
    let eof = framer.finish_frames();
    let payloads: Vec<&str> = eof.iter().map(|f| f.data.as_str()).collect();
    assert_eq!(payloads, vec!["{\"a\":1}", "{\"b\":2}"]);
    assert_eq!(framer.finish_frames(), Vec::<SseFrame>::new());
    Ok(())
}

#[test]
fn sse_framer_shrinks_scratch_after_large_frame_and_releases_on_finish() -> BistreResult<()> {
    let mut framer = SseFramer::new();
    let payload = "x".repeat(256 * 1024);
    let large_frame = format!("data: {{\"blob\":\"{payload}\"}}\n\n");
    let emitted = framer.push_frames(large_frame.as_bytes())?;
    assert_eq!(emitted.len(), 1);
    assert!(
        framer.retained_scratch_capacity() <= 64 * 1024,
        "scratch buffers should shrink after draining a large frame, got {} bytes",
        framer.retained_scratch_capacity()
    );
    // Split-chunk large line exercises pending buffer growth and subsequent shrink.
    let (left, right) = large_frame.as_bytes().split_at(large_frame.len() / 2);
    let mut split_frames = Vec::new();
    framer.push_frames_with(left, |ev, id, data| {
        split_frames.push(SseFrame {
            event: ev.map(str::to_owned),
            id: id.map(str::to_owned),
            data: data.to_owned(),
        });
    })?;
    framer.push_frames_with(right, |ev, id, data| {
        split_frames.push(SseFrame {
            event: ev.map(str::to_owned),
            id: id.map(str::to_owned),
            data: data.to_owned(),
        });
    })?;
    assert_eq!(split_frames, emitted);
    assert!(
        framer.retained_scratch_capacity() <= 64 * 1024,
        "pending buffer should shrink after draining a split large frame, got {} bytes",
        framer.retained_scratch_capacity()
    );
    assert_eq!(framer.finish_frames(), Vec::<SseFrame>::new());
    assert_eq!(
        framer.retained_scratch_capacity(),
        0,
        "finish_frames must release all scratch buffers"
    );
    Ok(())
}

#[test]
fn push_frames_with_matches_push_frames_across_multiline_and_utf8_splits() -> BistreResult<()> {
    let stream = concat!(
        "\u{FEFF}event: message\n",
        "id: ev-1\n",
        "data: {\"a\":\"\u{1EA1}\"\n",
        "data: ,\"b\":2}\n\n",
        "data: {\"c\":3}\r\n",
        "data: {\"d\":4}\r\n\r\n",
    )
    .as_bytes();
    let expected = collect_typed_frames(&[stream])?.0;
    for chunk_size in [1_usize, 3, 7, 19, stream.len()] {
        let mut framer = SseFramer::new();
        let mut got = Vec::new();
        for chunk in stream.chunks(chunk_size) {
            framer.push_frames_with(chunk, |ev, id, data| {
                got.push(SseFrame {
                    event: ev.map(str::to_owned),
                    id: id.map(str::to_owned),
                    data: data.to_owned(),
                });
            })?;
        }
        framer.finish_frames_with(|ev, id, data| {
            got.push(SseFrame {
                event: ev.map(str::to_owned),
                id: id.map(str::to_owned),
                data: data.to_owned(),
            });
        });
        assert_eq!(got, expected, "chunk_size={chunk_size}");
        assert_eq!(framer.retained_scratch_capacity(), 0);
    }
    Ok(())
}
