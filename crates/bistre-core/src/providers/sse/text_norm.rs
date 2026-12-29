//! Incremental line-ending normalizer for streamed text deltas.

use std::borrow::Cow;

/// Normalizes streamed text deltas to `\n` line endings across chunk boundaries.
///
/// A delta ending in `\r` is held back until the next delta shows whether it was `\r\n`, so the
/// emitted text grows monotonically and never contains a stray `\r`.
#[derive(Debug, Default)]
pub(crate) struct StreamingTextBuffer {
    held_cr: bool,
}

impl StreamingTextBuffer {
    #[cfg(test)]
    pub(crate) fn new() -> Self {
        Self::default()
    }

    /// Returns the normalized text that is safe to emit now.
    pub(crate) fn push<'a>(&mut self, delta: &'a str) -> Cow<'a, str> {
        if !self.held_cr && !delta.as_bytes().contains(&b'\r') {
            return Cow::Borrowed(delta);
        }
        let mut out = String::with_capacity(delta.len() + 1);
        let mut chars = delta.chars().peekable();
        if self.held_cr {
            self.held_cr = false;
            out.push('\n');
            if chars.peek() == Some(&'\n') {
                chars.next();
            }
        }
        while let Some(c) = chars.next() {
            if c == '\r' {
                match chars.peek() {
                    Some('\n') => {
                        chars.next();
                        out.push('\n');
                    }
                    Some(_) => out.push('\n'),
                    None => self.held_cr = true,
                }
            } else {
                out.push(c);
            }
        }
        Cow::Owned(out)
    }

    /// Flushes a held `\r` at end of stream.
    pub(crate) fn finish(&mut self) -> String {
        if self.held_cr {
            self.held_cr = false;
            "\n".to_owned()
        } else {
            String::new()
        }
    }
}
