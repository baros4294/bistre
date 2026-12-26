//! Dart VM Service RFC 6455 WebSocket framing and main-isolate heap probing.

use std::cmp::Ordering;
use std::io::{Read, Write};
use std::net::TcpStream;
use std::sync::LazyLock;
use std::time::Duration;

use regex_lite::Regex;
use serde::{Deserialize, Serialize};

const WS_TIMEOUT_SECS: u64 = 20;
const WS_TEXT_MASK: [u8; 4] = [0x37, 0xfa, 0x21, 0x3d];
const WS_PONG_MASK: [u8; 4] = [0x11, 0x22, 0x33, 0x44];

static VM_SERVICE_URI_RE: LazyLock<Option<Regex>> =
    LazyLock::new(
        || match Regex::new(r"(http://127\.0\.0\.1:\d+/[^\s/]+=/)") {
            Ok(re) => Some(re),
            Err(_) => None,
        },
    );

/// Dart VM main-isolate memory usage snapshot from `getMemoryUsage`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct IsolateMemory {
    pub heap_usage_bytes: u64,
    pub heap_capacity_bytes: u64,
    pub external_usage_bytes: u64,
}

impl IsolateMemory {
    /// Total Dart-owned bytes (`heapCapacity + externalUsage`), matching Spec 11.
    pub const fn owned_bytes(self) -> u64 {
        self.heap_capacity_bytes
            .saturating_add(self.external_usage_bytes)
    }
}

/// Extracts the Dart VM Service HTTP URI (`http://127.0.0.1:<port>/<token>/`) from process output.
pub fn parse_vm_service_uri(text: &str) -> Option<String> {
    VM_SERVICE_URI_RE
        .as_ref()?
        .captures(text)
        .and_then(|c| c.get(1))
        .map(|m| m.as_str().to_owned())
}

/// Parses a Dart VM Service `getMemoryUsage` JSON-RPC response object.
pub fn parse_vm_memory_usage(val: &serde_json::Value) -> Option<IsolateMemory> {
    let result = val.get("result").unwrap_or(val);
    let heap_usage_bytes = result
        .get("heapUsage")
        .and_then(serde_json::Value::as_u64)?;
    let heap_capacity_bytes = result
        .get("heapCapacity")
        .and_then(serde_json::Value::as_u64)?;
    let external_usage_bytes = result
        .get("externalUsage")
        .and_then(serde_json::Value::as_u64)?;
    Some(IsolateMemory {
        heap_usage_bytes,
        heap_capacity_bytes,
        external_usage_bytes,
    })
}

/// Parses `http://127.0.0.1:<port>/<path>/` into `(host, port, path)`.
pub fn parse_http_host_port_path(http_uri: &str) -> Result<(String, u16, String), String> {
    let without_scheme = http_uri
        .strip_prefix("http://")
        .or_else(|| http_uri.strip_prefix("ws://"))
        .ok_or_else(|| format!("unsupported VM service URI scheme: {http_uri}"))?;
    let (authority, rest) = match without_scheme.find('/') {
        Some(idx) => {
            let host_part = without_scheme.get(..idx).unwrap_or_default();
            let path_part = without_scheme.get(idx..).unwrap_or("/");
            (host_part, path_part)
        }
        None => (without_scheme, "/"),
    };
    let (host, port_str) = authority
        .rsplit_once(':')
        .ok_or_else(|| format!("missing port in VM service URI: {http_uri}"))?;
    let port = port_str
        .parse::<u16>()
        .map_err(|err| format!("invalid port `{port_str}` in VM service URI: {err}"))?;
    let path = if rest.ends_with('/') {
        rest.to_owned()
    } else {
        format!("{rest}/")
    };
    Ok((host.to_owned(), port, path))
}

/// Connects to a Dart VM Service over RFC 6455 WebSocket and queries `main` isolate memory.
pub fn query_dart_vm_memory(http_uri: &str) -> Result<IsolateMemory, String> {
    let (host, port, path) = parse_http_host_port_path(http_uri)?;
    let ws_path = format!("{path}ws");
    let mut stream = TcpStream::connect((host.as_str(), port))
        .map_err(|err| format!("failed to connect to Dart VM service {host}:{port}: {err}"))?;
    let timeout = Some(Duration::from_secs(WS_TIMEOUT_SECS));
    stream
        .set_read_timeout(timeout)
        .map_err(|err| format!("failed to set socket read timeout: {err}"))?;
    stream
        .set_write_timeout(timeout)
        .map_err(|err| format!("failed to set socket write timeout: {err}"))?;

    let handshake = format!(
        "GET {ws_path} HTTP/1.1\r\n\
         Host: {host}:{port}\r\n\
         Upgrade: websocket\r\n\
         Connection: Upgrade\r\n\
         Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\
         Sec-WebSocket-Version: 13\r\n\r\n"
    );
    stream
        .write_all(handshake.as_bytes())
        .map_err(|err| format!("VM service handshake write failed: {err}"))?;
    stream
        .flush()
        .map_err(|err| format!("VM service handshake flush failed: {err}"))?;

    read_http_upgrade_response(&mut stream)?;

    let vm_resp = ws_json_rpc(&mut stream, "1", "getVM", &serde_json::json!({}))?;
    let isolates = vm_resp
        .get("result")
        .and_then(|r| r.get("isolates"))
        .and_then(serde_json::Value::as_array)
        .ok_or_else(|| format!("VM service getVM missing isolates: {vm_resp}"))?;
    let isolate_id = isolates
        .iter()
        .find(|iso| iso.get("name").and_then(serde_json::Value::as_str) == Some("main"))
        .or_else(|| isolates.first())
        .and_then(|iso| iso.get("id"))
        .and_then(serde_json::Value::as_str)
        .ok_or_else(|| "VM service getVM returned no usable isolate id".to_owned())?;

    let mem_resp = ws_json_rpc(
        &mut stream,
        "2",
        "getMemoryUsage",
        &serde_json::json!({ "isolateId": isolate_id }),
    )?;
    parse_vm_memory_usage(&mem_resp)
        .ok_or_else(|| format!("VM service getMemoryUsage response incomplete: {mem_resp}"))
}

pub(super) fn read_http_upgrade_response<R: Read>(stream: &mut R) -> Result<(), String> {
    let mut header_buf = Vec::with_capacity(512);
    let mut byte = [0_u8; 1];
    while header_buf.len() < 16_384 {
        stream
            .read_exact(&mut byte)
            .map_err(|err| format!("failed reading VM service HTTP upgrade response: {err}"))?;
        header_buf.push(byte[0]);
        if header_buf.ends_with(b"\r\n\r\n") {
            break;
        }
    }
    let header_str = String::from_utf8_lossy(&header_buf);
    let status_line = header_str.lines().next().unwrap_or_default();
    if !status_line.contains(" 101 ") {
        return Err(format!(
            "VM service WebSocket upgrade rejected: {status_line}"
        ));
    }
    Ok(())
}

pub(super) fn ws_json_rpc<S: Read + Write>(
    stream: &mut S,
    id: &str,
    method: &str,
    params: &serde_json::Value,
) -> Result<serde_json::Value, String> {
    let payload = serde_json::json!({
        "jsonrpc": "2.0",
        "id": id,
        "method": method,
        "params": params,
    })
    .to_string();
    ws_send_text(stream, payload.as_bytes())?;

    for _ in 0..32 {
        let text = ws_read_text(stream)?;
        let parsed: serde_json::Value = serde_json::from_str(&text)
            .map_err(|err| format!("invalid JSON-RPC frame from VM service: {err}"))?;
        if parsed.get("id").and_then(serde_json::Value::as_str) == Some(id) {
            if let Some(rpc_err) = parsed.get("error") {
                return Err(format!("VM service `{method}` error: {rpc_err}"));
            }
            return Ok(parsed);
        }
    }
    Err(format!(
        "VM service did not return matching response id `{id}` for `{method}`"
    ))
}

pub(super) fn encode_masked_ws_frame(
    opcode: u8,
    mask: [u8; 4],
    payload: &[u8],
) -> Result<Vec<u8>, String> {
    let mut frame = Vec::with_capacity(payload.len().saturating_add(14));
    frame.push(0x80 | (opcode & 0x0f));
    let len = payload.len();
    if len < 126 {
        frame.push(0x80 | u8::try_from(len).unwrap_or(0));
    } else if let Ok(len16) = u16::try_from(len) {
        frame.push(0x80 | 0x7e);
        frame.extend_from_slice(&len16.to_be_bytes());
    } else {
        frame.push(0x80 | 0x7f);
        let len64 = u64::try_from(len).map_err(|err| format!("frame length overflow: {err}"))?;
        frame.extend_from_slice(&len64.to_be_bytes());
    }
    frame.extend_from_slice(&mask);
    for (idx, &b) in payload.iter().enumerate() {
        let m = mask.get(idx % 4).copied().unwrap_or(0);
        frame.push(b ^ m);
    }
    Ok(frame)
}

fn ws_send_text<W: Write>(stream: &mut W, payload: &[u8]) -> Result<(), String> {
    let frame = encode_masked_ws_frame(0x01, WS_TEXT_MASK, payload)?;
    stream
        .write_all(&frame)
        .map_err(|err| format!("WebSocket write failed: {err}"))?;
    stream
        .flush()
        .map_err(|err| format!("WebSocket flush failed: {err}"))
}

fn ws_send_pong<W: Write>(stream: &mut W, payload: &[u8]) -> Result<(), String> {
    let truncated = payload.get(..payload.len().min(125)).unwrap_or_default();
    let frame = encode_masked_ws_frame(0x0a, WS_PONG_MASK, truncated)?;
    stream
        .write_all(&frame)
        .map_err(|err| format!("WebSocket pong write failed: {err}"))
}

pub(super) fn ws_read_frame<R: Read>(stream: &mut R) -> Result<(bool, u8, Vec<u8>), String> {
    let mut head = [0_u8; 2];
    stream
        .read_exact(&mut head)
        .map_err(|err| format!("WebSocket read header failed: {err}"))?;
    let fin = (head[0] & 0x80) != 0;
    let opcode = head[0] & 0x0f;
    let masked = (head[1] & 0x80) != 0;
    let len_code = head[1] & 0x7f;

    let payload_len = match len_code.cmp(&126) {
        Ordering::Less => usize::from(len_code),
        Ordering::Equal => {
            let mut ext = [0_u8; 2];
            stream
                .read_exact(&mut ext)
                .map_err(|err| format!("WebSocket read len16 failed: {err}"))?;
            usize::from(u16::from_be_bytes(ext))
        }
        Ordering::Greater => {
            let mut ext = [0_u8; 8];
            stream
                .read_exact(&mut ext)
                .map_err(|err| format!("WebSocket read len64 failed: {err}"))?;
            usize::try_from(u64::from_be_bytes(ext))
                .map_err(|err| format!("WebSocket frame too large: {err}"))?
        }
    };

    let mask_key = if masked {
        let mut k = [0_u8; 4];
        stream
            .read_exact(&mut k)
            .map_err(|err| format!("WebSocket read mask failed: {err}"))?;
        Some(k)
    } else {
        None
    };

    let mut payload = vec![0_u8; payload_len];
    stream
        .read_exact(&mut payload)
        .map_err(|err| format!("WebSocket read payload failed: {err}"))?;
    if let Some(k) = mask_key {
        for (idx, b) in payload.iter_mut().enumerate() {
            let m = k.get(idx % 4).copied().unwrap_or(0);
            *b ^= m;
        }
    }

    Ok((fin, opcode, payload))
}

pub(super) fn ws_read_text<S: Read + Write>(stream: &mut S) -> Result<String, String> {
    let mut assembled = Vec::new();
    loop {
        let (fin, opcode, payload) = ws_read_frame(stream)?;
        match opcode {
            0x08 => return Err("VM service closed WebSocket connection".to_owned()),
            0x09 => ws_send_pong(stream, &payload)?,
            0x0a => {}
            0x01 | 0x00 => {
                assembled.extend_from_slice(&payload);
                if fin {
                    return String::from_utf8(assembled)
                        .map_err(|err| format!("VM service sent non-UTF-8 text frame: {err}"));
                }
            }
            other => return Err(format!("unexpected WebSocket opcode 0x{other:x}")),
        }
    }
}
