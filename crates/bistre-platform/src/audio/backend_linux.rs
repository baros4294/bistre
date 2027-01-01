//! Native Linux desktop audio backend using runtime `dlopen` against
//! `libpulse-simple.so.0` (`PulseAudio` and `PipeWire` `pipewire-pulse`) with
//! direct `libasound.so.2` (ALSA) fallback. Zero hard link dependencies so
//! headless Linux systems load `libbistre_ffi.so` cleanly.

use std::ffi::{CStr, c_void};

use super::backend_linux_alsa::{alsa_lib, open_alsa_capture, play_via_alsa};
use super::backend_linux_pulse::{open_pulse_capture, play_via_pulse, pulse_lib};
use super::pcm::{PcmFormat, PcmSampleKind, convert_pcm};
use super::{AudioBackend, AudioDeviceInfo, AudioDeviceKind, AudioError, CaptureStream};

#[expect(unsafe_code, reason = "Dynamic symbol lookup via libc::dlsym.")]
pub(super) unsafe fn load_sym<T: Copy>(handle: *mut c_void, name: &CStr) -> Option<T> {
    // SAFETY: `handle` is a valid dlopen handle and `name` is a NUL-terminated C string.
    let ptr = unsafe { libc::dlsym(handle, name.as_ptr()) };
    if ptr.is_null() {
        return None;
    }
    // SAFETY: Caller specifies the exact C ABI function pointer type matching `name`.
    Some(unsafe { core::mem::transmute_copy::<*mut c_void, T>(&ptr) })
}

use std::io::Read as _;

fn parse_proc_asound_cards() -> Vec<AudioDeviceInfo> {
    let Ok(file) = std::fs::File::open("/proc/asound/cards") else {
        return Vec::new();
    };
    let mut text = String::new();
    if file.take(64 * 1024).read_to_string(&mut text).is_err() {
        return Vec::new();
    }
    let mut devices = Vec::new();
    for line in text.lines() {
        let trimmed = line.trim_start();
        let Some((idx_str, rest)) = trimmed.split_once(" [") else {
            continue;
        };
        if idx_str.parse::<u32>().is_err() {
            continue;
        }
        let label = rest.split_once(" - ").map_or(rest, |(_, name)| name).trim();
        let is_default = devices.is_empty();
        devices.push(AudioDeviceInfo {
            id: format!("alsa:{idx_str}:out"),
            name: label.to_owned(),
            kind: AudioDeviceKind::Output,
            is_default,
        });
        devices.push(AudioDeviceInfo {
            id: format!("alsa:{idx_str}:in"),
            name: label.to_owned(),
            kind: AudioDeviceKind::Input,
            is_default,
        });
    }
    devices
}

/// Native Linux audio backend (PulseAudio/PipeWire via `libpulse-simple.so.0` + ALSA `libasound.so.2`).
#[derive(Debug, Default)]
pub struct LinuxAudioBackend;

impl AudioBackend for LinuxAudioBackend {
    fn name(&self) -> &'static str {
        "linux-pulse-alsa"
    }

    fn list_devices(&self) -> Result<Vec<AudioDeviceInfo>, AudioError> {
        let mut devices = parse_proc_asound_cards();
        if devices.is_empty() && pulse_lib().is_some() {
            // Check whether PulseAudio/PipeWire socket is reachable without hard-failing headless hosts.
            let has_runtime = std::env::var_os("XDG_RUNTIME_DIR").is_some_and(|dir| {
                let base = std::path::PathBuf::from(dir);
                std::fs::metadata(base.join("pipewire-0")).is_ok()
                    || std::fs::metadata(base.join("pulse/native")).is_ok()
            });
            if has_runtime {
                devices.push(AudioDeviceInfo {
                    id: "pulse:default:out".to_owned(),
                    name: "System Default Output".to_owned(),
                    kind: AudioDeviceKind::Output,
                    is_default: true,
                });
                devices.push(AudioDeviceInfo {
                    id: "pulse:default:in".to_owned(),
                    name: "System Default Input".to_owned(),
                    kind: AudioDeviceKind::Input,
                    is_default: true,
                });
            }
        }
        Ok(devices)
    }

    fn play_pcm(
        &self,
        format: PcmFormat,
        pcm: &[u8],
        gain: f32,
        is_cancelled: &dyn Fn() -> bool,
    ) -> Result<(), AudioError> {
        let dst_ch = format.channels.min(2);
        let dst_fmt = PcmFormat::new(PcmSampleKind::S16, dst_ch, format.sample_rate)
            .unwrap_or_else(PcmFormat::capture_target);
        let converted = convert_pcm(format, pcm, dst_fmt, gain);
        if converted.is_empty() {
            return Ok(());
        }

        let mut last_err: Option<AudioError> = None;
        if let Some(lib) = pulse_lib() {
            match play_via_pulse(lib, dst_fmt, &converted, is_cancelled) {
                Ok(()) => return Ok(()),
                Err(err) => last_err = Some(err),
            }
        }
        if let Some(lib) = alsa_lib() {
            match play_via_alsa(lib, dst_fmt, &converted, is_cancelled) {
                Ok(()) => return Ok(()),
                Err(err) => last_err = Some(err),
            }
        }
        Err(last_err.unwrap_or_else(|| {
            AudioError::no_output_device(
                "Neither libpulse-simple.so.0 nor libasound.so.2 is available",
            )
        }))
    }

    fn open_capture(&self) -> Result<Box<dyn CaptureStream>, AudioError> {
        let mut last_err: Option<AudioError> = None;
        if let Some(lib) = pulse_lib() {
            match open_pulse_capture(lib) {
                Ok(stream) => return Ok(stream),
                Err(err) => last_err = Some(err),
            }
        }
        if let Some(lib) = alsa_lib() {
            match open_alsa_capture(lib) {
                Ok(stream) => return Ok(stream),
                Err(err) => last_err = Some(err),
            }
        }
        Err(last_err.unwrap_or_else(|| {
            AudioError::no_input_device(
                "Neither libpulse-simple.so.0 nor libasound.so.2 is available",
            )
        }))
    }
}
