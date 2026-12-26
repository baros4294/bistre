//! Compact little-endian binary wire codecs for [`ActionTriggerRoute`],
//! [`ActionQueryRequest`], and [`ActionStreamProjection`].

use crate::action_stream::{
    ActionItemInput, ActionQueryRequest, ActionSourceKind, ActionStreamItem,
    ActionStreamProjection, ActionTriggerKind, ActionTriggerRoute,
};
use crate::binary_ipc::{BinReader, BinWriter};
use crate::{BistreError, BistreResult, DiagnosticKey};

const BIN_WIRE_VERSION: u8 = 1;

fn decode_err() -> BistreError {
    BistreError::with_detail(DiagnosticKey::InvalidInput, "action_stream_bin")
}

fn write_usize_u32(w: &mut BinWriter<'_>, v: usize) -> BistreResult<()> {
    let n = u32::try_from(v).map_err(|_| decode_err())?;
    w.write_u32(n);
    Ok(())
}

fn read_usize_u32(r: &mut BinReader<'_>) -> BistreResult<usize> {
    usize::try_from(r.read_u32()?).map_err(|_| decode_err())
}

const fn trigger_kind_to_u8(kind: ActionTriggerKind) -> u8 {
    match kind {
        ActionTriggerKind::Palette => 0,
        ActionTriggerKind::Slash => 1,
        ActionTriggerKind::Mention => 2,
        ActionTriggerKind::Unknown => 3,
    }
}

fn trigger_kind_from_u8(v: u8) -> BistreResult<ActionTriggerKind> {
    match v {
        0 => Ok(ActionTriggerKind::Palette),
        1 => Ok(ActionTriggerKind::Slash),
        2 => Ok(ActionTriggerKind::Mention),
        3 => Ok(ActionTriggerKind::Unknown),
        _ => Err(decode_err()),
    }
}

const fn source_kind_to_u8(kind: ActionSourceKind) -> u8 {
    match kind {
        ActionSourceKind::BuiltinCommand => 0,
        ActionSourceKind::SlashCommand => 1,
        ActionSourceKind::Skill => 2,
        ActionSourceKind::PromptTemplate => 3,
        ActionSourceKind::MentionKind => 4,
        ActionSourceKind::WorkspaceFile => 5,
        ActionSourceKind::Thread => 6,
        ActionSourceKind::Assistant => 7,
        ActionSourceKind::McpServer => 8,
        ActionSourceKind::BranchFork => 9,
        ActionSourceKind::Unknown => 10,
    }
}

fn source_kind_from_u8(v: u8) -> BistreResult<ActionSourceKind> {
    match v {
        0 => Ok(ActionSourceKind::BuiltinCommand),
        1 => Ok(ActionSourceKind::SlashCommand),
        2 => Ok(ActionSourceKind::Skill),
        3 => Ok(ActionSourceKind::PromptTemplate),
        4 => Ok(ActionSourceKind::MentionKind),
        5 => Ok(ActionSourceKind::WorkspaceFile),
        6 => Ok(ActionSourceKind::Thread),
        7 => Ok(ActionSourceKind::Assistant),
        8 => Ok(ActionSourceKind::McpServer),
        9 => Ok(ActionSourceKind::BranchFork),
        10 => Ok(ActionSourceKind::Unknown),
        _ => Err(decode_err()),
    }
}

fn write_strings(w: &mut BinWriter<'_>, items: &[String]) -> BistreResult<()> {
    write_usize_u32(w, items.len())?;
    for s in items {
        w.write_str(s)?;
    }
    Ok(())
}

fn read_strings(r: &mut BinReader<'_>) -> BistreResult<Vec<String>> {
    let n = r.read_count()?;
    let mut out = Vec::with_capacity(n.min(64));
    for _ in 0..n {
        out.push(r.read_string()?);
    }
    Ok(out)
}

fn write_route_body(w: &mut BinWriter<'_>, route: &ActionTriggerRoute) -> BistreResult<()> {
    w.write_u8(trigger_kind_to_u8(route.trigger));
    w.write_str(&route.prefix)?;
    w.write_str(&route.query)?;
    write_usize_u32(w, route.replace_start)?;
    write_usize_u32(w, route.replace_end)?;
    Ok(())
}

fn read_route_body(r: &mut BinReader<'_>) -> BistreResult<ActionTriggerRoute> {
    Ok(ActionTriggerRoute {
        trigger: trigger_kind_from_u8(r.read_u8()?)?,
        prefix: r.read_string()?,
        query: r.read_string()?,
        replace_start: read_usize_u32(r)?,
        replace_end: read_usize_u32(r)?,
    })
}

fn write_item_input(w: &mut BinWriter<'_>, item: &ActionItemInput) -> BistreResult<()> {
    w.write_str(&item.id)?;
    w.write_u8(trigger_kind_to_u8(item.trigger));
    w.write_u8(source_kind_to_u8(item.source));
    w.write_str(&item.command_text)?;
    w.write_str(&item.label)?;
    w.write_str(&item.description)?;
    w.write_str(&item.section)?;
    w.write_str(&item.badge)?;
    w.write_str(&item.shortcut)?;
    write_strings(w, &item.keywords)?;
    w.write_u32(item.usage_count);
    w.write_i64(item.recency_ms);
    w.write_bool(item.is_key_combo);
    w.write_str(&item.icon_key)?;
    Ok(())
}

fn read_item_input(r: &mut BinReader<'_>) -> BistreResult<ActionItemInput> {
    Ok(ActionItemInput {
        id: r.read_string()?,
        trigger: trigger_kind_from_u8(r.read_u8()?)?,
        source: source_kind_from_u8(r.read_u8()?)?,
        command_text: r.read_string()?,
        label: r.read_string()?,
        description: r.read_string()?,
        section: r.read_string()?,
        badge: r.read_string()?,
        shortcut: r.read_string()?,
        keywords: read_strings(r)?,
        usage_count: r.read_u32()?,
        recency_ms: r.read_i64()?,
        is_key_combo: r.read_bool()?,
        icon_key: r.read_string()?,
    })
}

fn write_stream_item(w: &mut BinWriter<'_>, item: &ActionStreamItem) -> BistreResult<()> {
    w.write_str(&item.id)?;
    w.write_u8(source_kind_to_u8(item.source));
    w.write_str(&item.command_text)?;
    w.write_str(&item.label)?;
    w.write_str(&item.description)?;
    w.write_str(&item.section)?;
    w.write_str(&item.badge)?;
    w.write_str(&item.shortcut)?;
    w.write_bool(item.is_key_combo);
    w.write_str(&item.icon_key)?;
    w.write_i32(item.score);
    Ok(())
}

fn read_stream_item(r: &mut BinReader<'_>) -> BistreResult<ActionStreamItem> {
    Ok(ActionStreamItem {
        id: r.read_string()?,
        source: source_kind_from_u8(r.read_u8()?)?,
        command_text: r.read_string()?,
        label: r.read_string()?,
        description: r.read_string()?,
        section: r.read_string()?,
        badge: r.read_string()?,
        shortcut: r.read_string()?,
        is_key_combo: r.read_bool()?,
        icon_key: r.read_string()?,
        score: r.read_i32()?,
    })
}

/// Encodes an [`ActionTriggerRoute`] into compact little-endian binary bytes.
pub fn encode_action_trigger_route(route: &ActionTriggerRoute) -> BistreResult<Vec<u8>> {
    let mut out = Vec::with_capacity(64);
    let mut w = BinWriter::new(&mut out);
    w.write_u8(BIN_WIRE_VERSION);
    write_route_body(&mut w, route)?;
    Ok(out)
}

/// Decodes an [`ActionTriggerRoute`] from compact little-endian binary bytes.
pub fn decode_action_trigger_route(bytes: &[u8]) -> BistreResult<ActionTriggerRoute> {
    let mut r = BinReader::new(bytes);
    if r.read_u8()? != BIN_WIRE_VERSION {
        return Err(decode_err());
    }
    let route = read_route_body(&mut r)?;
    r.finish()?;
    Ok(route)
}

/// Encodes an [`ActionQueryRequest`] into compact little-endian binary bytes.
pub fn encode_action_query_request(req: &ActionQueryRequest) -> BistreResult<Vec<u8>> {
    let mut out = Vec::with_capacity(256);
    let mut w = BinWriter::new(&mut out);
    w.write_u8(BIN_WIRE_VERSION);
    w.write_u8(trigger_kind_to_u8(req.trigger));
    w.write_str(&req.query)?;
    w.write_opt_str(req.raw_input.as_deref())?;
    write_usize_u32(&mut w, req.limit)?;
    write_usize_u32(&mut w, req.items.len())?;
    for item in &req.items {
        write_item_input(&mut w, item)?;
    }
    Ok(out)
}

/// Decodes an [`ActionQueryRequest`] from compact little-endian binary bytes.
pub fn decode_action_query_request(bytes: &[u8]) -> BistreResult<ActionQueryRequest> {
    let mut r = BinReader::new(bytes);
    if r.read_u8()? != BIN_WIRE_VERSION {
        return Err(decode_err());
    }
    let trigger = trigger_kind_from_u8(r.read_u8()?)?;
    let query = r.read_string()?;
    let raw_input = r.read_opt_string()?;
    let limit = read_usize_u32(&mut r)?;
    let count = r.read_count()?;
    let mut items = Vec::with_capacity(count.min(64));
    for _ in 0..count {
        items.push(read_item_input(&mut r)?);
    }
    r.finish()?;
    Ok(ActionQueryRequest {
        trigger,
        query,
        raw_input,
        limit,
        items,
    })
}

/// Encodes an [`ActionStreamProjection`] into compact little-endian binary bytes.
pub fn encode_action_stream_projection(proj: &ActionStreamProjection) -> BistreResult<Vec<u8>> {
    let mut out = Vec::with_capacity(256);
    let mut w = BinWriter::new(&mut out);
    w.write_u8(BIN_WIRE_VERSION);
    w.write_u32(proj.schema_version);
    write_route_body(&mut w, &proj.route)?;
    write_usize_u32(&mut w, proj.total_matches)?;
    write_usize_u32(&mut w, proj.items.len())?;
    for item in &proj.items {
        write_stream_item(&mut w, item)?;
    }
    Ok(out)
}

/// Decodes an [`ActionStreamProjection`] from compact little-endian binary bytes.
pub fn decode_action_stream_projection(bytes: &[u8]) -> BistreResult<ActionStreamProjection> {
    let mut r = BinReader::new(bytes);
    if r.read_u8()? != BIN_WIRE_VERSION {
        return Err(decode_err());
    }
    let schema_version = r.read_u32()?;
    let route = read_route_body(&mut r)?;
    let total_matches = read_usize_u32(&mut r)?;
    let count = r.read_count()?;
    let mut items = Vec::with_capacity(count.min(64));
    for _ in 0..count {
        items.push(read_stream_item(&mut r)?);
    }
    r.finish()?;
    Ok(ActionStreamProjection {
        schema_version,
        route,
        total_matches,
        items,
    })
}
