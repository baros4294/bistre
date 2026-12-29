//! Thread-safe desktop audio state machine for WAV/PCM playback and microphone
//! capture with generation-based cancellation, bounded queueing, and clean teardown.

use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::thread::{self, JoinHandle};

use bistre_protocol::lock_or_recover;

use super::pcm::{
    CAPTURE_CHUNK_BYTES, PcmFormat, build_silent_wav, compute_pcm16_rms_level, parse_wav_buffer,
};
use super::{
    AudioBackend, AudioDeviceInfo, AudioError, AudioErrorKind, AudioProbeReport, CaptureCallback,
    CaptureState, MicEvent, MicFrame, PlaybackState, VolumeState,
};

/// Maximum queued fire-and-forget WAV clips before backpressure rejects new clips.
pub const MAX_QUEUED_WAV_CHUNKS: usize = 256;

type CompletionWaiter = Arc<(Mutex<Option<Result<(), AudioError>>>, Condvar)>;

struct RenderJob {
    generation: u32,
    format: PcmFormat,
    pcm: Vec<u8>,
    completion: Option<CompletionWaiter>,
}

struct RenderShared {
    queue: VecDeque<RenderJob>,
    state: PlaybackState,
    shutdown: bool,
}

struct CaptureShared {
    state: CaptureState,
    stop_flag: Option<Arc<AtomicBool>>,
    worker: Option<JoinHandle<()>>,
}

/// Deep desktop audio engine unifying playback, capture, volume/mute, device enumeration,
/// and self-test probing behind a single thread-safe facade.
pub struct DesktopAudioEngine<B: AudioBackend> {
    backend: Arc<B>,
    volume_bits: Arc<AtomicU32>,
    muted: Arc<AtomicBool>,
    render_generation: Arc<AtomicU32>,
    render_state: Arc<(Mutex<RenderShared>, Condvar)>,
    render_worker: Mutex<Option<JoinHandle<()>>>,
    capture_generation: Arc<AtomicU32>,
    capture_state: Mutex<CaptureShared>,
}

impl<B: AudioBackend> std::fmt::Debug for DesktopAudioEngine<B> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("DesktopAudioEngine")
            .field("volume", &self.volume_state())
            .field("playback_state", &self.playback_state())
            .field("capture_state", &self.capture_state())
            .finish()
    }
}

impl<B: AudioBackend> DesktopAudioEngine<B> {
    /// Creates a new audio engine backed by `backend`. Worker threads start lazily on first use.
    #[must_use]
    pub fn new(backend: B) -> Self {
        Self {
            backend: Arc::new(backend),
            volume_bits: Arc::new(AtomicU32::new(1.0_f32.to_bits())),
            muted: Arc::new(AtomicBool::new(false)),
            render_generation: Arc::new(AtomicU32::new(0)),
            render_state: Arc::new((
                Mutex::new(RenderShared {
                    queue: VecDeque::new(),
                    state: PlaybackState::Idle,
                    shutdown: false,
                }),
                Condvar::new(),
            )),
            render_worker: Mutex::new(None),
            capture_generation: Arc::new(AtomicU32::new(0)),
            capture_state: Mutex::new(CaptureShared {
                state: CaptureState::Idle,
                stop_flag: None,
                worker: None,
            }),
        }
    }

    /// Returns the current playback state.
    #[must_use]
    pub fn playback_state(&self) -> PlaybackState {
        lock_or_recover(&self.render_state.0, "audio_render_state").state
    }

    /// Returns the current microphone capture state.
    #[must_use]
    pub fn capture_state(&self) -> CaptureState {
        lock_or_recover(&self.capture_state, "audio_capture_state").state
    }

    /// Returns the current playback volume (`0.0..=1.0`) and mute flag.
    #[must_use]
    pub fn volume_state(&self) -> VolumeState {
        VolumeState {
            volume: f32::from_bits(self.volume_bits.load(Ordering::Acquire)),
            muted: self.muted.load(Ordering::Acquire),
        }
    }

    /// Updates playback volume (`0.0..=1.0`, clamped) and mute flag atomically.
    pub fn set_volume(&self, volume: f32, muted: bool) -> VolumeState {
        let clamped = if volume.is_nan() {
            1.0
        } else {
            volume.clamp(0.0, 1.0)
        };
        self.volume_bits.store(clamped.to_bits(), Ordering::Release);
        self.muted.store(muted, Ordering::Release);
        VolumeState {
            volume: clamped,
            muted,
        }
    }

    /// Enumerates available desktop audio input and output devices.
    pub fn list_devices(&self) -> Result<Vec<AudioDeviceInfo>, AudioError> {
        self.backend.list_devices()
    }

    fn ensure_render_worker(&self) -> Result<(), AudioError> {
        let mut guard = lock_or_recover(&self.render_worker, "audio_render_worker");
        if guard.is_some() {
            return Ok(());
        }
        let backend = Arc::clone(&self.backend);
        let state = Arc::clone(&self.render_state);
        let generation = Arc::clone(&self.render_generation);
        let volume_bits = Arc::clone(&self.volume_bits);
        let muted = Arc::clone(&self.muted);
        let handle = thread::Builder::new()
            .name("bistre-audio-render".to_owned())
            .spawn(move || {
                render_worker_loop(backend.as_ref(), &state, &generation, &volume_bits, &muted);
            })
            .map_err(|e| {
                AudioError::new(
                    AudioErrorKind::BackendUnavailable,
                    "Audio playback failed",
                    format!("Could not start the playback worker thread ({e})"),
                    "Close unused applications to free thread resources and try again.",
                )
            })?;
        *guard = Some(handle);
        Ok(())
    }

    /// Parses and plays a RIFF/WAVE clip. When `wait_for_completion` is true, blocks until
    /// playback finishes, is cancelled, or fails; when false, queues the clip and returns
    /// immediately (or errors if the WAV is invalid or the queue is full).
    pub fn play_wav_bytes(
        &self,
        wav_bytes: &[u8],
        wait_for_completion: bool,
    ) -> Result<bool, AudioError> {
        let parsed = parse_wav_buffer(wav_bytes).map_err(|detail| {
            AudioError::new(
                AudioErrorKind::InvalidWav,
                "Audio playback failed",
                format!("The WAV buffer header is invalid ({detail})"),
                "Provide a valid RIFF/WAVE PCM clip.",
            )
        })?;
        let pcm = parsed.data_slice(wav_bytes).to_vec();
        self.ensure_render_worker()?;

        let completion = wait_for_completion
            .then(|| Arc::new((Mutex::new(None::<Result<(), AudioError>>), Condvar::new())));
        let job_gen = {
            let mut shared = lock_or_recover(&self.render_state.0, "audio_render_state");
            if shared.shutdown {
                return Err(AudioError::new(
                    AudioErrorKind::ShuttingDown,
                    "Audio playback failed",
                    "The audio engine is shutting down",
                    "Restart Bistre before playing audio again.",
                ));
            }
            if wait_for_completion {
                let next_gen = self
                    .render_generation
                    .fetch_add(1, Ordering::AcqRel)
                    .wrapping_add(1);
                drain_pending_jobs(&mut shared.queue);
                shared.queue.push_back(RenderJob {
                    generation: next_gen,
                    format: parsed.format,
                    pcm,
                    completion: completion.clone(),
                });
                shared.state = PlaybackState::Playing;
                next_gen
            } else {
                if shared.queue.len() >= MAX_QUEUED_WAV_CHUNKS {
                    return Err(AudioError::new(
                        AudioErrorKind::QueueFull,
                        "Audio playback failed",
                        "Too many audio chunks are queued for playback",
                        "Stop current playback before queuing more clips.",
                    ));
                }
                let current_gen = self.render_generation.load(Ordering::Acquire);
                shared.queue.push_back(RenderJob {
                    generation: current_gen,
                    format: parsed.format,
                    pcm,
                    completion: None,
                });
                shared.state = PlaybackState::Playing;
                current_gen
            }
        };
        self.render_state.1.notify_one();

        let Some(waiter) = completion else {
            return Ok(true);
        };
        let mut done_guard = lock_or_recover(&waiter.0, "audio_render_wait");
        while done_guard.is_none() {
            done_guard = match waiter.1.wait(done_guard) {
                Ok(g) => g,
                Err(poisoned) => poisoned.into_inner(),
            };
        }
        match done_guard.take() {
            Some(Ok(())) => Ok(self.render_generation.load(Ordering::Acquire) == job_gen),
            Some(Err(err)) => Err(err),
            None => Ok(false),
        }
    }

    /// Cancels active and queued playback immediately.
    pub fn stop_playback(&self) {
        self.render_generation.fetch_add(1, Ordering::AcqRel);
        let mut shared = lock_or_recover(&self.render_state.0, "audio_render_state");
        drain_pending_jobs(&mut shared.queue);
        shared.state = PlaybackState::Idle;
        self.render_state.1.notify_all();
    }

    /// Starts 16 kHz, 16-bit signed LE mono microphone capture and streams PCM frames + RMS
    /// levels to `on_event`. Stops any prior capture session cleanly before starting.
    pub fn start_mic_capture(&self, mut on_event: CaptureCallback) -> Result<bool, AudioError> {
        self.stop_mic_capture();

        let generation = self
            .capture_generation
            .fetch_add(1, Ordering::AcqRel)
            .wrapping_add(1);
        let stop_flag = Arc::new(AtomicBool::new(false));
        let ready = Arc::new((Mutex::new(None::<Result<(), AudioError>>), Condvar::new()));

        let backend = Arc::clone(&self.backend);
        let stop_clone = Arc::clone(&stop_flag);
        let ready_clone = Arc::clone(&ready);
        let gen_atomic = Arc::clone(&self.capture_generation);

        let handle = thread::Builder::new()
            .name("bistre-audio-capture".to_owned())
            .spawn(move || {
                let mut stream = match backend.open_capture() {
                    Ok(s) => {
                        signal_ready(&ready_clone, Ok(()));
                        s
                    }
                    Err(err) => {
                        signal_ready(&ready_clone, Err(err));
                        return;
                    }
                };
                let mut buffer = Vec::with_capacity(CAPTURE_CHUNK_BYTES * 2);
                while !stop_clone.load(Ordering::Acquire)
                    && gen_atomic.load(Ordering::Acquire) == generation
                {
                    match stream.read_pcm16_mono(&stop_clone, &mut buffer) {
                        Ok(()) => {
                            while buffer.len() >= CAPTURE_CHUNK_BYTES {
                                let chunk: Vec<u8> = buffer.drain(..CAPTURE_CHUNK_BYTES).collect();
                                let rms_level = compute_pcm16_rms_level(&chunk);
                                if !on_event(MicEvent::Frame(MicFrame {
                                    pcm16_le: chunk,
                                    rms_level,
                                })) {
                                    stop_clone.store(true, Ordering::Release);
                                    break;
                                }
                            }
                        }
                        Err(err) => {
                            if !stop_clone.load(Ordering::Acquire) {
                                let _keep = on_event(MicEvent::Error(err));
                            }
                            break;
                        }
                    }
                }
                if !stop_clone.load(Ordering::Acquire) && buffer.len() >= 2 {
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
            })
            .map_err(|e| {
                AudioError::new(
                    AudioErrorKind::BackendUnavailable,
                    "Microphone capture failed",
                    format!("Could not start the capture worker thread ({e})"),
                    "Close unused applications to free thread resources and try again.",
                )
            })?;

        let start_outcome = {
            let mut guard = lock_or_recover(&ready.0, "audio_capture_ready");
            while guard.is_none() {
                guard = match ready.1.wait(guard) {
                    Ok(g) => g,
                    Err(poisoned) => poisoned.into_inner(),
                };
            }
            guard.take().unwrap_or(Ok(()))
        };

        if let Err(err) = start_outcome {
            stop_flag.store(true, Ordering::Release);
            if handle.join().is_err() {
                tracing::warn!("audio capture worker panicked during failed start");
            }
            return Err(err);
        }

        let mut cap = lock_or_recover(&self.capture_state, "audio_capture_state");
        cap.state = CaptureState::Capturing;
        cap.stop_flag = Some(stop_flag);
        cap.worker = Some(handle);
        Ok(true)
    }

    /// Stops any active microphone capture and joins its worker thread cleanly.
    pub fn stop_mic_capture(&self) {
        self.capture_generation.fetch_add(1, Ordering::AcqRel);
        let worker = {
            let mut cap = lock_or_recover(&self.capture_state, "audio_capture_state");
            if let Some(flag) = cap.stop_flag.take() {
                flag.store(true, Ordering::Release);
            }
            cap.state = CaptureState::Idle;
            cap.worker.take()
        };
        if let Some(handle) = worker
            && handle.join().is_err()
        {
            tracing::warn!("audio capture worker panicked during stop");
        }
    }

    /// Executes a real in-process audio self-test probe: enumerates devices, exercises
    /// volume/mute state, plays a 5 ms silent WAV (or captures a structured no-device error),
    /// tests mic start/stop (or captures a structured no-device/permission error), and tears down.
    #[must_use]
    pub fn probe_self_test(&self) -> AudioProbeReport {
        let prev_vol = self.volume_state();
        let _ = self.set_volume(0.5, true);
        let _ = self.set_volume(prev_vol.volume, prev_vol.muted);

        let devices = match self.list_devices() {
            Ok(list) => list,
            Err(err) => {
                tracing::debug!(error = %err, "audio probe list_devices reported error");
                Vec::new()
            }
        };
        let output_devices = devices
            .iter()
            .filter(|d| matches!(d.kind, super::AudioDeviceKind::Output))
            .count();
        let input_devices = devices
            .iter()
            .filter(|d| matches!(d.kind, super::AudioDeviceKind::Input))
            .count();

        let silent_wav = build_silent_wav(5);
        let playback = match self.play_wav_bytes(&silent_wav, true) {
            Ok(_) => "ok".to_owned(),
            Err(err) => err.to_string(),
        };
        self.stop_playback();

        let capture = match self.start_mic_capture(Box::new(|_| true)) {
            Ok(_) => {
                self.stop_mic_capture();
                "ok".to_owned()
            }
            Err(err) => err.to_string(),
        };

        AudioProbeReport {
            backend: self.backend.name().to_owned(),
            output_devices,
            input_devices,
            playback,
            capture,
        }
    }

    /// Stops all active playback and capture streams and joins background threads.
    pub fn shutdown(&self) {
        self.stop_mic_capture();
        self.render_generation.fetch_add(1, Ordering::AcqRel);
        {
            let mut shared = lock_or_recover(&self.render_state.0, "audio_render_state");
            shared.shutdown = true;
            drain_pending_jobs(&mut shared.queue);
            shared.state = PlaybackState::Idle;
        }
        self.render_state.1.notify_all();
        let worker = lock_or_recover(&self.render_worker, "audio_render_worker").take();
        if let Some(handle) = worker
            && handle.join().is_err()
        {
            tracing::warn!("audio render worker panicked during shutdown");
        }
    }
}

impl<B: AudioBackend> Drop for DesktopAudioEngine<B> {
    fn drop(&mut self) {
        self.shutdown();
    }
}

fn signal_ready(
    ready: &(Mutex<Option<Result<(), AudioError>>>, Condvar),
    outcome: Result<(), AudioError>,
) {
    let mut guard = lock_or_recover(&ready.0, "audio_capture_ready");
    *guard = Some(outcome);
    ready.1.notify_all();
}

fn complete_job(waiter: Option<CompletionWaiter>, outcome: Result<(), AudioError>) {
    if let Some(w) = waiter {
        let mut guard = lock_or_recover(&w.0, "audio_render_wait");
        *guard = Some(outcome);
        w.1.notify_all();
    }
}

fn drain_pending_jobs(queue: &mut VecDeque<RenderJob>) {
    while let Some(job) = queue.pop_front() {
        complete_job(job.completion, Ok(()));
    }
}

fn render_worker_loop<B: AudioBackend>(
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
        complete_job(job.completion, outcome);
    }
}
