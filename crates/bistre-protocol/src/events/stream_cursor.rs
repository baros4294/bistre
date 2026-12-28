//! Helper methods for epoch-aware [`EventStreamCursor`] tracking, replay resets, and IPC params.

use crate::{
    BistreError, BistreResult, DaemonEventFrame, DiagnosticKey, EngineEvent, EventStreamCursor,
    IPC_PROTOCOL_VERSION,
};

impl DaemonEventFrame {
    /// Builds a protocol-versioned daemon event frame from an [`EventStreamCursor`].
    #[must_use]
    pub const fn from_cursor(state: EventStreamCursor, event: Option<EngineEvent>) -> Self {
        Self {
            protocol_version: IPC_PROTOCOL_VERSION,
            daemon_epoch: state.epoch,
            cursor: state.cursor,
            event,
        }
    }
}

impl EngineEvent {
    /// Events that may be persisted to `engine_events_log` via `emit_logged` or storage commits.
    /// All other variants are streamed-only and never advance the log cursor.
    #[must_use]
    pub const fn may_be_persisted(&self) -> bool {
        matches!(
            self,
            Self::RunStarted { .. }
                | Self::RunFinished { .. }
                | Self::RunStateChanged { .. }
                | Self::ToolApprovalRequested { .. }
                | Self::SteeringQueueChanged { .. }
                | Self::NodeCommitted { .. }
                | Self::DiagnosticRaised { .. }
                | Self::GoalUpdated { .. }
        )
    }
}

impl EventStreamCursor {
    /// Constructs a cursor paired with `epoch`.
    #[must_use]
    pub const fn new(epoch: u64, cursor: u64) -> Self {
        Self { epoch, cursor }
    }

    /// Combines a storage swap epoch (`self.epoch`) with the process `daemon_epoch`.
    #[must_use]
    pub const fn with_daemon_epoch(self, daemon_epoch: u64) -> Self {
        Self {
            epoch: daemon_epoch.saturating_add(self.epoch),
            cursor: self.cursor,
        }
    }

    /// Returns `true` when `self` belongs to a different epoch or lies ahead of `latest`.
    #[must_use]
    pub const fn needs_reset(self, latest: Self) -> bool {
        (self.epoch != 0 && self.epoch != latest.epoch) || latest.cursor < self.cursor
    }

    /// Computes the starting replay cursor bounded by `max_replay`, resetting on epoch change
    /// or cursor rollback (`latest.cursor < self.cursor`).
    #[must_use]
    pub const fn replay_start(self, latest: Self, max_replay: u64) -> u64 {
        let floor = latest.cursor.saturating_sub(max_replay);
        if self.needs_reset(latest) || self.cursor < floor {
            floor
        } else {
            self.cursor
        }
    }

    /// Computes the initial replay cursor state and optional skipped backlog count.
    #[must_use]
    pub const fn replay_plan(self, latest: Self, max_replay: u64) -> (Self, Option<u64>) {
        let start = self.replay_start(latest, max_replay);
        let skipped = if !self.needs_reset(latest) && start > self.cursor {
            Some(start - self.cursor)
        } else {
            None
        };
        (Self::new(latest.epoch, start), skipped)
    }

    /// Reconciles a live stream cursor against `latest`, resetting on epoch change or rollback.
    /// Returns `true` when no persisted rows exist after `self` and the live event can be sent
    /// directly without querying the event log.
    pub const fn reconcile_live(&mut self, latest: Self, max_replay: u64) -> bool {
        if self.needs_reset(latest) {
            *self = Self::new(latest.epoch, latest.cursor.saturating_sub(max_replay));
        }
        latest.cursor <= self.cursor
    }

    /// Updates a client-tracked cursor from an incoming frame, replacing it whenever
    /// `daemon_epoch` changes and advancing monotonically within the same epoch.
    pub const fn observe_frame(current: &mut Option<Self>, daemon_epoch: u64, cursor: u64) {
        *current = Some(match *current {
            Some(prev) if prev.epoch == daemon_epoch => Self::new(
                daemon_epoch,
                if cursor > prev.cursor {
                    cursor
                } else {
                    prev.cursor
                },
            ),
            _ => Self::new(daemon_epoch, cursor),
        });
    }

    /// Encodes an optional resume cursor for `subscribe_events` IPC params with index `0`
    /// holding the cursor `u64` and index `1` holding the daemon epoch.
    #[must_use]
    pub fn encode_subscribe_params(after: Option<Self>) -> Box<serde_json::value::RawValue> {
        let json = match after {
            Some(c) => format!("[{},{}]", c.cursor, c.epoch),
            None => "[null]".to_owned(),
        };
        serde_json::value::RawValue::from_string(json).unwrap_or_else(|_| Box::default())
    }

    /// Decodes `subscribe_events` IPC params accepting `[null]`, `[null, null]`, `[cursor]`,
    /// `[cursor, null]`, `[cursor, epoch]`, or `[EventStreamCursor]`.
    pub fn decode_subscribe_params(
        params: &serde_json::value::RawValue,
    ) -> BistreResult<Option<Self>> {
        let invalid = || BistreError::with_detail(DiagnosticKey::InvalidInput, "rpc_params");
        serde_json::from_str::<SubscribeParamsWire>(params.get())
            .map(|wire| wire.0)
            .map_err(|_| invalid())
    }
}

enum FirstSubscribeParam {
    Null,
    Cursor(u64),
    Object(EventStreamCursor),
}

impl<'de> serde::Deserialize<'de> for FirstSubscribeParam {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct FirstVisitor;

        impl<'de> serde::de::Visitor<'de> for FirstVisitor {
            type Value = FirstSubscribeParam;

            fn expecting(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
                f.write_str("null, a u64 cursor, or an EventStreamCursor object")
            }

            fn visit_unit<E: serde::de::Error>(self) -> Result<Self::Value, E> {
                Ok(FirstSubscribeParam::Null)
            }

            fn visit_none<E: serde::de::Error>(self) -> Result<Self::Value, E> {
                Ok(FirstSubscribeParam::Null)
            }

            fn visit_u64<E: serde::de::Error>(self, v: u64) -> Result<Self::Value, E> {
                Ok(FirstSubscribeParam::Cursor(v))
            }

            fn visit_map<A: serde::de::MapAccess<'de>>(
                self,
                map: A,
            ) -> Result<Self::Value, A::Error> {
                let cursor = serde::Deserialize::deserialize(
                    serde::de::value::MapAccessDeserializer::new(map),
                )?;
                Ok(FirstSubscribeParam::Object(cursor))
            }
        }

        deserializer.deserialize_any(FirstVisitor)
    }
}

struct SubscribeParamsWire(Option<EventStreamCursor>);

impl<'de> serde::Deserialize<'de> for SubscribeParamsWire {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct ParamsVisitor;

        impl<'de> serde::de::Visitor<'de> for ParamsVisitor {
            type Value = SubscribeParamsWire;

            fn expecting(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
                f.write_str("subscribe_events params array")
            }

            fn visit_seq<A: serde::de::SeqAccess<'de>>(
                self,
                mut seq: A,
            ) -> Result<Self::Value, A::Error> {
                use serde::de::{Error as _, IgnoredAny};

                let Some(first) = seq.next_element::<FirstSubscribeParam>()? else {
                    return Err(A::Error::custom("empty params"));
                };
                let parsed = match first {
                    FirstSubscribeParam::Null => {
                        let _second: Option<()> = seq.next_element()?;
                        None
                    }
                    FirstSubscribeParam::Cursor(cursor) => {
                        let epoch = match seq.next_element::<Option<u64>>()? {
                            Some(Some(epoch)) => epoch,
                            Some(None) | None => 0,
                        };
                        Some(EventStreamCursor::new(epoch, cursor))
                    }
                    FirstSubscribeParam::Object(cursor) => Some(cursor),
                };
                if seq.next_element::<IgnoredAny>()?.is_some() {
                    return Err(A::Error::custom("too many params"));
                }
                Ok(SubscribeParamsWire(parsed))
            }
        }

        deserializer.deserialize_seq(ParamsVisitor)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn raw(json: &str) -> Box<serde_json::value::RawValue> {
        serde_json::value::RawValue::from_string(json.to_owned()).unwrap_or_else(|_| Box::default())
    }

    #[test]
    fn cursor_resets_decodes_params() {
        let base = EventStreamCursor::new(1, 5).with_daemon_epoch(777);
        assert_eq!(base, EventStreamCursor::new(778, 5));
        assert!(EventStreamCursor::new(777, 10).needs_reset(EventStreamCursor::new(778, 12)));
        assert!(EventStreamCursor::new(0, 10).needs_reset(EventStreamCursor::new(778, 3)));
        assert!(!EventStreamCursor::new(778, 3).needs_reset(EventStreamCursor::new(778, 10)));
        assert_eq!(
            EventStreamCursor::new(777, 10).replay_plan(EventStreamCursor::new(778, 3), 2_000),
            (EventStreamCursor::new(778, 0), None)
        );
        assert_eq!(
            EventStreamCursor::new(778, 10).replay_plan(EventStreamCursor::new(778, 5_000), 2_000),
            (EventStreamCursor::new(778, 3_000), Some(2_990))
        );

        let mut live = EventStreamCursor::new(777, 10);
        assert!(!live.reconcile_live(EventStreamCursor::new(778, 1), 2_000));
        assert_eq!(live, EventStreamCursor::new(778, 0));

        let mut tracked = None;
        EventStreamCursor::observe_frame(&mut tracked, 100, 10);
        EventStreamCursor::observe_frame(&mut tracked, 100, 4);
        assert_eq!(tracked, Some(EventStreamCursor::new(100, 10)));
        EventStreamCursor::observe_frame(&mut tracked, 101, 1);
        assert_eq!(tracked, Some(EventStreamCursor::new(101, 1)));

        let encoded = EventStreamCursor::encode_subscribe_params(tracked);
        assert_eq!(
            EventStreamCursor::decode_subscribe_params(&encoded),
            Ok(tracked)
        );
        assert_eq!(
            EventStreamCursor::decode_subscribe_params(&raw("[null]")),
            Ok(None)
        );
        assert_eq!(
            EventStreamCursor::decode_subscribe_params(&raw("[null, null]")),
            Ok(None)
        );
        assert_eq!(
            EventStreamCursor::decode_subscribe_params(&raw("[7]")),
            Ok(Some(EventStreamCursor::new(0, 7)))
        );
        assert_eq!(
            EventStreamCursor::decode_subscribe_params(&raw("[7, null]")),
            Ok(Some(EventStreamCursor::new(0, 7)))
        );
        assert_eq!(
            EventStreamCursor::decode_subscribe_params(&raw("[7, 42]")),
            Ok(Some(EventStreamCursor::new(42, 7)))
        );
        assert_eq!(
            EventStreamCursor::decode_subscribe_params(&raw(r#"[{"cursor": 9, "epoch": 3}]"#)),
            Ok(Some(EventStreamCursor::new(3, 9)))
        );
        assert_eq!(
            EventStreamCursor::decode_subscribe_params(&raw(r#"[{"cursor": 9}]"#)),
            Ok(Some(EventStreamCursor::new(0, 9)))
        );
    }

    #[test]
    fn decode_subscribe_params_rejects_malformed_inputs() {
        let expected = Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "rpc_params",
        ));
        for bad in [
            "[]",
            "null",
            "{}",
            "7",
            "[null, 1]",
            "[null, null, null]",
            "[1, 2, 3]",
            "[-1]",
            "[1.5]",
            r#"["7"]"#,
            "[true]",
            "[7, -1]",
            "[7, 1.5]",
            r#"[7, "2"]"#,
            r#"[{"cursor": 7}, null]"#,
            r#"[{"cursor": 7}, 2]"#,
            r#"[{"epoch": 2}]"#,
        ] {
            assert_eq!(
                EventStreamCursor::decode_subscribe_params(&raw(bad)),
                expected,
                "input should fail: {bad}"
            );
        }
    }
}
