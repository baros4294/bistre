//! Compact little-endian binary wire codec for UI-local [`ShellCommand`] intents.
//! Eliminates `jsonEncode` in Dart and `serde_json::from_str::<ShellCommand>` in Rust FFI.

use crate::binary_ipc::{BinReader, BinWriter};
use crate::{BistreError, BistreResult, DiagnosticKey};

use super::{
    ShellBootState, ShellCommand, ShellDiagnosticScope, ShellModelCapabilityInput, ShellSidebarTab,
};

const CMD_WIRE_VERSION: u8 = 1;

const CMD_SET_ACTIVE_THREAD: u8 = 1;
const CMD_SET_SWITCHING_THREAD: u8 = 2;
const CMD_SET_BOOT_STATE: u8 = 3;
const CMD_SET_CRASH_REPORT: u8 = 4;
const CMD_SET_DIAGNOSTIC: u8 = 5;
const CMD_CLEAR_DIAGNOSTIC: u8 = 6;
const CMD_SET_BACKOFF: u8 = 7;
const CMD_CLEAR_BACKOFF: u8 = 8;
const CMD_SET_SIDEBAR_FILTER: u8 = 9;
const CMD_SET_SIDEBAR_TAB: u8 = 10;
const CMD_SET_SIDEBAR_OPEN: u8 = 11;
const CMD_SET_CHROME_PANEL: u8 = 12;
const CMD_SET_MODEL_CAPABILITIES: u8 = 13;
const CMD_CLEAR_THREAD_DATA: u8 = 14;

fn decode_err() -> BistreError {
    BistreError::with_detail(DiagnosticKey::InvalidInput, "shell_state_bin")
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

const fn diag_scope_to_u8(scope: ShellDiagnosticScope) -> u8 {
    match scope {
        ShellDiagnosticScope::Thread => 0,
        ShellDiagnosticScope::Global => 1,
        ShellDiagnosticScope::Settings => 2,
    }
}

fn diag_scope_from_u8(v: u8) -> BistreResult<ShellDiagnosticScope> {
    match v {
        0 => Ok(ShellDiagnosticScope::Thread),
        1 => Ok(ShellDiagnosticScope::Global),
        2 => Ok(ShellDiagnosticScope::Settings),
        _ => Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "shell_state_bin",
        )),
    }
}

/// Encodes a UI-local [`ShellCommand`] into a compact little-endian binary frame.
pub fn encode_shell_command(cmd: &ShellCommand) -> BistreResult<Vec<u8>> {
    let mut out = Vec::with_capacity(64);
    let mut w = BinWriter::new(&mut out);
    w.write_u8(CMD_WIRE_VERSION);
    write_shell_command_body(&mut w, cmd)?;
    Ok(out)
}

fn write_shell_command_body(w: &mut BinWriter<'_>, cmd: &ShellCommand) -> BistreResult<()> {
    match cmd {
        ShellCommand::SetActiveThread {
            thread_id,
            switching,
        } => {
            w.write_u8(CMD_SET_ACTIVE_THREAD);
            w.write_opt_str(thread_id.as_deref())?;
            w.write_bool(*switching);
        }
        ShellCommand::SetSwitchingThread { switching } => {
            w.write_u8(CMD_SET_SWITCHING_THREAD);
            w.write_bool(*switching);
        }
        ShellCommand::SetBootState {
            boot_state,
            safe_mode,
            low_memory_mode,
        } => {
            w.write_u8(CMD_SET_BOOT_STATE);
            w.write_u8(boot_state_to_u8(*boot_state));
            w.write_opt_bool(*safe_mode);
            w.write_opt_bool(*low_memory_mode);
        }
        ShellCommand::SetCrashReport { report } => {
            w.write_u8(CMD_SET_CRASH_REPORT);
            w.write_opt_str(report.as_deref())?;
        }
        ShellCommand::SetDiagnostic {
            scope,
            thread_id,
            raw_error,
            explicit_detail,
            explicit_reason,
        } => {
            w.write_u8(CMD_SET_DIAGNOSTIC);
            w.write_u8(diag_scope_to_u8(*scope));
            w.write_opt_str(thread_id.as_deref())?;
            w.write_str(raw_error)?;
            w.write_opt_str(explicit_detail.as_deref())?;
            w.write_opt_str(explicit_reason.as_deref())?;
        }
        ShellCommand::ClearDiagnostic { scope, thread_id } => {
            w.write_u8(CMD_CLEAR_DIAGNOSTIC);
            w.write_u8(diag_scope_to_u8(*scope));
            w.write_opt_str(thread_id.as_deref())?;
        }
        ShellCommand::SetBackoff {
            thread_id,
            retry_at_ms,
            attempt,
            reason_detail,
        } => {
            w.write_u8(CMD_SET_BACKOFF);
            w.write_str(thread_id)?;
            w.write_opt_i64(*retry_at_ms);
            w.write_opt_u32(*attempt);
            w.write_opt_str(reason_detail.as_deref())?;
        }
        ShellCommand::ClearBackoff { thread_id } => {
            w.write_u8(CMD_CLEAR_BACKOFF);
            w.write_str(thread_id)?;
        }
        other => write_ui_command_body(w, other)?,
    }
    Ok(())
}

fn write_ui_command_body(w: &mut BinWriter<'_>, cmd: &ShellCommand) -> BistreResult<()> {
    match cmd {
        ShellCommand::SetSidebarFilter { query } => {
            w.write_u8(CMD_SET_SIDEBAR_FILTER);
            w.write_str(query)?;
        }
        ShellCommand::SetSidebarTab { tab } => {
            w.write_u8(CMD_SET_SIDEBAR_TAB);
            w.write_u8(sidebar_tab_to_u8(*tab));
        }
        ShellCommand::SetSidebarOpen { open } => {
            w.write_u8(CMD_SET_SIDEBAR_OPEN);
            w.write_bool(*open);
        }
        ShellCommand::SetChromePanel {
            settings_open,
            settings_opened_explicitly,
            settings_tab,
            workbench_open,
            workbench_tab,
            search_panel_open,
            global_search_open,
            command_palette_open,
            pinned_panel_open,
            rewind_menu_open,
        } => {
            w.write_u8(CMD_SET_CHROME_PANEL);
            w.write_opt_bool(*settings_open);
            w.write_opt_bool(*settings_opened_explicitly);
            w.write_opt_str(settings_tab.as_deref())?;
            w.write_opt_bool(*workbench_open);
            w.write_opt_str(workbench_tab.as_deref())?;
            w.write_opt_bool(*search_panel_open);
            w.write_opt_bool(*global_search_open);
            w.write_opt_bool(*command_palette_open);
            w.write_opt_bool(*pinned_panel_open);
            w.write_opt_bool(*rewind_menu_open);
        }
        ShellCommand::SetModelCapabilities { capabilities } => {
            w.write_u8(CMD_SET_MODEL_CAPABILITIES);
            w.write_str(&capabilities.provider_id)?;
            w.write_str(&capabilities.model_id)?;
            w.write_opt_u32(capabilities.context_limit);
            w.write_bool(capabilities.supports_vision);
            w.write_bool(capabilities.supports_tools);
            w.write_bool(capabilities.supports_thinking);
        }
        ShellCommand::ClearThreadData { thread_id } => {
            w.write_u8(CMD_CLEAR_THREAD_DATA);
            w.write_str(thread_id)?;
        }
        _ => return Err(decode_err()),
    }
    Ok(())
}

/// Decodes a compact little-endian binary UI intent frame into a [`ShellCommand`].
pub fn decode_shell_command(bytes: &[u8]) -> BistreResult<ShellCommand> {
    let mut r = BinReader::new(bytes);
    if r.read_u8()? != CMD_WIRE_VERSION {
        return Err(decode_err());
    }
    let op = r.read_u8()?;
    let cmd = match op {
        CMD_SET_ACTIVE_THREAD => ShellCommand::SetActiveThread {
            thread_id: r.read_opt_string()?,
            switching: r.read_bool()?,
        },
        CMD_SET_SWITCHING_THREAD => ShellCommand::SetSwitchingThread {
            switching: r.read_bool()?,
        },
        CMD_SET_BOOT_STATE => ShellCommand::SetBootState {
            boot_state: boot_state_from_u8(r.read_u8()?),
            safe_mode: r.read_opt_bool()?,
            low_memory_mode: r.read_opt_bool()?,
        },
        CMD_SET_CRASH_REPORT => ShellCommand::SetCrashReport {
            report: r.read_opt_string()?,
        },
        CMD_SET_DIAGNOSTIC => ShellCommand::SetDiagnostic {
            scope: diag_scope_from_u8(r.read_u8()?)?,
            thread_id: r.read_opt_string()?,
            raw_error: r.read_string()?,
            explicit_detail: r.read_opt_string()?,
            explicit_reason: r.read_opt_string()?,
        },
        CMD_CLEAR_DIAGNOSTIC => ShellCommand::ClearDiagnostic {
            scope: diag_scope_from_u8(r.read_u8()?)?,
            thread_id: r.read_opt_string()?,
        },
        CMD_SET_BACKOFF => ShellCommand::SetBackoff {
            thread_id: r.read_string()?,
            retry_at_ms: r.read_opt_i64()?,
            attempt: r.read_opt_u32()?,
            reason_detail: r.read_opt_string()?,
        },
        CMD_CLEAR_BACKOFF => ShellCommand::ClearBackoff {
            thread_id: r.read_string()?,
        },
        other => read_ui_command_body(&mut r, other)?,
    };
    r.finish()?;
    Ok(cmd)
}

fn read_ui_command_body(r: &mut BinReader<'_>, op: u8) -> BistreResult<ShellCommand> {
    match op {
        CMD_SET_SIDEBAR_FILTER => Ok(ShellCommand::SetSidebarFilter {
            query: r.read_string()?,
        }),
        CMD_SET_SIDEBAR_TAB => Ok(ShellCommand::SetSidebarTab {
            tab: sidebar_tab_from_u8(r.read_u8()?),
        }),
        CMD_SET_SIDEBAR_OPEN => Ok(ShellCommand::SetSidebarOpen {
            open: r.read_bool()?,
        }),
        CMD_SET_CHROME_PANEL => Ok(ShellCommand::SetChromePanel {
            settings_open: r.read_opt_bool()?,
            settings_opened_explicitly: r.read_opt_bool()?,
            settings_tab: r.read_opt_string()?,
            workbench_open: r.read_opt_bool()?,
            workbench_tab: r.read_opt_string()?,
            search_panel_open: r.read_opt_bool()?,
            global_search_open: r.read_opt_bool()?,
            command_palette_open: r.read_opt_bool()?,
            pinned_panel_open: r.read_opt_bool()?,
            rewind_menu_open: r.read_opt_bool()?,
        }),
        CMD_SET_MODEL_CAPABILITIES => Ok(ShellCommand::SetModelCapabilities {
            capabilities: ShellModelCapabilityInput {
                provider_id: r.read_string()?,
                model_id: r.read_string()?,
                context_limit: r.read_opt_u32()?,
                supports_vision: r.read_bool()?,
                supports_tools: r.read_bool()?,
                supports_thinking: r.read_bool()?,
            },
        }),
        CMD_CLEAR_THREAD_DATA => Ok(ShellCommand::ClearThreadData {
            thread_id: r.read_string()?,
        }),
        _ => Err(decode_err()),
    }
}
