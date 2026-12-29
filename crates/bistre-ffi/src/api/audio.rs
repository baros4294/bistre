//! Unified desktop audio API facade for `bistre-ffi`.
//!
//! Mounts the single source of truth from `crates/bistre-core/src/platform/audio/`
//! without adding a Cargo dependency on `bistre-core` in default IPC-only desktop
//! builds, preserving `ffi-isolation` and zero-delta Android builds.

#[cfg(all(any(windows, target_os = "linux"), not(feature = "in-process-engine")))]
#[path = "../../../bistre-core/src/platform/audio/mod.rs"]
pub mod desktop_audio;

#[cfg(all(any(windows, target_os = "linux"), feature = "in-process-engine"))]
pub use bistre_core::audio as desktop_audio;

#[cfg(any(windows, target_os = "linux"))]
use bistre_ipc_client::task_spawn::spawn_blocking_erased;

/// Mic capture event kind: `[f32_le rms_level][pcm16_mono_bytes]`.
pub const MIC_EVENT_PCM_FRAME: u8 = 0;
/// Mic capture event kind: stream closed cleanly.
pub const MIC_EVENT_ENDED: u8 = 1;
/// Mic capture event kind: UTF-8 structured error message.
pub const MIC_EVENT_ERROR: u8 = 2;

/// Encoded microphone event frame delivered across C-ABI.
#[derive(Debug, Clone)]
pub struct MicEventFrame {
    pub kind: u8,
    pub payload: Vec<u8>,
}

#[cfg(not(any(windows, target_os = "linux")))]
fn unsupported_platform_error() -> String {
    "Desktop audio unavailable: Native desktop audio is only supported on Windows and Linux. Use the platform mobile audio bridge on Android.".to_owned()
}

#[cfg(any(windows, target_os = "linux"))]
#[derive(serde::Serialize)]
struct AudioVolumePayload {
    volume: f32,
    muted: bool,
}

/// Parses and plays a RIFF/WAVE clip on the unified desktop audio engine.
#[cfg(any(windows, target_os = "linux"))]
pub async fn audio_play_wav_bytes(
    wav_bytes: Vec<u8>,
    wait_for_completion: bool,
) -> Result<(), String> {
    spawn_blocking_erased(move || {
        desktop_audio::desktop_audio()
            .play_wav_bytes(&wav_bytes, wait_for_completion)
            .map(|_| ())
            .map_err(|err| err.to_string())
    })
    .await
    .map_err(|err| {
        format!("Audio playback failed: Playback worker join error ({err}). Retry playback.")
    })?
}

/// Parses and plays a RIFF/WAVE clip on the unified desktop audio engine.
#[cfg(not(any(windows, target_os = "linux")))]
pub async fn audio_play_wav_bytes(
    _wav_bytes: Vec<u8>,
    _wait_for_completion: bool,
) -> Result<(), String> {
    std::future::ready(Err(unsupported_platform_error())).await
}

/// Stops any active or queued desktop audio playback immediately.
pub async fn audio_stop_playback() -> Result<(), String> {
    #[cfg(any(windows, target_os = "linux"))]
    {
        spawn_blocking_erased(|| {
            desktop_audio::desktop_audio().stop_playback();
        })
        .await
        .map_err(|err| {
            format!("Audio stop failed: Playback stop task failed ({err}). Retry stopping audio.")
        })
    }
    #[cfg(not(any(windows, target_os = "linux")))]
    {
        std::future::ready(Err(unsupported_platform_error())).await
    }
}

/// Updates output volume (clamped to `0.0..=1.0`) and mute state, returning JSON.
#[cfg(any(windows, target_os = "linux"))]
pub async fn audio_set_volume(volume: f32, muted: bool) -> Result<String, String> {
    spawn_blocking_erased(move || {
        let state = desktop_audio::desktop_audio().set_volume(volume, muted);
        serde_json::to_string(&AudioVolumePayload {
            volume: state.volume,
            muted: state.muted,
        })
        .map_err(|err| {
            format!(
                "Audio volume failed: Failed to serialize volume state ({err}). Retry the call."
            )
        })
    })
    .await
    .map_err(|err| {
        format!("Audio volume failed: Volume update task failed ({err}). Retry the call.")
    })?
}

/// Updates output volume (clamped to `0.0..=1.0`) and mute state, returning JSON.
#[cfg(not(any(windows, target_os = "linux")))]
pub async fn audio_set_volume(_volume: f32, _muted: bool) -> Result<String, String> {
    std::future::ready(Err(unsupported_platform_error())).await
}

/// Lists active desktop audio output and input devices as a JSON array.
pub async fn audio_list_devices() -> Result<String, String> {
    #[cfg(any(windows, target_os = "linux"))]
    {
        spawn_blocking_erased(|| {
            let devices = desktop_audio::desktop_audio()
                .list_devices()
                .map_err(|err| err.to_string())?;
            Ok(desktop_audio::AudioDeviceInfo::list_to_json(&devices))
        })
        .await
        .map_err(|err| {
            format!(
                "Audio device enumeration failed: Enumeration task failed ({err}). Retry listing devices."
            )
        })?
    }
    #[cfg(not(any(windows, target_os = "linux")))]
    {
        std::future::ready(Err(unsupported_platform_error())).await
    }
}

/// Starts 16 kHz mono PCM16 microphone capture and forwards frames/errors to `on_event`.
#[cfg(any(windows, target_os = "linux"))]
pub async fn audio_start_mic_capture<F>(on_event: F) -> Result<(), String>
where
    F: Fn(MicEventFrame) + Send + Sync + 'static,
{
    spawn_blocking_erased(move || {
        desktop_audio::desktop_audio()
            .start_mic_capture(Box::new(move |event| {
                match event {
                    desktop_audio::MicEvent::Frame(frame) => {
                        let mut payload = Vec::with_capacity(4 + frame.pcm16_le.len());
                        payload.extend_from_slice(&frame.rms_level.to_le_bytes());
                        payload.extend_from_slice(&frame.pcm16_le);
                        on_event(MicEventFrame {
                            kind: MIC_EVENT_PCM_FRAME,
                            payload,
                        });
                    }
                    desktop_audio::MicEvent::Closed => {
                        on_event(MicEventFrame {
                            kind: MIC_EVENT_ENDED,
                            payload: Vec::new(),
                        });
                    }
                    desktop_audio::MicEvent::Error(err) => {
                        on_event(MicEventFrame {
                            kind: MIC_EVENT_ERROR,
                            payload: err.to_string().into_bytes(),
                        });
                    }
                }
                true
            }))
            .map(|_| ())
            .map_err(|err| err.to_string())
    })
    .await
    .map_err(|err| {
        format!(
            "Microphone capture failed: Capture startup task failed ({err}). Retry starting the microphone."
        )
    })?
}

/// Starts 16 kHz mono PCM16 microphone capture and forwards frames/errors to `on_event`.
#[cfg(not(any(windows, target_os = "linux")))]
pub async fn audio_start_mic_capture<F>(_on_event: F) -> Result<(), String>
where
    F: Fn(MicEventFrame) + Send + Sync + 'static,
{
    std::future::ready(Err(unsupported_platform_error())).await
}

/// Stops any active desktop microphone capture and waits for the capture worker to exit.
pub async fn audio_stop_mic_capture() -> Result<(), String> {
    #[cfg(any(windows, target_os = "linux"))]
    {
        spawn_blocking_erased(|| {
            desktop_audio::desktop_audio().stop_mic_capture();
        })
        .await
        .map_err(|err| {
            format!(
                "Microphone stop failed: Capture stop task failed ({err}). Retry stopping the microphone."
            )
        })
    }
    #[cfg(not(any(windows, target_os = "linux")))]
    {
        std::future::ready(Err(unsupported_platform_error())).await
    }
}

/// Runs the non-blocking FFI self-test audio probe and returns JSON.
pub async fn audio_probe() -> Result<String, String> {
    #[cfg(any(windows, target_os = "linux"))]
    {
        spawn_blocking_erased(|| {
            let report = desktop_audio::desktop_audio().probe_self_test();
            Ok(report.to_json())
        })
        .await
        .map_err(|err| {
            format!("Audio probe failed: Self-test task failed ({err}). Retry the self-test.")
        })?
    }
    #[cfg(not(any(windows, target_os = "linux")))]
    {
        std::future::ready(Err(unsupported_platform_error())).await
    }
}
