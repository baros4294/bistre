//! Compact little-endian binary wire codec for [`ShellStateSnapshot`] and
//! [`ShellStateDelta`]. Eliminates UI-isolate JSON decoding for shell reducer updates.

use crate::binary_ipc::{BinReader, BinWriter, MAX_BINARY_ARRAY_ITEMS};
use crate::{BistreError, BistreResult, DiagnosticKey};

use super::{
    ShellBackoff, ShellBannerState, ShellBootState, ShellChromeState, ShellComposerReadiness,
    ShellDiagnostic, ShellSidebarTab, ShellSidebarView, ShellStateDelta, ShellStateSnapshot,
};

const BIN_WIRE_VERSION: u8 = 1;

fn decode_err() -> BistreError {
    BistreError::with_detail(DiagnosticKey::InvalidInput, "shell_state_bin")
}

fn read_len(r: &mut BinReader<'_>) -> BistreResult<usize> {
    let n = usize::try_from(r.read_u32()?).map_err(|_| decode_err())?;
    if n > MAX_BINARY_ARRAY_ITEMS {
        return Err(decode_err());
    }
    Ok(n)
}

fn write_len(w: &mut BinWriter<'_>, len: usize) -> BistreResult<()> {
    let n = u32::try_from(len).map_err(|_| decode_err())?;
    w.write_u32(n);
    Ok(())
}

fn write_strings(w: &mut BinWriter<'_>, items: &[String]) -> BistreResult<()> {
    write_len(w, items.len())?;
    for s in items {
        w.write_str(s)?;
    }
    Ok(())
}

fn read_strings(r: &mut BinReader<'_>) -> BistreResult<Vec<String>> {
    let n = read_len(r)?;
    let mut out = Vec::with_capacity(n.min(64));
    for _ in 0..n {
        out.push(r.read_string()?);
    }
    Ok(out)
}

fn write_opt_i64(w: &mut BinWriter<'_>, v: Option<i64>) {
    match v {
        Some(n) => {
            w.write_u8(1);
            w.write_i64(n);
        }
        None => w.write_u8(0),
    }
}

fn read_opt_i64(r: &mut BinReader<'_>) -> BistreResult<Option<i64>> {
    match r.read_u8()? {
        0 => Ok(None),
        1 => Ok(Some(r.read_i64()?)),
        _ => Err(decode_err()),
    }
}

const fn sidebar_tab_to_u8(tab: ShellSidebarTab) -> u8 {
    match tab {
        ShellSidebarTab::Chat => 0,
        ShellSidebarTab::Assistant => 1,
    }
}

const fn sidebar_tab_from_u8(v: u8) -> ShellSidebarTab {
    match v {
        1 => ShellSidebarTab::Assistant,
        _ => ShellSidebarTab::Chat,
    }
}

const fn boot_state_to_u8(state: ShellBootState) -> u8 {
    match state {
        ShellBootState::Loading => 0,
        ShellBootState::Ready => 1,
        ShellBootState::Failed => 2,
    }
}

const fn boot_state_from_u8(v: u8) -> ShellBootState {
    match v {
        1 => ShellBootState::Ready,
        2 => ShellBootState::Failed,
        _ => ShellBootState::Loading,
    }
}

fn write_opt_diagnostic(w: &mut BinWriter<'_>, diag: Option<&ShellDiagnostic>) -> BistreResult<()> {
    match diag {
        Some(d) => {
            w.write_u8(1);
            w.write_str(&d.diagnostic_key)?;
            w.write_opt_str(d.detail.as_deref())?;
            w.write_opt_str(d.reason.as_deref())?;
        }
        None => w.write_u8(0),
    }
    Ok(())
}

fn read_opt_diagnostic(r: &mut BinReader<'_>) -> BistreResult<Option<ShellDiagnostic>> {
    match r.read_u8()? {
        0 => Ok(None),
        1 => Ok(Some(ShellDiagnostic {
            diagnostic_key: r.read_string()?,
            detail: r.read_opt_string()?,
            reason: r.read_opt_string()?,
        })),
        _ => Err(decode_err()),
    }
}

fn write_opt_backoff(w: &mut BinWriter<'_>, backoff: Option<&ShellBackoff>) -> BistreResult<()> {
    match backoff {
        Some(b) => {
            w.write_u8(1);
            write_opt_i64(w, b.retry_at_ms);
            w.write_opt_u32(b.attempt);
            w.write_opt_str(b.reason_detail.as_deref())?;
        }
        None => w.write_u8(0),
    }
    Ok(())
}

fn read_opt_backoff(r: &mut BinReader<'_>) -> BistreResult<Option<ShellBackoff>> {
    match r.read_u8()? {
        0 => Ok(None),
        1 => Ok(Some(ShellBackoff {
            retry_at_ms: read_opt_i64(r)?,
            attempt: r.read_opt_u32()?,
            reason_detail: r.read_opt_string()?,
        })),
        _ => Err(decode_err()),
    }
}

fn write_sidebar(w: &mut BinWriter<'_>, s: &ShellSidebarView) -> BistreResult<()> {
    w.write_bool(s.sidebar_open);
    w.write_u8(sidebar_tab_to_u8(s.sidebar_tab));
    w.write_str(&s.filter_query)?;
    write_strings(w, &s.ordered_thread_ids)?;
    write_strings(w, &s.filtered_thread_ids)?;
    write_strings(w, &s.pinned_thread_ids)?;
    write_strings(w, &s.filtered_pinned_node_ids)?;
    write_strings(w, &s.filtered_assistant_ids)?;
    Ok(())
}

fn read_sidebar(r: &mut BinReader<'_>) -> BistreResult<ShellSidebarView> {
    Ok(ShellSidebarView {
        sidebar_open: r.read_bool()?,
        sidebar_tab: sidebar_tab_from_u8(r.read_u8()?),
        filter_query: r.read_string()?,
        ordered_thread_ids: read_strings(r)?,
        filtered_thread_ids: read_strings(r)?,
        pinned_thread_ids: read_strings(r)?,
        filtered_pinned_node_ids: read_strings(r)?,
        filtered_assistant_ids: read_strings(r)?,
    })
}

fn write_composer(w: &mut BinWriter<'_>, c: &ShellComposerReadiness) -> BistreResult<()> {
    w.write_bool(c.has_configured_provider);
    w.write_bool(c.can_submit);
    w.write_bool(c.is_streaming);
    w.write_bool(c.is_switching_thread);
    w.write_str(&c.active_thread_mode)?;
    w.write_u32(c.pending_steering_count);
    w.write_bool(c.has_active_diagnostic);
    w.write_bool(c.has_active_backoff);
    w.write_bool(c.supports_vision);
    w.write_bool(c.supports_tools);
    w.write_bool(c.supports_thinking);
    w.write_opt_u32(c.active_context_limit);
    Ok(())
}

fn read_composer(r: &mut BinReader<'_>) -> BistreResult<ShellComposerReadiness> {
    Ok(ShellComposerReadiness {
        has_configured_provider: r.read_bool()?,
        can_submit: r.read_bool()?,
        is_streaming: r.read_bool()?,
        is_switching_thread: r.read_bool()?,
        active_thread_mode: r.read_string()?,
        pending_steering_count: r.read_u32()?,
        has_active_diagnostic: r.read_bool()?,
        has_active_backoff: r.read_bool()?,
        supports_vision: r.read_bool()?,
        supports_tools: r.read_bool()?,
        supports_thinking: r.read_bool()?,
        active_context_limit: r.read_opt_u32()?,
    })
}

fn write_banner(w: &mut BinWriter<'_>, b: &ShellBannerState) -> BistreResult<()> {
    w.write_u8(boot_state_to_u8(b.boot_state));
    w.write_bool(b.safe_mode);
    w.write_bool(b.low_memory_mode);
    w.write_bool(b.event_stream_disconnected);
    w.write_bool(b.is_active_thread_streaming);
    w.write_u32(b.background_streaming_count);
    w.write_bool(b.has_any_active_run);
    w.write_u32(b.active_run_count);
    write_strings(w, &b.streaming_thread_ids)?;
    write_strings(w, &b.unread_done_thread_ids)?;
    write_opt_diagnostic(w, b.active_diagnostic.as_ref())?;
    write_opt_diagnostic(w, b.settings_diagnostic.as_ref())?;
    write_opt_backoff(w, b.active_backoff.as_ref())?;
    w.write_opt_str(b.pending_crash_report.as_deref())?;
    Ok(())
}

fn read_banner(r: &mut BinReader<'_>) -> BistreResult<ShellBannerState> {
    Ok(ShellBannerState {
        boot_state: boot_state_from_u8(r.read_u8()?),
        safe_mode: r.read_bool()?,
        low_memory_mode: r.read_bool()?,
        event_stream_disconnected: r.read_bool()?,
        is_active_thread_streaming: r.read_bool()?,
        background_streaming_count: r.read_u32()?,
        has_any_active_run: r.read_bool()?,
        active_run_count: r.read_u32()?,
        streaming_thread_ids: read_strings(r)?,
        unread_done_thread_ids: read_strings(r)?,
        active_diagnostic: read_opt_diagnostic(r)?,
        settings_diagnostic: read_opt_diagnostic(r)?,
        active_backoff: read_opt_backoff(r)?,
        pending_crash_report: r.read_opt_string()?,
    })
}

fn write_chrome(w: &mut BinWriter<'_>, c: &ShellChromeState) -> BistreResult<()> {
    w.write_bool(c.settings_open);
    w.write_bool(c.settings_opened_explicitly);
    w.write_str(&c.settings_tab)?;
    w.write_bool(c.workbench_open);
    w.write_str(&c.workbench_tab)?;
    w.write_bool(c.search_panel_open);
    w.write_bool(c.global_search_open);
    w.write_bool(c.command_palette_open);
    w.write_bool(c.pinned_panel_open);
    w.write_bool(c.rewind_menu_open);
    Ok(())
}

fn read_chrome(r: &mut BinReader<'_>) -> BistreResult<ShellChromeState> {
    Ok(ShellChromeState {
        settings_open: r.read_bool()?,
        settings_opened_explicitly: r.read_bool()?,
        settings_tab: r.read_string()?,
        workbench_open: r.read_bool()?,
        workbench_tab: r.read_string()?,
        search_panel_open: r.read_bool()?,
        global_search_open: r.read_bool()?,
        command_palette_open: r.read_bool()?,
        pinned_panel_open: r.read_bool()?,
        rewind_menu_open: r.read_bool()?,
    })
}

fn write_snapshot_body(w: &mut BinWriter<'_>, s: &ShellStateSnapshot) -> BistreResult<()> {
    w.write_u32(s.schema_version);
    w.write_u64(s.revision);
    w.write_opt_str(s.active_thread_id.as_deref())?;
    w.write_str(&s.active_assistant_id)?;
    w.write_opt_str(s.active_provider_id.as_deref())?;
    w.write_str(&s.active_model_id)?;
    w.write_u32(s.ready_provider_count);
    w.write_bool(s.has_configured_provider);
    w.write_str(&s.active_thread_mode)?;
    w.write_i64(s.active_thread_spend_micros);
    w.write_bool(s.mask_window_title);
    w.write_bool(s.reduce_motion);
    write_sidebar(w, &s.sidebar)?;
    write_composer(w, &s.composer)?;
    write_banner(w, &s.banner)?;
    write_chrome(w, &s.chrome)?;
    Ok(())
}

fn read_snapshot_body(r: &mut BinReader<'_>) -> BistreResult<ShellStateSnapshot> {
    Ok(ShellStateSnapshot {
        schema_version: r.read_u32()?,
        revision: r.read_u64()?,
        active_thread_id: r.read_opt_string()?,
        active_assistant_id: r.read_string()?,
        active_provider_id: r.read_opt_string()?,
        active_model_id: r.read_string()?,
        ready_provider_count: r.read_u32()?,
        has_configured_provider: r.read_bool()?,
        active_thread_mode: r.read_string()?,
        active_thread_spend_micros: r.read_i64()?,
        mask_window_title: r.read_bool()?,
        reduce_motion: r.read_bool()?,
        sidebar: read_sidebar(r)?,
        composer: read_composer(r)?,
        banner: read_banner(r)?,
        chrome: read_chrome(r)?,
    })
}

/// Encodes a [`ShellStateSnapshot`] into compact little-endian binary bytes.
pub fn encode_shell_state_snapshot(snap: &ShellStateSnapshot) -> BistreResult<Vec<u8>> {
    let mut out = Vec::with_capacity(256);
    let mut w = BinWriter::new(&mut out);
    w.write_u8(BIN_WIRE_VERSION);
    write_snapshot_body(&mut w, snap)?;
    Ok(out)
}

/// Decodes a [`ShellStateSnapshot`] from compact little-endian binary bytes.
pub fn decode_shell_state_snapshot(bytes: &[u8]) -> BistreResult<ShellStateSnapshot> {
    let mut r = BinReader::new(bytes);
    if r.read_u8()? != BIN_WIRE_VERSION {
        return Err(decode_err());
    }
    let snap = read_snapshot_body(&mut r)?;
    r.finish()?;
    Ok(snap)
}

/// Encodes a [`ShellStateDelta`] into compact little-endian binary bytes.
pub fn encode_shell_state_delta(delta: &ShellStateDelta) -> BistreResult<Vec<u8>> {
    let mut out = Vec::with_capacity(272);
    let mut w = BinWriter::new(&mut out);
    w.write_u8(BIN_WIRE_VERSION);
    w.write_u32(delta.schema_version);
    w.write_u64(delta.revision);
    w.write_u32(delta.changed_slices);
    write_snapshot_body(&mut w, &delta.snapshot)?;
    Ok(out)
}

/// Decodes a [`ShellStateDelta`] from compact little-endian binary bytes.
pub fn decode_shell_state_delta(bytes: &[u8]) -> BistreResult<ShellStateDelta> {
    let mut r = BinReader::new(bytes);
    if r.read_u8()? != BIN_WIRE_VERSION {
        return Err(decode_err());
    }
    let schema_version = r.read_u32()?;
    let revision = r.read_u64()?;
    let changed_slices = r.read_u32()?;
    let snapshot = read_snapshot_body(&mut r)?;
    r.finish()?;
    Ok(ShellStateDelta {
        schema_version,
        revision,
        changed_slices,
        snapshot,
    })
}
