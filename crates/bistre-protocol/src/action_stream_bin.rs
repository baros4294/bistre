//! Compact little-endian binary wire codecs for [`ActionTriggerRoute`],
//! [`ActionQueryRequest`], and [`ActionStreamProjection`].

use crate::action_stream::{
    ActionItemInput, ActionQueryRequest, ActionSourceKind, ActionStreamItem,
    ActionStreamProjection, ActionTriggerKind, ActionTriggerRoute,
};
use crate::binary_ipc::{BinReader, BinWriter, WireErr, WireResult, frame_len_err};
use crate::{BistreError, BistreResult, DiagnosticKey};

const BIN_WIRE_VERSION: u8 = 1;

#[cold]
#[inline(never)]
fn decode_err() -> BistreError {
    BistreError::with_detail(DiagnosticKey::InvalidInput, "action_stream_bin")
}

const fn trigger_kind_to_u8(kind: ActionTriggerKind) -> u8 {
    match kind {
        ActionTriggerKind::Palette => 0,
        ActionTriggerKind::Slash => 1,
        ActionTriggerKind::Mention => 2,
        ActionTriggerKind::Unknown => 3,
    }
}

const fn trigger_kind_from_u8(v: u8) -> WireResult<ActionTriggerKind> {
    match v {
        0 => Ok(ActionTriggerKind::Palette),
        1 => Ok(ActionTriggerKind::Slash),
        2 => Ok(ActionTriggerKind::Mention),
        3 => Ok(ActionTriggerKind::Unknown),
        _ => Err(WireErr),
    }
}

const fn source_kind_to_u8(kind: ActionSourceKind) -> u8 {
    match kind {
        ActionSourceKind::BuiltinCommand => 0,
        ActionSourceKind::SlashCommand => 1,
        ActionSourceKind::Skill => 2,
        ActionSourceKind::MentionKind => 3,
        ActionSourceKind::WorkspaceFile => 4,
        ActionSourceKind::Thread => 5,
        ActionSourceKind::Assistant => 6,
        ActionSourceKind::McpServer => 7,
        ActionSourceKind::BranchFork => 8,
        ActionSourceKind::Unknown => 9,
    }
}

const fn source_kind_from_u8(v: u8) -> WireResult<ActionSourceKind> {
    match v {
        0 => Ok(ActionSourceKind::BuiltinCommand),
        1 => Ok(ActionSourceKind::SlashCommand),
        2 => Ok(ActionSourceKind::Skill),
        3 => Ok(ActionSourceKind::MentionKind),
        4 => Ok(ActionSourceKind::WorkspaceFile),
        5 => Ok(ActionSourceKind::Thread),
        6 => Ok(ActionSourceKind::Assistant),
        7 => Ok(ActionSourceKind::McpServer),
        8 => Ok(ActionSourceKind::BranchFork),
        9 => Ok(ActionSourceKind::Unknown),
        _ => Err(WireErr),
    }
}

fn write_route_body(w: &mut BinWriter<'_>, route: &ActionTriggerRoute) -> WireResult<()> {
    w.write_u8(trigger_kind_to_u8(route.trigger));
    w.str(&route.prefix)?;
    w.str(&route.query)?;
    w.len(route.replace_start)?;
    w.len(route.replace_end)
}

fn read_route_body(r: &mut BinReader<'_>) -> WireResult<ActionTriggerRoute> {
    Ok(ActionTriggerRoute {
        trigger: trigger_kind_from_u8(r.u8()?)?,
        prefix: r.string()?,
        query: r.string()?,
        replace_start: r.usize_u32()?,
        replace_end: r.usize_u32()?,
    })
}

fn write_item_input(w: &mut BinWriter<'_>, item: &ActionItemInput) -> WireResult<()> {
    w.str(&item.id)?;
    w.write_u8(trigger_kind_to_u8(item.trigger));
    w.write_u8(source_kind_to_u8(item.source));
    w.str(&item.command_text)?;
    w.str(&item.label)?;
    w.str(&item.description)?;
    w.str(&item.section)?;
    w.str(&item.badge)?;
    w.str(&item.shortcut)?;
    w.strings(&item.keywords)?;
    w.write_u32(item.usage_count);
    w.write_i64(item.recency_ms);
    w.write_bool(item.is_key_combo);
    w.str(&item.icon_key)
}

fn read_item_input(r: &mut BinReader<'_>) -> WireResult<ActionItemInput> {
    Ok(ActionItemInput {
        id: r.string()?,
        trigger: trigger_kind_from_u8(r.u8()?)?,
        source: source_kind_from_u8(r.u8()?)?,
        command_text: r.string()?,
        label: r.string()?,
        description: r.string()?,
        section: r.string()?,
        badge: r.string()?,
        shortcut: r.string()?,
        keywords: r.strings()?,
        usage_count: r.u32()?,
        recency_ms: r.i64()?,
        is_key_combo: r.bool()?,
        icon_key: r.string()?,
    })
}

fn write_stream_item(w: &mut BinWriter<'_>, item: &ActionStreamItem) -> WireResult<()> {
    w.str(&item.id)?;
    w.write_u8(source_kind_to_u8(item.source));
    w.str(&item.command_text)?;
    w.str(&item.label)?;
    w.str(&item.description)?;
    w.str(&item.section)?;
    w.str(&item.badge)?;
    w.str(&item.shortcut)?;
    w.write_bool(item.is_key_combo);
    w.str(&item.icon_key)?;
    w.write_i32(item.score);
    Ok(())
}

fn read_stream_item(r: &mut BinReader<'_>) -> WireResult<ActionStreamItem> {
    Ok(ActionStreamItem {
        id: r.string()?,
        source: source_kind_from_u8(r.u8()?)?,
        command_text: r.string()?,
        label: r.string()?,
        description: r.string()?,
        section: r.string()?,
        badge: r.string()?,
        shortcut: r.string()?,
        is_key_combo: r.bool()?,
        icon_key: r.string()?,
        score: r.i32()?,
    })
}

/// Encodes an [`ActionTriggerRoute`] into compact little-endian binary bytes.
pub fn encode_action_trigger_route(route: &ActionTriggerRoute) -> BistreResult<Vec<u8>> {
    let mut out = Vec::with_capacity(64);
    let mut w = BinWriter::new(&mut out);
    w.write_u8(BIN_WIRE_VERSION);
    write_route_body(&mut w, route).map_err(|_| frame_len_err())?;
    Ok(out)
}

fn decode_action_trigger_route_wire(bytes: &[u8]) -> WireResult<ActionTriggerRoute> {
    let mut r = BinReader::new(bytes);
    if r.u8()? != BIN_WIRE_VERSION {
        return Err(WireErr);
    }
    let route = read_route_body(&mut r)?;
    r.finish_ok()?;
    Ok(route)
}

/// Decodes an [`ActionTriggerRoute`] from compact little-endian binary bytes.
pub fn decode_action_trigger_route(bytes: &[u8]) -> BistreResult<ActionTriggerRoute> {
    decode_action_trigger_route_wire(bytes).map_err(|_| decode_err())
}

fn write_action_query_request_wire(
    w: &mut BinWriter<'_>,
    req: &ActionQueryRequest,
) -> WireResult<()> {
    w.write_u8(BIN_WIRE_VERSION);
    w.write_u8(trigger_kind_to_u8(req.trigger));
    w.str(&req.query)?;
    w.opt_str(req.raw_input.as_deref())?;
    w.len(req.limit)?;
    w.slice(&req.items, write_item_input)
}

/// Encodes an [`ActionQueryRequest`] into compact little-endian binary bytes.
pub fn encode_action_query_request(req: &ActionQueryRequest) -> BistreResult<Vec<u8>> {
    let mut out = Vec::with_capacity(256);
    let mut w = BinWriter::new(&mut out);
    write_action_query_request_wire(&mut w, req).map_err(|_| frame_len_err())?;
    Ok(out)
}

fn decode_action_query_request_wire(bytes: &[u8]) -> WireResult<ActionQueryRequest> {
    let mut r = BinReader::new(bytes);
    if r.u8()? != BIN_WIRE_VERSION {
        return Err(WireErr);
    }
    let trigger = trigger_kind_from_u8(r.u8()?)?;
    let query = r.string()?;
    let raw_input = r.opt_string()?;
    let limit = r.usize_u32()?;
    let items = r.vec_capped(64, read_item_input)?;
    r.finish_ok()?;
    Ok(ActionQueryRequest {
        trigger,
        query,
        raw_input,
        limit,
        items,
    })
}

/// Decodes an [`ActionQueryRequest`] from compact little-endian binary bytes.
pub fn decode_action_query_request(bytes: &[u8]) -> BistreResult<ActionQueryRequest> {
    decode_action_query_request_wire(bytes).map_err(|_| decode_err())
}

fn write_action_stream_projection_wire(
    w: &mut BinWriter<'_>,
    proj: &ActionStreamProjection,
) -> WireResult<()> {
    w.write_u8(BIN_WIRE_VERSION);
    w.write_u32(proj.schema_version);
    write_route_body(w, &proj.route)?;
    w.len(proj.total_matches)?;
    w.slice(&proj.items, write_stream_item)
}

/// Encodes an [`ActionStreamProjection`] into compact little-endian binary bytes.
pub fn encode_action_stream_projection(proj: &ActionStreamProjection) -> BistreResult<Vec<u8>> {
    let mut out = Vec::with_capacity(256);
    let mut w = BinWriter::new(&mut out);
    write_action_stream_projection_wire(&mut w, proj).map_err(|_| frame_len_err())?;
    Ok(out)
}

fn decode_action_stream_projection_wire(bytes: &[u8]) -> WireResult<ActionStreamProjection> {
    let mut r = BinReader::new(bytes);
    if r.u8()? != BIN_WIRE_VERSION {
        return Err(WireErr);
    }
    let schema_version = r.u32()?;
    let route = read_route_body(&mut r)?;
    let total_matches = r.usize_u32()?;
    let items = r.vec_capped(64, read_stream_item)?;
    r.finish_ok()?;
    Ok(ActionStreamProjection {
        schema_version,
        route,
        total_matches,
        items,
    })
}

/// Decodes an [`ActionStreamProjection`] from compact little-endian binary bytes.
pub fn decode_action_stream_projection(bytes: &[u8]) -> BistreResult<ActionStreamProjection> {
    decode_action_stream_projection_wire(bytes).map_err(|_| decode_err())
}
