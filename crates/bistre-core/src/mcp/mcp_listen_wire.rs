//! Wire decoding and reconnect/backoff state machine for `subscriptions/listen` (MCP `2026-07-28`).

use bistre_protocol::ThinDeserialize;
use std::marker::PhantomData;
use std::time::Duration;

use bistre_protocol::finish::{OptBool, OptStr};
use bistre_protocol::{BistreError, BistreResult};
use serde::Deserialize;
use serde::de::IgnoredAny;

use crate::mcp::mcp_support::mcp_err;

/// First wait before a stream is opened again; it doubles per reopen up to
/// [`LISTEN_RETRY_MAX`] and starts over after a stream that stayed open [`LISTEN_STEADY`].
pub(super) const LISTEN_RETRY_MIN: Duration = Duration::from_secs(5);
pub(super) const LISTEN_RETRY_MAX: Duration = Duration::from_mins(10);
pub(super) const LISTEN_STEADY: Duration = Duration::from_mins(10);
/// Failed opens in a row after which a server is not listened to until it changes.
pub(super) const MAX_LISTEN_FAILURES: u32 = 8;

/// How a listen stream ended.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum StreamEnd {
    /// The server closed it (or its time or byte limit passed): open it again.
    Ended,
    /// The server returned `401 Unauthorized`: stop and mark declined until token rotates.
    Unauthorized,
    /// The server does not send tool list changes on a listen stream: stop.
    Declined,
}

/// Next step decided by [`ListenBackoffState`] after one listen attempt finishes.
#[derive(Debug, PartialEq, Eq)]
pub(super) enum ListenAction {
    RetryAfter(Duration),
    StopDeclined,
    StopUnauthorized,
}

/// Pure reconnect/backoff state machine for one HTTP listen stream.
#[derive(Debug)]
pub(super) struct ListenBackoffState {
    wait: Duration,
    failures: u32,
}

impl Default for ListenBackoffState {
    fn default() -> Self {
        Self {
            wait: LISTEN_RETRY_MIN,
            failures: 0,
        }
    }
}

impl ListenBackoffState {
    pub(super) fn on_outcome(
        &mut self,
        server_id: &str,
        outcome: BistreResult<StreamEnd>,
        elapsed: Duration,
    ) -> ListenAction {
        match outcome {
            Ok(StreamEnd::Declined) => {
                tracing::info!(server = %server_id, "mcp server sends no tool list changes");
                ListenAction::StopDeclined
            }
            Ok(StreamEnd::Unauthorized) => {
                tracing::info!(
                    server = %server_id,
                    "mcp listen stream unauthorized; stopping listener"
                );
                ListenAction::StopUnauthorized
            }
            Ok(StreamEnd::Ended) => {
                self.failures = 0;
                if elapsed >= LISTEN_STEADY {
                    self.wait = LISTEN_RETRY_MIN;
                }
                self.take_retry_delay()
            }
            Err(err) => {
                if self.record_failure(server_id, &err) {
                    ListenAction::StopDeclined
                } else {
                    self.take_retry_delay()
                }
            }
        }
    }

    fn record_failure(&mut self, server_id: &str, err: &BistreError) -> bool {
        self.failures = self.failures.saturating_add(1);
        tracing::warn!(
            key = err.key.as_key(),
            detail = err.detail_code.as_deref().unwrap_or_default(),
            server = %server_id,
            failures = self.failures,
            phase = "stream",
            "mcp listen failed"
        );
        self.failures >= MAX_LISTEN_FAILURES
    }

    fn take_retry_delay(&mut self) -> ListenAction {
        let delay = self.wait;
        self.wait = self.wait.saturating_mul(2).min(LISTEN_RETRY_MAX);
        ListenAction::RetryAfter(delay)
    }
}

/// Deserializes a JSON object into `T`, ignoring any non-object JSON value cleanly.
enum LenientObject<T> {
    Object(T),
    Other,
}

impl<T> LenientObject<T> {
    fn as_object(&self) -> Option<&T> {
        match self {
            Self::Object(val) => Some(val),
            Self::Other => None,
        }
    }
}

impl<'de, T: Deserialize<'de>> Deserialize<'de> for LenientObject<T> {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct ObjectVisitor<T>(PhantomData<T>);

        impl<'de, T: Deserialize<'de>> serde::de::Visitor<'de> for ObjectVisitor<T> {
            type Value = LenientObject<T>;

            fn expecting(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
                f.write_str("a JSON object or ignored JSON value")
            }

            fn visit_map<A: serde::de::MapAccess<'de>>(
                self,
                map: A,
            ) -> Result<Self::Value, A::Error> {
                T::deserialize(serde::de::value::MapAccessDeserializer::new(map))
                    .map(LenientObject::Object)
            }

            fn visit_bool<E: serde::de::Error>(self, _v: bool) -> Result<Self::Value, E> {
                Ok(LenientObject::Other)
            }
            fn visit_i64<E: serde::de::Error>(self, _v: i64) -> Result<Self::Value, E> {
                Ok(LenientObject::Other)
            }
            fn visit_u64<E: serde::de::Error>(self, _v: u64) -> Result<Self::Value, E> {
                Ok(LenientObject::Other)
            }
            fn visit_f64<E: serde::de::Error>(self, _v: f64) -> Result<Self::Value, E> {
                Ok(LenientObject::Other)
            }
            fn visit_str<E: serde::de::Error>(self, _v: &str) -> Result<Self::Value, E> {
                Ok(LenientObject::Other)
            }
            fn visit_none<E: serde::de::Error>(self) -> Result<Self::Value, E> {
                Ok(LenientObject::Other)
            }
            fn visit_unit<E: serde::de::Error>(self) -> Result<Self::Value, E> {
                Ok(LenientObject::Other)
            }
            fn visit_seq<A: serde::de::SeqAccess<'de>>(
                self,
                mut seq: A,
            ) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(LenientObject::Other)
            }
        }
        deserializer.deserialize_any(ObjectVisitor(PhantomData))
    }
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default)]
struct ListenNotifications {
    #[thin_serde(rename = "toolsListChanged")]
    tools_list_changed: OptBool,
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default)]
struct ListenParams {
    notifications: Option<LenientObject<ListenNotifications>>,
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
struct ListenEnvelope<'a> {
    method: OptStr<'a>,
    params: Option<LenientObject<ListenParams>>,
    #[thin_serde(rename = "error", deserialize_with = "deserialize_present")]
    has_error: bool,
    #[thin_serde(rename = "result", deserialize_with = "deserialize_present")]
    has_result: bool,
}

fn deserialize_present<'de, D: serde::Deserializer<'de>>(d: D) -> Result<bool, D::Error> {
    IgnoredAny::deserialize(d).map(|_| true)
}

/// What one stream message means: `None` to keep reading.
fn on_message(
    msg: &ListenEnvelope<'_>,
    acked: &mut bool,
    on_change: &(dyn Fn() + Sync),
) -> Option<StreamEnd> {
    match msg.method.as_deref() {
        Some("notifications/subscriptions/acknowledged") => {
            *acked = true;
            let tools_ok = msg
                .params
                .as_ref()
                .and_then(LenientObject::as_object)
                .and_then(|p| p.notifications.as_ref())
                .and_then(LenientObject::as_object)
                .is_some_and(|n| n.tools_list_changed.is_true());
            (!tools_ok).then_some(StreamEnd::Declined)
        }
        Some("notifications/tools/list_changed") => {
            on_change();
            None
        }
        None if msg.has_error => Some(StreamEnd::Declined),
        None if msg.has_result => Some(StreamEnd::Ended),
        _ => None,
    }
}

pub(super) fn drain_sse_payloads(
    payloads: &[String],
    framer: &crate::sse::SseFramer,
    last_event_id: &mut Option<String>,
    acked: &mut bool,
    on_change: &(dyn Fn() + Sync),
) -> Option<StreamEnd> {
    if let Some(eid) = framer.last_event_id() {
        *last_event_id = Some(eid.to_owned());
    }
    payloads
        .iter()
        .find_map(|p| match serde_json::from_str::<ListenEnvelope<'_>>(p) {
            Ok(msg) => on_message(&msg, acked, on_change),
            Err(err) => {
                tracing::debug!(%err, "mcp listen event is not json");
                None
            }
        })
}

pub(super) fn parse_json_listen_response(
    json_body: &[u8],
    acked: &mut bool,
    on_change: &(dyn Fn() + Sync),
) -> BistreResult<StreamEnd> {
    let text = std::str::from_utf8(json_body).map_err(|err| {
        tracing::debug!(%err, "mcp listen json body is not utf-8");
        mcp_err("mcp_listen_json")
    })?;
    let msg: ListenEnvelope<'_> = serde_json::from_str(text).map_err(|err| {
        tracing::debug!(%err, "mcp listen json body failed decode");
        mcp_err("mcp_listen_json")
    })?;
    Ok(on_message(&msg, acked, on_change).unwrap_or(StreamEnd::Ended))
}
