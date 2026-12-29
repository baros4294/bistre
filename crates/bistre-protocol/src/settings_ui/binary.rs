//! Compact little-endian binary wire codec for [`SettingsProjection`] and
//! [`SettingMutationResult`]. Eliminates UI-isolate JSON decoding for settings.

use crate::binary_ipc::{BinReader, BinWriter, WireErr, WireResult, frame_len_err};
use crate::{BistreError, BistreResult, DiagnosticKey};

use super::binary_records::{read_app_settings, write_app_settings};
pub(crate) use super::binary_records::{read_ui_prefs, write_ui_prefs};
use super::{
    ChoicePresentation, ControlChoice, ControlSpec, SettingId, SettingMutationResult,
    SettingPlatform, SettingRow, SettingSection, SettingTabId, SettingsProjection, UiPrefsRecord,
};

const BIN_WIRE_VERSION: u8 = 1;

#[cold]
#[inline(never)]
fn decode_err() -> BistreError {
    BistreError::with_detail(DiagnosticKey::InvalidInput, "settings_projection_bin")
}

const fn tab_to_u8(t: SettingTabId) -> u8 {
    match t {
        SettingTabId::General => 0,
        SettingTabId::Appearance => 1,
        SettingTabId::DefaultModels => 2,
        SettingTabId::Trust => 3,
        SettingTabId::Agent => 4,
        SettingTabId::Data => 5,
        SettingTabId::Unknown => 6,
    }
}

const fn tab_from_u8(v: u8) -> SettingTabId {
    match v {
        0 => SettingTabId::General,
        1 => SettingTabId::Appearance,
        2 => SettingTabId::DefaultModels,
        3 => SettingTabId::Trust,
        4 => SettingTabId::Agent,
        5 => SettingTabId::Data,
        _ => SettingTabId::Unknown,
    }
}

const fn platform_to_u8(p: SettingPlatform) -> u8 {
    match p {
        SettingPlatform::Desktop => 0,
        SettingPlatform::DesktopNonWayland => 1,
        SettingPlatform::Windows => 2,
        SettingPlatform::Android => 3,
        SettingPlatform::DesktopOrAndroid => 4,
        SettingPlatform::All => 5,
    }
}

const fn platform_from_u8(v: u8) -> WireResult<SettingPlatform> {
    match v {
        0 => Ok(SettingPlatform::Desktop),
        1 => Ok(SettingPlatform::DesktopNonWayland),
        2 => Ok(SettingPlatform::Windows),
        3 => Ok(SettingPlatform::Android),
        4 => Ok(SettingPlatform::DesktopOrAndroid),
        5 => Ok(SettingPlatform::All),
        _ => Err(WireErr),
    }
}

const fn pres_to_u8(p: ChoicePresentation) -> u8 {
    match p {
        ChoicePresentation::Segmented => 0,
        ChoicePresentation::OptionList => 1,
        ChoicePresentation::Dropdown => 2,
        ChoicePresentation::SearchableDropdown => 3,
    }
}

const fn pres_from_u8(v: u8) -> WireResult<ChoicePresentation> {
    match v {
        0 => Ok(ChoicePresentation::Segmented),
        1 => Ok(ChoicePresentation::OptionList),
        2 => Ok(ChoicePresentation::Dropdown),
        3 => Ok(ChoicePresentation::SearchableDropdown),
        _ => Err(WireErr),
    }
}

fn write_control(w: &mut BinWriter<'_>, ctrl: &ControlSpec) -> WireResult<()> {
    match ctrl {
        ControlSpec::Toggle { value } => {
            w.write_u8(0);
            w.write_bool(*value);
        }
        ControlSpec::SegmentedChoice {
            value,
            choices,
            presentation,
        } => {
            w.write_u8(1);
            w.str(value)?;
            w.write_u8(pres_to_u8(*presentation));
            w.slice(choices, |w, c| {
                w.str(&c.value)?;
                w.str(&c.label_key)?;
                w.opt_str(c.literal_label.as_deref())?;
                w.opt_str(c.icon.as_deref())?;
                w.strings(&c.search_terms)
            })?;
        }
        ControlSpec::Slider {
            value,
            min,
            max,
            step,
            default_value,
            unit_key,
            scale_divisor,
        } => {
            w.write_u8(2);
            w.write_i64(*value);
            w.write_i64(*min);
            w.write_i64(*max);
            w.write_i64(*step);
            w.write_i64(*default_value);
            w.opt_str(unit_key.as_deref())?;
            w.write_opt_i64(*scale_divisor);
        }
        ControlSpec::Text {
            value,
            placeholder_key,
            secret,
            technical_ltr,
        } => {
            w.write_u8(3);
            w.str(value)?;
            w.opt_str(placeholder_key.as_deref())?;
            w.write_bool(*secret);
            w.write_bool(*technical_ltr);
        }
        ControlSpec::Action {
            action_id,
            label_key,
            destructive,
        } => {
            w.write_u8(4);
            w.str(action_id)?;
            w.str(label_key)?;
            w.write_bool(*destructive);
        }
    }
    Ok(())
}

fn read_control(r: &mut BinReader<'_>) -> WireResult<ControlSpec> {
    match r.u8()? {
        0 => Ok(ControlSpec::Toggle { value: r.bool()? }),
        1 => {
            let value = r.string()?;
            let presentation = pres_from_u8(r.u8()?)?;
            let choices = r.vec_capped(32, |r| {
                Ok(ControlChoice {
                    value: r.string()?,
                    label_key: r.string()?,
                    literal_label: r.opt_string()?,
                    icon: r.opt_string()?,
                    search_terms: r.strings()?,
                })
            })?;
            Ok(ControlSpec::SegmentedChoice {
                value,
                choices,
                presentation,
            })
        }
        2 => Ok(ControlSpec::Slider {
            value: r.i64()?,
            min: r.i64()?,
            max: r.i64()?,
            step: r.i64()?,
            default_value: r.i64()?,
            unit_key: r.opt_string()?,
            scale_divisor: r.opt_i64()?,
        }),
        3 => Ok(ControlSpec::Text {
            value: r.string()?,
            placeholder_key: r.opt_string()?,
            secret: r.bool()?,
            technical_ltr: r.bool()?,
        }),
        4 => Ok(ControlSpec::Action {
            action_id: r.string()?,
            label_key: r.string()?,
            destructive: r.bool()?,
        }),
        _ => Err(WireErr),
    }
}

fn write_projection_body(w: &mut BinWriter<'_>, proj: &SettingsProjection) -> WireResult<()> {
    w.write_u32(proj.schema_version);
    w.slice(&proj.sections, |w, sec| {
        w.str(&sec.id)?;
        w.write_u8(tab_to_u8(sec.tab));
        w.str(&sec.title_key)?;
        w.slice(&sec.rows, |w, row| {
            w.str(row.id.as_str())?;
            w.str(&row.anchor_key)?;
            w.write_u8(tab_to_u8(row.tab));
            w.str(&row.section_id)?;
            w.str(&row.label_key)?;
            w.opt_str(row.description_key.as_deref())?;
            w.write_u8(platform_to_u8(row.platform));
            write_control(w, &row.control)?;
            w.opt_str(row.slash_verb.as_deref())
        })
    })
}

fn read_projection_body(r: &mut BinReader<'_>) -> WireResult<SettingsProjection> {
    let schema_version = r.u32()?;
    let sections = r.vec_capped(32, |r| {
        let id = r.string()?;
        let tab = tab_from_u8(r.u8()?);
        let title_key = r.string()?;
        let rows = r.vec_capped(64, |r| {
            Ok(SettingRow {
                id: SettingId::from_str_key(r.str()?),
                anchor_key: r.string()?,
                tab: tab_from_u8(r.u8()?),
                section_id: r.string()?,
                label_key: r.string()?,
                description_key: r.opt_string()?,
                platform: platform_from_u8(r.u8()?)?,
                control: read_control(r)?,
                slash_verb: r.opt_string()?,
            })
        })?;
        Ok(SettingSection {
            id,
            tab,
            title_key,
            rows,
        })
    })?;
    Ok(SettingsProjection {
        schema_version,
        sections,
    })
}

/// Encodes a [`SettingsProjection`] into compact little-endian binary bytes.
pub fn encode_settings_projection(proj: &SettingsProjection) -> BistreResult<Vec<u8>> {
    let mut out = Vec::with_capacity(512);
    let mut w = BinWriter::new(&mut out);
    w.write_u8(BIN_WIRE_VERSION);
    write_projection_body(&mut w, proj).map_err(|_| frame_len_err())?;
    Ok(out)
}

fn decode_settings_projection_wire(bytes: &[u8]) -> WireResult<SettingsProjection> {
    let mut r = BinReader::new(bytes);
    if r.u8()? != BIN_WIRE_VERSION {
        return Err(WireErr);
    }
    let proj = read_projection_body(&mut r)?;
    r.finish_ok()?;
    Ok(proj)
}

/// Decodes a [`SettingsProjection`] from compact little-endian binary bytes.
pub fn decode_settings_projection(bytes: &[u8]) -> BistreResult<SettingsProjection> {
    decode_settings_projection_wire(bytes).map_err(|_| decode_err())
}

/// Encodes a [`SettingMutationResult`] (settings, parsed UI prefs, and projection) into binary bytes.
pub fn encode_setting_mutation_result(res: &SettingMutationResult) -> BistreResult<Vec<u8>> {
    let mut out = Vec::with_capacity(1024);
    let mut w = BinWriter::new(&mut out);
    let ui_prefs = UiPrefsRecord::from_json(Some(&res.ui_prefs_json));
    w.write_u8(BIN_WIRE_VERSION);
    write_app_settings(&mut w, &res.settings)
        .and_then(|()| write_ui_prefs(&mut w, &ui_prefs))
        .and_then(|()| write_projection_body(&mut w, &res.projection))
        .map_err(|_| frame_len_err())?;
    Ok(out)
}

fn decode_setting_mutation_result_wire(bytes: &[u8]) -> WireResult<SettingMutationResult> {
    let mut r = BinReader::new(bytes);
    if r.u8()? != BIN_WIRE_VERSION {
        return Err(WireErr);
    }
    let settings = read_app_settings(&mut r)?;
    let ui_prefs = read_ui_prefs(&mut r)?;
    let projection = read_projection_body(&mut r)?;
    r.finish_ok()?;
    Ok(SettingMutationResult {
        settings,
        ui_prefs_json: ui_prefs.to_json_string(),
        projection,
    })
}

/// Decodes a [`SettingMutationResult`] from compact little-endian binary bytes.
pub fn decode_setting_mutation_result(bytes: &[u8]) -> BistreResult<SettingMutationResult> {
    decode_setting_mutation_result_wire(bytes).map_err(|_| decode_err())
}
