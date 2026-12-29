//! Unified desktop audio engine for Windows (WASAPI) and Linux (PulseAudio/PipeWire + ALSA).
//!
//! Owns RIFF/WAVE decoding, PCM conversion and resampling, playback queueing and volume/mute,
//! 16 kHz mono microphone capture with RMS input level metering, device enumeration, and
//! structured `<Failure>: <Cause>. <Fix>` error reporting.

#[cfg(target_os = "linux")]
mod backend_linux;
#[cfg(windows)]
mod backend_windows;
pub mod pcm;
mod state;
#[cfg(test)]
mod tests;

use std::fmt;
use std::sync::OnceLock;
use std::sync::atomic::AtomicBool;

use serde_json::json;

pub use pcm::{
    CAPTURE_CHUNK_BYTES, CAPTURE_SAMPLE_RATE_HZ, MAX_WAV_CLIP_BYTES, ParsedWav, PcmFormat,
    PcmSampleKind, StreamingCaptureResampler, build_silent_wav, compute_pcm16_rms_level,
    convert_pcm, parse_wav_buffer,
};
pub use state::{DesktopAudioEngine, MAX_QUEUED_WAV_CHUNKS};

/// Direction of an audio endpoint device.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AudioDeviceKind {
    Output,
    Input,
}

impl AudioDeviceKind {
    /// Stable lowercase wire label.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Output => "output",
            Self::Input => "input",
        }
    }
}

/// Enumerated OS audio device metadata.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AudioDeviceInfo {
    pub id: String,
    pub name: String,
    pub kind: AudioDeviceKind,
    pub is_default: bool,
}

impl AudioDeviceInfo {
    /// Encodes a list of devices as JSON for FFI transport.
    #[must_use]
    pub fn list_to_json(devices: &[Self]) -> String {
        let arr: Vec<serde_json::Value> = devices
            .iter()
            .map(|d| {
                json!({
                    "id": d.id,
                    "name": d.name,
                    "kind": d.kind.as_str(),
                    "isDefault": d.is_default,
                })
            })
            .collect();
        serde_json::Value::Array(arr).to_string()
    }
}

/// Playback worker state.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PlaybackState {
    Idle,
    Playing,
}

/// Microphone capture worker state.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CaptureState {
    Idle,
    Capturing,
}

/// Current playback volume (`0.0..=1.0`) and mute flag.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct VolumeState {
    pub volume: f32,
    pub muted: bool,
}

/// One captured 16 kHz, 16-bit signed LE mono PCM frame plus normalized RMS level (`0.0..=1.0`).
#[derive(Debug, Clone, PartialEq)]
pub struct MicFrame {
    pub pcm16_le: Vec<u8>,
    pub rms_level: f32,
}

/// Events emitted by an active microphone capture session.
#[derive(Debug, Clone, PartialEq)]
pub enum MicEvent {
    Frame(MicFrame),
    Error(AudioError),
    Closed,
}

/// Callback invoked for each captured microphone frame or error. Return `false` to stop capture.
pub type CaptureCallback = Box<dyn FnMut(MicEvent) -> bool + Send + 'static>;

/// Structured audio failure category.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AudioErrorKind {
    InvalidWav,
    NoOutputDevice,
    NoInputDevice,
    DeviceUnplugged,
    PermissionDenied,
    BackendUnavailable,
    QueueFull,
    ShuttingDown,
}

/// Structured audio error formatted strictly as `<Failure>: <Cause>. <Fix>`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AudioError {
    pub kind: AudioErrorKind,
    pub failure: &'static str,
    pub cause: String,
    pub fix: &'static str,
}

impl AudioError {
    /// Constructs a structured `<Failure>: <Cause>. <Fix>` audio error.
    #[must_use]
    pub fn new(
        kind: AudioErrorKind,
        failure: &'static str,
        cause: impl Into<String>,
        fix: &'static str,
    ) -> Self {
        let mut clean_cause = cause.into().trim().to_owned();
        while clean_cause.ends_with('.') {
            clean_cause.pop();
        }
        Self {
            kind,
            failure,
            cause: clean_cause,
            fix,
        }
    }

    /// Standard error when no output device is available.
    #[must_use]
    pub fn no_output_device(cause: impl Into<String>) -> Self {
        Self::new(
            AudioErrorKind::NoOutputDevice,
            "Audio playback failed",
            cause,
            "Connect speakers or headphones and try again.",
        )
    }

    /// Standard error when no input device is available.
    #[must_use]
    pub fn no_input_device(cause: impl Into<String>) -> Self {
        Self::new(
            AudioErrorKind::NoInputDevice,
            "Microphone capture failed",
            cause,
            "Connect a microphone and try again.",
        )
    }

    /// Standard error when an audio device is disconnected mid-stream.
    #[must_use]
    pub fn device_unplugged(is_capture: bool, cause: impl Into<String>) -> Self {
        if is_capture {
            Self::new(
                AudioErrorKind::DeviceUnplugged,
                "Microphone capture interrupted",
                cause,
                "Reconnect the microphone and start capture again.",
            )
        } else {
            Self::new(
                AudioErrorKind::DeviceUnplugged,
                "Audio playback interrupted",
                cause,
                "Reconnect the audio device and try again.",
            )
        }
    }

    /// Standard error when OS privacy permissions block microphone capture.
    #[must_use]
    pub fn permission_denied(cause: impl Into<String>) -> Self {
        Self::new(
            AudioErrorKind::PermissionDenied,
            "Microphone permission denied",
            cause,
            "Allow microphone access for Bistre in system privacy settings.",
        )
    }
}

impl fmt::Display for AudioError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}: {}. {}", self.failure, self.cause, self.fix)
    }
}

impl std::error::Error for AudioError {}

/// Diagnostic report produced by `DesktopAudioEngine::probe_self_test`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AudioProbeReport {
    pub backend: String,
    pub output_devices: usize,
    pub input_devices: usize,
    pub playback: String,
    pub capture: String,
}

impl AudioProbeReport {
    /// Serializes the probe report to JSON.
    #[must_use]
    pub fn to_json(&self) -> String {
        json!({
            "backend": self.backend,
            "outputDevices": self.output_devices,
            "inputDevices": self.input_devices,
            "playback": self.playback,
            "capture": self.capture,
        })
        .to_string()
    }
}

/// Active capture stream opened by an [`AudioBackend`].
pub trait CaptureStream: Send {
    /// Reads captured audio and appends 16 kHz, 16-bit signed LE mono PCM bytes into `out_pcm`.
    fn read_pcm16_mono(
        &mut self,
        stop_flag: &AtomicBool,
        out_pcm: &mut Vec<u8>,
    ) -> Result<(), AudioError>;

    /// Stops and releases the underlying OS capture stream.
    fn close(&mut self);
}

/// Platform audio I/O backend implemented natively for Windows (WASAPI) and Linux
/// (PulseAudio/PipeWire + ALSA), plus deterministic mock backends for unit tests.
pub trait AudioBackend: Send + Sync + 'static {
    /// Short backend identifier (`"wasapi"`, `"linux-pulse-alsa"`, `"mock"`).
    fn name(&self) -> &'static str;

    /// Enumerates active input and output devices.
    fn list_devices(&self) -> Result<Vec<AudioDeviceInfo>, AudioError>;

    /// Plays interleaved PCM synchronously, polling `is_cancelled()` so stop requests
    /// interrupt playback promptly.
    fn play_pcm(
        &self,
        format: PcmFormat,
        pcm: &[u8],
        gain: f32,
        is_cancelled: &dyn Fn() -> bool,
    ) -> Result<(), AudioError>;

    /// Opens a microphone capture stream producing 16 kHz, 16-bit signed LE mono PCM.
    fn open_capture(&self) -> Result<Box<dyn CaptureStream>, AudioError>;
}

#[cfg(target_os = "linux")]
pub type NativeAudioBackend = backend_linux::LinuxAudioBackend;
#[cfg(windows)]
pub type NativeAudioBackend = backend_windows::WindowsAudioBackend;

static DESKTOP_AUDIO: OnceLock<DesktopAudioEngine<NativeAudioBackend>> = OnceLock::new();

/// Returns the process-wide unified desktop audio engine singleton.
#[must_use]
pub fn desktop_audio() -> &'static DesktopAudioEngine<NativeAudioBackend> {
    DESKTOP_AUDIO.get_or_init(|| DesktopAudioEngine::new(NativeAudioBackend::default()))
}
