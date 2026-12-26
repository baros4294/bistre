//! Minimal stderr `tracing::Subscriber` for `bistre-daemon`.
//!
//! Replaces `tracing-subscriber` (`sharded-slab`, `thread_local`, `lazy_static`) with a direct
//! level-filtered stderr formatter honoring `RUST_LOG`.

use std::fmt::{Debug, Write as _};
use std::io::Write as _;
use std::sync::atomic::{AtomicU64, Ordering};

use tracing::field::{Field, Visit};
use tracing::metadata::LevelFilter;
use tracing::span::{Attributes, Id, Record};
use tracing::{Event, Metadata, Subscriber};

static NEXT_SPAN_ID: AtomicU64 = AtomicU64::new(1);

struct StderrSubscriber {
    max_level: LevelFilter,
}

struct LineVisitor<'a>(&'a mut String);

impl Visit for LineVisitor<'_> {
    fn record_debug(&mut self, field: &Field, value: &dyn Debug) {
        self.0.push(' ');
        if field.name() != "message" {
            self.0.push_str(field.name());
            self.0.push('=');
        }
        if write!(self.0, "{value:?}").is_err() {
            // `fmt::Write` for `String` is infallible.
        }
    }

    fn record_str(&mut self, field: &Field, value: &str) {
        self.0.push(' ');
        if field.name() != "message" {
            self.0.push_str(field.name());
            self.0.push('=');
        }
        self.0.push_str(value);
    }
}

impl Subscriber for StderrSubscriber {
    fn enabled(&self, metadata: &Metadata<'_>) -> bool {
        *metadata.level() <= self.max_level
    }

    fn new_span(&self, _span: &Attributes<'_>) -> Id {
        Id::from_u64(NEXT_SPAN_ID.fetch_add(1, Ordering::Relaxed))
    }

    fn record(&self, _span: &Id, _values: &Record<'_>) {}

    fn record_follows_from(&self, _span: &Id, _follows: &Id) {}

    fn event(&self, event: &Event<'_>) {
        if !self.enabled(event.metadata()) {
            return;
        }
        let mut line = String::with_capacity(96);
        line.push_str(event.metadata().level().as_str());
        event.record(&mut LineVisitor(&mut line));
        line.push('\n');
        let mut err = std::io::stderr().lock();
        if err.write_all(line.as_bytes()).is_err() {
            // Stderr closed on daemon detach; drop log line silently.
        }
    }

    fn enter(&self, _span: &Id) {}

    fn exit(&self, _span: &Id) {}
}

pub(crate) fn init_stderr_tracing(max_level: LevelFilter) {
    if tracing::subscriber::set_global_default(StderrSubscriber { max_level }).is_err() {
        // Subscriber already installed (for example in tests).
    }
}
