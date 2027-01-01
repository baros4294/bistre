//! Background playback and microphone capture worker loops for `DesktopAudioEngine`.

use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{Arc, Condvar, Mutex};

use bistre_protocol::lock_or_recover;

use super::pcm::{CAPTURE_CHUNK_BYTES, PcmFormat, compute_pcm16_rms_level};
use super::{AudioBackend, AudioError, CaptureCallback, MicEvent, MicFrame, PlaybackState};

pub(super) type CompletionWaiter = Arc<(Mutex<Option<Result<(), AudioError>>>, Condvar)>;

pub(super) struct RenderJob {
    pub(super) generation: u32,
    pub(super) format: PcmFormat,
    pub(super) pcm: Vec<u8>,
    pub(super) completion: Option<CompletionWaiter>,
}

pub(super) struct RenderShared {
    pub(super) queue: VecDeque<RenderJob>,
    pub(super) state: PlaybackState,
    pub(super) shutdown: bool,
}

pub(super) fn signal_ready(
    ready: &(Mutex<Option<Result<(), AudioError>>>, Condvar),
    outcome: Result<(), AudioError>,
) {
    let mut guard = lock_or_recover(&ready.0, "audio_capture_ready");
    *guard = Some(outcome);
    ready.1.notify_all();
}

pub(super) fn complete_job(waiter: Option<CompletionWaiter>, outcome: Result<(), AudioError>) {
    if let Some(w) = waiter {
        let mut guard = lock_or_recover(&w.0, "audio_render_wait");
        *guard = Some(outcome);
        w.1.notify_all();
    }
}

pub(super) fn drain_pending_jobs(queue: &mut VecDeque<RenderJob>) {
    while let Some(job) = queue.pop_front() {
        complete_job(job.completion, Ok(()));
    }
}

pub(super) fn render_worker_loop<B: AudioBackend>(
    backend: &B,
    state: &(Mutex<RenderShared>, Condvar),
    generation: &AtomicU32,
    volume_bits: &AtomicU32,
    muted: &AtomicBool,
) {
    loop {
        let job = {
            let mut shared = lock_or_recover(&state.0, "audio_render_state");
            while shared.queue.is_empty() && !shared.shutdown {
                shared.state = PlaybackState::Idle;
                shared = match state.1.wait(shared) {
                    Ok(g) => g,
                    Err(poisoned) => poisoned.into_inner(),
                };
            }
            if shared.shutdown {
                drain_pending_jobs(&mut shared.queue);
                shared.state = PlaybackState::Idle;
                return;
            }
            shared.state = PlaybackState::Playing;
            shared.queue.pop_front()
        };

        let Some(job) = job else {
            continue;
        };
        if generation.load(Ordering::Acquire) != job.generation {
            {
                let mut shared = lock_or_recover(&state.0, "audio_render_state");
                if shared.queue.is_empty() {
                    shared.state = PlaybackState::Idle;
                }
            }
            complete_job(job.completion, Ok(()));
            continue;
        }
        let gain = if muted.load(Ordering::Acquire) {
            0.0
        } else {
            f32::from_bits(volume_bits.load(Ordering::Acquire)).clamp(0.0, 1.0)
        };
        let is_cancelled = || generation.load(Ordering::Acquire) != job.generation;
        let outcome = backend.play_pcm(job.format, &job.pcm, gain, &is_cancelled);
        if let Err(ref err) = outcome {
            tracing::debug!(error = %err, "desktop audio playback failed");
        }
        {
            let mut shared = lock_or_recover(&state.0, "audio_render_state");
            if shared.queue.is_empty() {
                shared.state = PlaybackState::Idle;
            }
        }
        complete_job(job.completion, outcome);
    }
}

pub(super) fn capture_worker_loop<B: AudioBackend>(
    backend: &B,
    stop_flag: &AtomicBool,
    ready: &(Mutex<Option<Result<(), AudioError>>>, Condvar),
    generation_atomic: &AtomicU32,
    generation: u32,
    mut on_event: CaptureCallback,
) {
    let mut stream = match backend.open_capture() {
        Ok(s) => {
            signal_ready(ready, Ok(()));
            s
        }
        Err(err) => {
            signal_ready(ready, Err(err));
            return;
        }
    };
    let mut buffer = Vec::with_capacity(CAPTURE_CHUNK_BYTES * 2);
    while !stop_flag.load(Ordering::Acquire)
        && generation_atomic.load(Ordering::Acquire) == generation
    {
        match stream.read_pcm16_mono(stop_flag, &mut buffer) {
            Ok(()) => {
                while buffer.len() >= CAPTURE_CHUNK_BYTES {
                    let chunk: Vec<u8> = buffer.drain(..CAPTURE_CHUNK_BYTES).collect();
                    let rms_level = compute_pcm16_rms_level(&chunk);
                    if !on_event(MicEvent::Frame(MicFrame {
                        pcm16_le: chunk,
                        rms_level,
                    })) {
                        stop_flag.store(true, Ordering::Release);
                        break;
                    }
                }
            }
            Err(err) => {
                if !stop_flag.swap(true, Ordering::AcqRel) {
                    let _keep = on_event(MicEvent::Error(err));
                }
                break;
            }
        }
    }
    if !stop_flag.load(Ordering::Acquire) && buffer.len() >= 2 {
        let aligned = buffer.len() & !1;
        let tail = buffer.get(..aligned).unwrap_or(&[]).to_vec();
        let rms_level = compute_pcm16_rms_level(&tail);
        let _keep = on_event(MicEvent::Frame(MicFrame {
            pcm16_le: tail,
            rms_level,
        }));
    }
    stream.close();
    let _closed = on_event(MicEvent::Closed);
}
