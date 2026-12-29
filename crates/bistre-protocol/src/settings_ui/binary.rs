//! Compact little-endian binary wire codec for [`SettingsProjection`] and
//! [`SettingMutationResult`]. Eliminates UI-isolate JSON decoding for settings.

use crate::binary_ipc::{BinReader, BinWriter, MAX_BINARY_ARRAY_ITEMS};
use crate::{BistreError, BistreResult, DiagnosticKey};

use super::binary_records::{read_app_settings, write_app_settings};
pub(crate) use super::binary_records::{read_ui_prefs, write_ui_prefs};
use super::{
    ChoicePresentation, ControlChoice, ControlSpec, SettingId, SettingMutationResult,
    SettingPlatform, SettingRow, SettingSection, SettingTabId, SettingsProjection, UiPrefsRecord,
};

const BIN_WIRE_VERSION: u8 = 1;

fn decode_err() -> BistreError {
    BistreError::with_detail(DiagnosticKey::InvalidInput, "settings_projection_bin")
}

pub(super) fn read_len(r: &mut BinReader<'_>) -> BistreResult<usize> {
    let n = usize::try_from(r.read_u32()?).map_err(|_| decode_err())?;
    if n > MAX_BINARY_ARRAY_ITEMS {
        return Err(decode_err());
    }
    Ok(n)
}

pub(super) fn write_len(w: &mut BinWriter<'_>, len: usize) -> BistreResult<()> {
    let n = u32::try_from(len).map_err(|_| decode_err())?;
    w.write_u32(n);
    Ok(())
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

fn platform_from_u8(v: u8) -> BistreResult<SettingPlatform> {
    match v {
        0 => Ok(SettingPlatform::Desktop),
        1 => Ok(SettingPlatform::DesktopNonWayland),
        2 => Ok(SettingPlatform::Windows),
        3 => Ok(SettingPlatform::Android),
        4 => Ok(SettingPlatform::DesktopOrAndroid),
        5 => Ok(SettingPlatform::All),
        _ => Err(decode_err()),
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

fn pres_from_u8(v: u8) -> BistreResult<ChoicePresentation> {
    match v {
        0 => Ok(ChoicePresentation::Segmented),
        1 => Ok(ChoicePresentation::OptionList),
        2 => Ok(ChoicePresentation::Dropdown),
        3 => Ok(ChoicePresentation::SearchableDropdown),
        _ => Err(decode_err()),
    }
}

pub(super) fn write_opt_i64(w: &mut BinWriter<'_>, v: Option<i64>) {
    match v {
        Some(n) => {
            w.write_u8(1);
            w.write_i64(n);
        }
        None => w.write_u8(0),
    }
}

pub(super) fn read_opt_i64(r: &mut BinReader<'_>) -> BistreResult<Option<i64>> {
    match r.read_u8()? {
        0 => Ok(None),
        1 => Ok(Some(r.read_i64()?)),
        _ => Err(decode_err()),
    }
}

fn write_control(w: &mut BinWriter<'_>, ctrl: &ControlSpec) -> BistreResult<()> {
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
            w.write_str(value)?;
            w.write_u8(pres_to_u8(*presentation));
            write_len(w, choices.len())?;
            for c in choices {
                w.write_str(&c.value)?;
                w.write_str(&c.label_key)?;
                w.write_opt_str(c.literal_label.as_deref())?;
                w.write_opt_str(c.icon.as_deref())?;
                write_len(w, c.search_terms.len())?;
                for term in &c.search_terms {
                    w.write_str(term)?;
                }
            }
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
            w.write_opt_str(unit_key.as_deref())?;
            write_opt_i64(w, *scale_divisor);
        }
        ControlSpec::Text {
            value,
            placeholder_key,
            secret,
            technical_ltr,
        } => {
            w.write_u8(3);
            w.write_str(value)?;
            w.write_opt_str(placeholder_key.as_deref())?;
            w.write_bool(*secret);
            w.write_bool(*technical_ltr);
        }
        ControlSpec::Action {
            action_id,
            label_key,
            destructive,
        } => {
            w.write_u8(4);
            w.write_str(action_id)?;
            w.write_str(label_key)?;
            w.write_bool(*destructive);
        }
    }
    Ok(())
}

fn read_control(r: &mut BinReader<'_>) -> BistreResult<ControlSpec> {
    match r.read_u8()? {
        0 => Ok(ControlSpec::Toggle {
            value: r.read_bool()?,
        }),
        1 => {
            let value = r.read_string()?;
            let presentation = pres_from_u8(r.read_u8()?)?;
            let n = read_len(r)?;
            let mut choices = Vec::with_capacity(n.min(32));
            for _ in 0..n {
                let value = r.read_string()?;
                let label_key = r.read_string()?;
                let literal_label = r.read_opt_string()?;
                let icon = r.read_opt_string()?;
                let m = read_len(r)?;
                let mut search_terms = Vec::with_capacity(m.min(16));
                for _ in 0..m {
                    search_terms.push(r.read_string()?);
                }
                choices.push(ControlChoice {
                    value,
                    label_key,
                    literal_label,
                    icon,
                    search_terms,
                });
            }
            Ok(ControlSpec::SegmentedChoice {
                value,
                choices,
                presentation,
            })
        }
        2 => Ok(ControlSpec::Slider {
            value: r.read_i64()?,
            min: r.read_i64()?,
            max: r.read_i64()?,
            step: r.read_i64()?,
            default_value: r.read_i64()?,
            unit_key: r.read_opt_string()?,
            scale_divisor: read_opt_i64(r)?,
        }),
        3 => Ok(ControlSpec::Text {
            value: r.read_string()?,
            placeholder_key: r.read_opt_string()?,
            secret: r.read_bool()?,
            technical_ltr: r.read_bool()?,
        }),
        4 => Ok(ControlSpec::Action {
            action_id: r.read_string()?,
            label_key: r.read_string()?,
            destructive: r.read_bool()?,
        }),
        _ => Err(decode_err()),
    }
}

fn write_projection_body(w: &mut BinWriter<'_>, proj: &SettingsProjection) -> BistreResult<()> {
    w.write_u32(proj.schema_version);
    write_len(w, proj.sections.len())?;
    for sec in &proj.sections {
        w.write_str(&sec.id)?;
        w.write_u8(tab_to_u8(sec.tab));
        w.write_str(&sec.title_key)?;
        write_len(w, sec.rows.len())?;
        for row in &sec.rows {
            w.write_str(row.id.as_str())?;
            w.write_str(&row.anchor_key)?;
            w.write_u8(tab_to_u8(row.tab));
            w.write_str(&row.section_id)?;
            w.write_str(&row.label_key)?;
            w.write_opt_str(row.description_key.as_deref())?;
            w.write_u8(platform_to_u8(row.platform));
            write_control(w, &row.control)?;
            w.write_opt_str(row.slash_verb.as_deref())?;
        }
    }
    Ok(())
}

fn read_projection_body(r: &mut BinReader<'_>) -> BistreResult<SettingsProjection> {
    let schema_version = r.read_u32()?;
    let sec_len = read_len(r)?;
    let mut sections = Vec::with_capacity(sec_len.min(32));
    for _ in 0..sec_len {
        let id = r.read_string()?;
        let tab = tab_from_u8(r.read_u8()?);
        let title_key = r.read_string()?;
        let row_len = read_len(r)?;
        let mut rows = Vec::with_capacity(row_len.min(64));
        for _ in 0..row_len {
            rows.push(SettingRow {
                id: SettingId::from_str_key(r.read_str()?),
                anchor_key: r.read_string()?,
                tab: tab_from_u8(r.read_u8()?),
                section_id: r.read_string()?,
                label_key: r.read_string()?,
                description_key: r.read_opt_string()?,
                platform: platform_from_u8(r.read_u8()?)?,
                control: read_control(r)?,
                slash_verb: r.read_opt_string()?,
            });
        }
        sections.push(SettingSection {
            id,
            tab,
            title_key,
            rows,
        });
    }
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
    write_projection_body(&mut w, proj)?;
    Ok(out)
}

/// Decodes a [`SettingsProjection`] from compact little-endian binary bytes.
pub fn decode_settings_projection(bytes: &[u8]) -> BistreResult<SettingsProjection> {
    let mut r = BinReader::new(bytes);
    if r.read_u8()? != BIN_WIRE_VERSION {
        return Err(decode_err());
    }
    let proj = read_projection_body(&mut r)?;
    r.finish()?;
    Ok(proj)
}

/// Encodes a [`SettingMutationResult`] (settings, parsed UI prefs, and projection) into binary bytes.
pub fn encode_setting_mutation_result(res: &SettingMutationResult) -> BistreResult<Vec<u8>> {
    let mut out = Vec::with_capacity(1024);
    let mut w = BinWriter::new(&mut out);
    w.write_u8(BIN_WIRE_VERSION);
    write_app_settings(&mut w, &res.settings)?;
    let ui_prefs = UiPrefsRecord::from_json(Some(&res.ui_prefs_json));
    write_ui_prefs(&mut w, &ui_prefs)?;
    write_projection_body(&mut w, &res.projection)?;
    Ok(out)
}

/// Decodes a [`SettingMutationResult`] from compact little-endian binary bytes.
pub fn decode_setting_mutation_result(bytes: &[u8]) -> BistreResult<SettingMutationResult> {
    let mut r = BinReader::new(bytes);
    if r.read_u8()? != BIN_WIRE_VERSION {
        return Err(decode_err());
    }
    let settings = read_app_settings(&mut r)?;
    let ui_prefs = read_ui_prefs(&mut r)?;
    let projection = read_projection_body(&mut r)?;
    r.finish()?;
    Ok(SettingMutationResult {
        settings,
        ui_prefs_json: ui_prefs.to_json_string(),
        projection,
    })
}
