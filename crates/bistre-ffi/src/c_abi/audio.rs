//! Unified desktop audio playback, volume, device enumeration, microphone capture,
//! and self-test probe C-ABI exports for `dart:ffi`.

use std::panic::{AssertUnwindSafe, catch_unwind};

use super::{
    BistreAsyncCallback, BistreEventCallback, into_raw_buf, read_bytes, report_panic,
    result_string, result_unit, spawn_async,
};
use crate::api::audio;

/// Plays a RIFF/WAVE clip on the unified Rust desktop audio engine.
///
/// # Safety
/// `wav_ptr` must reference `wav_len` readable bytes for the duration of the call.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bistre_audio_play_wav_bytes(
    req_id: u64,
    wav_ptr: *const u8,
    wav_len: usize,
    wait_for_completion: u8,
    cb: BistreAsyncCallback,
) {
    if catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller upholds valid slice bounds for the call duration.
        let wav = unsafe { read_bytes(wav_ptr, wav_len) };
        let wait = wait_for_completion != 0;
        spawn_async(req_id, cb, async move {
            result_unit(audio::audio_play_wav_bytes(wav, wait).await)
        });
    }))
    .is_err()
    {
        report_panic(req_id, cb);
    }
}

/// Immediately stops active and queued desktop audio playback.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub extern "C" fn bistre_audio_stop_playback(req_id: u64, cb: BistreAsyncCallback) {
    if catch_unwind(AssertUnwindSafe(|| {
        spawn_async(req_id, cb, async move {
            result_unit(audio::audio_stop_playback().await)
        });
    }))
    .is_err()
    {
        report_panic(req_id, cb);
    }
}

/// Sets playback output volume (`0.0..=1.0`) and mute flag, returning JSON `VolumeState`.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub extern "C" fn bistre_audio_set_volume(
    req_id: u64,
    volume: f32,
    muted: u8,
    cb: BistreAsyncCallback,
) {
    if catch_unwind(AssertUnwindSafe(|| {
        let is_muted = muted != 0;
        spawn_async(req_id, cb, async move {
            result_string(audio::audio_set_volume(volume, is_muted).await)
        });
    }))
    .is_err()
    {
        report_panic(req_id, cb);
    }
}

/// Enumerates active desktop audio output and input devices, returning JSON.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub extern "C" fn bistre_audio_list_devices(req_id: u64, cb: BistreAsyncCallback) {
    if catch_unwind(AssertUnwindSafe(|| {
        spawn_async(req_id, cb, async move {
            result_string(audio::audio_list_devices().await)
        });
    }))
    .is_err()
    {
        report_panic(req_id, cb);
    }
}

/// Starts 16 kHz mono PCM16 microphone capture and delivers frames/events to `event_cb`.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub extern "C" fn bistre_audio_start_mic_capture(
    req_id: u64,
    event_cb: BistreEventCallback,
    cb: BistreAsyncCallback,
) {
    if catch_unwind(AssertUnwindSafe(|| {
        spawn_async(req_id, cb, async move {
            let res = audio::audio_start_mic_capture(move |frame| {
                let buf = into_raw_buf(frame.payload);
                event_cb(frame.kind, buf.ptr, buf.len);
            })
            .await;
            result_unit(res)
        });
    }))
    .is_err()
    {
        report_panic(req_id, cb);
    }
}

/// Stops active desktop microphone capture and joins the capture worker thread.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub extern "C" fn bistre_audio_stop_mic_capture(req_id: u64, cb: BistreAsyncCallback) {
    if catch_unwind(AssertUnwindSafe(|| {
        spawn_async(req_id, cb, async move {
            result_unit(audio::audio_stop_mic_capture().await)
        });
    }))
    .is_err()
    {
        report_panic(req_id, cb);
    }
}

/// Runs the desktop FFI audio self-test probe and returns JSON `AudioProbeReport`.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub extern "C" fn bistre_audio_probe(req_id: u64, cb: BistreAsyncCallback) {
    if catch_unwind(AssertUnwindSafe(|| {
        spawn_async(req_id, cb, async move {
            result_string(audio::audio_probe().await)
        });
    }))
    .is_err()
    {
        report_panic(req_id, cb);
    }
}
