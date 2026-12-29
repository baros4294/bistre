//! Dual-stream bounded UTF-8 and JSON writer for DAG branch fold summaries.

use crate::NodeRole;

use super::super::super::encoding::{is_clean_json_ascii, push_json_str_content};
use super::super::super::graph::SummaryLine32;
use super::{
    MAX_SUMMARY_PREALLOC, role_line_json_prefix, role_line_prefix, trim_ascii_fast,
    trim_start_ascii_fast,
};

pub(super) struct BoundedSummaryWriter<'j> {
    buf: Vec<u8>,
    json_buf: Option<&'j mut Vec<u8>>,
    json_summary_start: usize,
    max_chars: usize,
    chars_written: usize,
    truncated: bool,
}

impl<'j> BoundedSummaryWriter<'j> {
    pub(super) fn new(
        max_chars: usize,
        estimated_bytes: usize,
        json_buf: Option<&'j mut Vec<u8>>,
    ) -> Self {
        let base_cap = max_chars.min(estimated_bytes).min(MAX_SUMMARY_PREALLOC);
        let initial_cap = if json_buf.is_some() {
            base_cap.saturating_add(48)
        } else {
            base_cap
        };
        let json_summary_start = json_buf.as_ref().map_or(0, |b| b.len());
        Self {
            buf: Vec::with_capacity(initial_cap),
            json_buf,
            json_summary_start,
            max_chars,
            chars_written: 0,
            truncated: false,
        }
    }

    pub(super) fn is_full(&self) -> bool {
        self.truncated
    }

    #[inline]
    pub(super) fn push_ascii(&mut self, s: &str) {
        if self.truncated || s.is_empty() {
            return;
        }
        let rem = self.max_chars.saturating_sub(self.chars_written);
        let written = if s.len() <= rem {
            self.buf.extend_from_slice(s.as_bytes());
            self.chars_written = self.chars_written.saturating_add(s.len());
            s
        } else {
            self.truncated = true;
            if let Some(prefix) = s.get(..rem) {
                self.buf.extend_from_slice(prefix.as_bytes());
                self.chars_written = self.max_chars;
                prefix
            } else {
                ""
            }
        };
        if let Some(jb) = self.json_buf.as_deref_mut()
            && !written.is_empty()
        {
            push_json_str_content(jb, written);
        }
    }

    #[inline]
    pub(super) fn push_clean_literal(&mut self, s: &str) {
        if self.truncated || s.is_empty() {
            return;
        }
        let rem = self.max_chars.saturating_sub(self.chars_written);
        let written = if s.len() <= rem {
            self.buf.extend_from_slice(s.as_bytes());
            self.chars_written = self.chars_written.saturating_add(s.len());
            s
        } else {
            self.truncated = true;
            if let Some(prefix) = s.get(..rem) {
                self.buf.extend_from_slice(prefix.as_bytes());
                self.chars_written = self.max_chars;
                prefix
            } else {
                ""
            }
        };
        if let Some(jb) = self.json_buf.as_deref_mut()
            && !written.is_empty()
        {
            jb.extend_from_slice(written.as_bytes());
        }
    }

    #[inline]
    pub(super) fn push_newline_clean_literal(&mut self, s: &str, json_bytes: &[u8]) {
        let rem = self.max_chars.saturating_sub(self.chars_written);
        if !self.truncated && s.len() <= rem {
            self.buf.extend_from_slice(s.as_bytes());
            self.chars_written = self.chars_written.saturating_add(s.len());
            if let Some(jb) = self.json_buf.as_deref_mut() {
                jb.extend_from_slice(json_bytes);
            }
        } else {
            self.push_ascii(s);
        }
    }

    pub(super) fn push_str(&mut self, s: &str) {
        if self.truncated || s.is_empty() {
            return;
        }
        if s.is_ascii() {
            self.push_ascii(s);
            return;
        }
        let start_len = self.buf.len();
        let mut utf8_tmp = [0_u8; 4];
        for ch in s.chars() {
            if self.chars_written >= self.max_chars {
                self.truncated = true;
                break;
            }
            let encoded = ch.encode_utf8(&mut utf8_tmp);
            self.buf.extend_from_slice(encoded.as_bytes());
            self.chars_written = self.chars_written.saturating_add(1);
        }
        if let Some(jb) = self.json_buf.as_deref_mut()
            && let Some(added_bytes) = self.buf.get(start_len..)
            && !added_bytes.is_empty()
            && let Ok(added) = core::str::from_utf8(added_bytes)
        {
            push_json_str_content(jb, added);
        }
    }

    pub(super) fn push_u32(&mut self, mut n: u32) {
        let mut digits = [0_u8; 10];
        let mut pos = digits.len();
        loop {
            pos -= 1;
            if let Some(slot) = digits.get_mut(pos) {
                *slot = b'0' + u8::try_from(n % 10).unwrap_or(0);
            }
            n /= 10;
            if n == 0 {
                break;
            }
        }
        if let Some(slice) = digits.get(pos..)
            && let Ok(s) = core::str::from_utf8(slice)
        {
            self.push_clean_literal(s);
        }
    }

    pub(super) fn push_truncated_trimmed(&mut self, text: &str, max_item_chars: usize) {
        let trimmed = trim_ascii_fast(text);
        if trimmed.len() <= max_item_chars {
            self.push_str(trimmed);
            return;
        }
        if let Some(prefix_bytes) = trimmed.as_bytes().get(..max_item_chars)
            && prefix_bytes.is_ascii()
        {
            if max_item_chars <= 3 {
                if let Some(prefix) = trimmed.get(..max_item_chars) {
                    self.push_ascii(prefix);
                }
            } else if let Some(prefix) = trimmed.get(..max_item_chars - 3) {
                self.push_ascii(prefix);
                self.push_clean_literal("...");
            }
            return;
        }
        if let Some((cut_byte, _)) = trimmed.char_indices().nth(max_item_chars) {
            if max_item_chars <= 3 {
                if let Some(prefix) = trimmed.get(..cut_byte) {
                    self.push_str(prefix);
                }
            } else if let Some((ellip_byte, _)) = trimmed.char_indices().nth(max_item_chars - 3)
                && let Some(prefix) = trimmed.get(..ellip_byte)
            {
                self.push_str(prefix);
                self.push_clean_literal("...");
            }
        } else {
            self.push_str(trimmed);
        }
    }

    #[inline]
    pub(super) fn push_preformatted_json_line(&mut self, json_line: &[u8]) {
        let Some(summary_tail) = json_line.get(2..) else {
            return;
        };
        let char_len = summary_tail.len().saturating_add(1);
        let rem = self.max_chars.saturating_sub(self.chars_written);
        if char_len <= rem {
            self.buf.push(b'\n');
            self.buf.extend_from_slice(summary_tail);
            self.chars_written = self.chars_written.saturating_add(char_len);
            if let Some(jb) = self.json_buf.as_deref_mut() {
                jb.extend_from_slice(json_line);
            }
            return;
        }
        self.truncated = true;
        if rem == 0 {
            return;
        }
        self.buf.push(b'\n');
        let tail_take = rem - 1;
        if let Some(prefix) = summary_tail.get(..tail_take) {
            self.buf.extend_from_slice(prefix);
            if let Some(jb) = self.json_buf.as_deref_mut() {
                jb.extend_from_slice(br"\n");
                jb.extend_from_slice(prefix);
            }
        }
        self.chars_written = self.max_chars;
    }

    /// Streams consecutive preformatted `SummaryLine32` entries using fixed-size 47-byte copies
    /// into pre-sized byte slices (avoiding per-line dynamic `memcpy` calls), returning the
    /// number of slots consumed from `slots`.
    pub(super) fn push_preformatted_batch(
        &mut self,
        slots: &[u32],
        summary_lines: &[SummaryLine32],
    ) -> usize {
        let Some(jb) = self.json_buf.as_deref_mut() else {
            return 0;
        };
        let rem_chars = self.max_chars.saturating_sub(self.chars_written);
        if rem_chars == 0 {
            self.truncated = true;
            return slots.len();
        }
        let mut spos = self.buf.len();
        let mut jpos = jb.len();
        let sum_target = spos.saturating_add(rem_chars).saturating_add(48);
        let json_extra = rem_chars.saturating_add(rem_chars / 32).saturating_add(64);
        let json_target = jpos.saturating_add(json_extra);
        self.buf.resize(sum_target, 0);
        jb.resize(json_target, 0);

        let sum_slice = self.buf.as_mut_slice();
        let json_slice = jb.as_mut_slice();
        let mut consumed = 0_usize;

        for &slot in slots {
            let Some((json_len, raw)) = summary_lines
                .get(slot as usize)
                .and_then(SummaryLine32::raw_parts)
            else {
                break;
            };
            let char_len = json_len - 1;
            let rem = self.max_chars.saturating_sub(self.chars_written);
            if char_len > rem {
                self.truncated = true;
                if rem > 0 {
                    if let Some(slot_byte) = sum_slice.get_mut(spos) {
                        *slot_byte = b'\n';
                    }
                    spos += 1;
                    let tail_take = rem - 1;
                    if let Some(prefix) = raw.get(2..2 + tail_take) {
                        if let Some(dst) = sum_slice.get_mut(spos..spos + tail_take) {
                            dst.copy_from_slice(prefix);
                            spos += tail_take;
                        }
                        if let Some(dst) = json_slice.get_mut(jpos..jpos + 2) {
                            dst.copy_from_slice(br"\n");
                            jpos += 2;
                        }
                        if let Some(dst) = json_slice.get_mut(jpos..jpos + tail_take) {
                            dst.copy_from_slice(prefix);
                            jpos += tail_take;
                        }
                    }
                    self.chars_written = self.max_chars;
                }
                consumed += 1;
                break;
            }
            let [_, _, ref tail @ ..] = *raw;
            let Some([first, rest @ ..]) = sum_slice.get_mut(spos..spos + 46) else {
                break;
            };
            let Some(dst_json) = json_slice.get_mut(jpos..jpos + 47) else {
                break;
            };
            *first = b'\n';
            rest.copy_from_slice(tail);
            dst_json.copy_from_slice(raw);
            spos += char_len;
            jpos += json_len;
            self.chars_written = self.chars_written.saturating_add(char_len);
            consumed += 1;
        }

        self.buf.truncate(spos);
        jb.truncate(jpos);
        consumed
    }

    #[inline]
    pub(super) fn push_message_line(
        &mut self,
        role: NodeRole,
        content: &str,
        max_item_chars: usize,
    ) {
        let prefix = role_line_prefix(role);
        let rem = self.max_chars.saturating_sub(self.chars_written);
        let start_trimmed = trim_start_ascii_fast(content);
        if max_item_chars > 3 && start_trimmed.len() > max_item_chars {
            let line_len = prefix.len().saturating_add(max_item_chars);
            let sb = start_trimmed.as_bytes();
            if line_len <= rem
                && (sb
                    .get(max_item_chars)
                    .is_some_and(|&b| b > 0x20 && b < 0x80)
                    || sb.last().is_some_and(|&b| b > 0x20 && b < 0x80))
                && let Some(prefix_bytes) = sb.get(..max_item_chars)
                && is_clean_json_ascii(prefix_bytes)
                && let Some(body) = start_trimmed.get(..max_item_chars - 3)
            {
                self.buf.extend_from_slice(prefix.as_bytes());
                self.buf.extend_from_slice(body.as_bytes());
                self.buf.extend_from_slice(b"...");
                self.chars_written = self.chars_written.saturating_add(line_len);
                if let Some(jb) = self.json_buf.as_deref_mut() {
                    jb.extend_from_slice(role_line_json_prefix(role));
                    jb.extend_from_slice(body.as_bytes());
                    jb.extend_from_slice(b"...");
                }
                return;
            }
        }
        let trimmed = trim_ascii_fast(start_trimmed);
        if trimmed.len() <= max_item_chars {
            let line_len = prefix.len().saturating_add(trimmed.len());
            if line_len <= rem && is_clean_json_ascii(trimmed.as_bytes()) {
                self.buf.extend_from_slice(prefix.as_bytes());
                self.buf.extend_from_slice(trimmed.as_bytes());
                self.chars_written = self.chars_written.saturating_add(line_len);
                if let Some(jb) = self.json_buf.as_deref_mut() {
                    jb.extend_from_slice(role_line_json_prefix(role));
                    jb.extend_from_slice(trimmed.as_bytes());
                }
                return;
            }
        }
        self.push_ascii(prefix);
        self.push_truncated_trimmed(trimmed, max_item_chars);
    }

    pub(super) fn finish(mut self) -> String {
        if self.truncated && self.max_chars > 3 {
            let tail_is_clean = self
                .buf
                .len()
                .checked_sub(3)
                .and_then(|start| self.buf.get(start..))
                .is_some_and(is_clean_json_ascii);
            if tail_is_clean
                && let Some(start) = self.buf.len().checked_sub(3)
                && let Some(tail) = self.buf.get_mut(start..)
            {
                tail.copy_from_slice(b"...");
                if let Some(jb) = self.json_buf.as_deref_mut()
                    && let Some(jstart) = jb.len().checked_sub(3)
                    && jstart >= self.json_summary_start
                    && let Some(jtail) = jb.get_mut(jstart..)
                {
                    jtail.copy_from_slice(b"...");
                }
                return match String::from_utf8(self.buf) {
                    Ok(s) => s,
                    Err(err) => String::from_utf8_lossy(err.as_bytes()).into_owned(),
                };
            }
        }
        let mut out = match String::from_utf8(self.buf) {
            Ok(s) => s,
            Err(err) => String::from_utf8_lossy(err.as_bytes()).into_owned(),
        };
        if self.truncated {
            if self.max_chars > 3 {
                for _ in 0..3 {
                    out.pop();
                }
                out.push_str("...");
                if let Some(jb) = self.json_buf.as_deref_mut() {
                    jb.truncate(self.json_summary_start);
                    push_json_str_content(jb, &out);
                }
            }
        } else {
            let trimmed_len = out.trim_end().len();
            if trimmed_len != out.len() {
                out.truncate(trimmed_len);
                if let Some(jb) = self.json_buf.as_deref_mut() {
                    jb.truncate(self.json_summary_start);
                    push_json_str_content(jb, &out);
                }
            }
        }
        out
    }
}
