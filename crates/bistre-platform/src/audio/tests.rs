use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Barrier, Condvar, Mutex};
use std::thread;
use std::time::Duration;

use bistre_protocol::lock_or_recover;

use super::pcm::{
    CAPTURE_CHUNK_BYTES, CAPTURE_SAMPLE_RATE_HZ, PcmFormat, PcmSampleKind,
    StreamingCaptureResampler, build_silent_wav, compute_pcm16_rms_level, convert_pcm,
    parse_wav_buffer,
};
use super::{
    AudioBackend, AudioDeviceInfo, AudioDeviceKind, AudioError, AudioErrorKind, CaptureState,
    CaptureStream, DesktopAudioEngine, MicEvent, PlaybackState,
};

struct MockBackend {
    devices: Vec<AudioDeviceInfo>,
    play_error: Arc<Mutex<Option<AudioError>>>,
    capture_open_error: Mutex<Option<AudioError>>,
    capture_read_error: Mutex<Option<AudioError>>,
    play_count: AtomicUsize,
    last_gain_bits: Mutex<f32>,
    play_barrier: Mutex<Option<Arc<Barrier>>>,
    capture_chunks_to_emit: usize,
}

impl MockBackend {
    fn ok() -> Self {
        Self {
            devices: vec![
                AudioDeviceInfo {
                    id: "out-0".to_owned(),
                    name: "Mock Speakers".to_owned(),
                    kind: AudioDeviceKind::Output,
                    is_default: true,
                },
                AudioDeviceInfo {
                    id: "in-0".to_owned(),
                    name: "Mock Mic".to_owned(),
                    kind: AudioDeviceKind::Input,
                    is_default: true,
                },
            ],
            play_error: Arc::new(Mutex::new(None)),
            capture_open_error: Mutex::new(None),
            capture_read_error: Mutex::new(None),
            play_count: AtomicUsize::new(0),
            last_gain_bits: Mutex::new(1.0),
            play_barrier: Mutex::new(None),
            capture_chunks_to_emit: 3,
        }
    }
}

struct MockCapture {
    remaining: usize,
    read_error: Option<AudioError>,
    closed: Arc<AtomicBool>,
}

impl CaptureStream for MockCapture {
    fn read_pcm16_mono(
        &mut self,
        stop_flag: &AtomicBool,
        out_pcm: &mut Vec<u8>,
    ) -> Result<(), AudioError> {
        if stop_flag.load(Ordering::Acquire) {
            return Ok(());
        }
        if let Some(err) = self.read_error.take() {
            return Err(err);
        }
        if self.remaining > 0 {
            self.remaining -= 1;
            let sample_bytes = 8_000_i16.to_le_bytes();
            for _ in 0..(CAPTURE_CHUNK_BYTES / 2) {
                out_pcm.extend_from_slice(&sample_bytes);
            }
            return Ok(());
        }
        thread::yield_now();
        Ok(())
    }

    fn close(&mut self) {
        self.closed.store(true, Ordering::Release);
    }
}

impl AudioBackend for MockBackend {
    fn name(&self) -> &'static str {
        "mock"
    }

    fn list_devices(&self) -> Result<Vec<AudioDeviceInfo>, AudioError> {
        Ok(self.devices.clone())
    }

    fn play_pcm(
        &self,
        _format: PcmFormat,
        _pcm: &[u8],
        gain: f32,
        is_cancelled: &dyn Fn() -> bool,
    ) -> Result<(), AudioError> {
        *lock_or_recover(&self.last_gain_bits, "mock_gain") = gain;
        if let Some(barrier) = lock_or_recover(&self.play_barrier, "mock_barrier").clone() {
            barrier.wait();
            while !is_cancelled() {
                thread::yield_now();
            }
            return Ok(());
        }
        if let Some(err) = lock_or_recover(&self.play_error, "mock_play_err").clone() {
            return Err(err);
        }
        self.play_count.fetch_add(1, Ordering::AcqRel);
        Ok(())
    }

    fn open_capture(&self) -> Result<Box<dyn CaptureStream>, AudioError> {
        if let Some(err) = lock_or_recover(&self.capture_open_error, "mock_cap_err").clone() {
            return Err(err);
        }
        let read_error = lock_or_recover(&self.capture_read_error, "mock_cap_read_err").clone();
        Ok(Box::new(MockCapture {
            remaining: self.capture_chunks_to_emit,
            read_error,
            closed: Arc::new(AtomicBool::new(false)),
        }))
    }
}

#[test]
fn wav_parser_accepts_valid_pcm_rejects_corrupt_headers() {
    let valid = build_silent_wav(10);
    let parsed = parse_wav_buffer(&valid);
    assert!(parsed.is_ok());
    if let Ok(wav) = parsed {
        assert_eq!(wav.format.sample_rate, CAPTURE_SAMPLE_RATE_HZ);
        assert_eq!(wav.format.channels, 1);
        assert_eq!(wav.format.sample_kind, PcmSampleKind::S16);
        assert_eq!(wav.data_size, 320);
    }

    assert!(parse_wav_buffer(&[]).is_err());
    assert!(parse_wav_buffer(b"NOT_A_WAV_HEADER_AT_ALL_00000000000000000000").is_err());

    let mut bad_tag = valid.clone();
    if let Some(slot) = bad_tag.get_mut(20..22) {
        slot.copy_from_slice(&0x0007_u16.to_le_bytes());
    }
    assert!(parse_wav_buffer(&bad_tag).is_err());
}

#[test]
fn pcm_conversion_remix_resampling_gain_rms_metering() {
    let Some(src_fmt) = PcmFormat::new(PcmSampleKind::S16, 1, 16_000) else {
        return;
    };
    let Some(dst_fmt) = PcmFormat::new(PcmSampleKind::S16, 2, 32_000) else {
        return;
    };
    let mut src = Vec::new();
    for _ in 0..160 {
        src.extend_from_slice(&16_000_i16.to_le_bytes());
    }
    let converted = convert_pcm(src_fmt, &src, dst_fmt, 0.5);
    assert_eq!(converted.len(), 320 * 4);
    let muted = convert_pcm(src_fmt, &src, dst_fmt, 0.0);
    assert!(muted.iter().all(|&b| b == 0));

    let silent = vec![0_u8; 320];
    assert!(compute_pcm16_rms_level(&silent) < 0.001);
    assert!(compute_pcm16_rms_level(&src) > 0.5);

    let Some(cap_in) = PcmFormat::new(PcmSampleKind::F32, 2, 48_000) else {
        return;
    };
    let mut resampler = StreamingCaptureResampler::new(cap_in, CAPTURE_SAMPLE_RATE_HZ);
    let mut packet = Vec::new();
    for _ in 0..480 {
        packet.extend_from_slice(&0.5_f32.to_le_bytes());
        packet.extend_from_slice(&0.5_f32.to_le_bytes());
    }
    let mut out = Vec::new();
    resampler.process_frames(&packet, 480, false, &mut out);
    assert_eq!(out.len(), 160 * 2);
}

#[test]
fn engine_state_machine_volume_playback_cancellation_teardown() {
    let engine = DesktopAudioEngine::new(MockBackend::ok());
    assert_eq!(engine.playback_state(), PlaybackState::Idle);
    assert_eq!(engine.capture_state(), CaptureState::Idle);

    let vol = engine.set_volume(0.4, false);
    assert!((vol.volume - 0.4).abs() < 1e-6);
    assert!(!vol.muted);

    let wav = build_silent_wav(10);
    let played = engine.play_wav_bytes(&wav, true);
    assert!(matches!(played, Ok(true)));
    assert_eq!(engine.playback_state(), PlaybackState::Idle);

    let invalid = engine.play_wav_bytes(b"short", true);
    assert!(matches!(invalid, Err(ref e) if e.kind == AudioErrorKind::InvalidWav));
    if let Err(err) = invalid {
        let msg = err.to_string();
        assert!(msg.contains(": ") && msg.contains(". "));
    }

    engine.shutdown();
    let after_shutdown = engine.play_wav_bytes(&wav, true);
    assert!(matches!(after_shutdown, Err(ref e) if e.kind == AudioErrorKind::ShuttingDown));
}

#[test]
fn engine_propagates_no_device_permission_mid_capture_unplug_errors() {
    let backend = MockBackend::ok();
    *lock_or_recover(&backend.play_error, "set_play_err") =
        Some(AudioError::no_output_device("No speakers attached"));
    *lock_or_recover(&backend.capture_open_error, "set_cap_err") = Some(
        AudioError::permission_denied("OS privacy policy denied mic"),
    );
    let engine = DesktopAudioEngine::new(backend);

    let play_err = engine.play_wav_bytes(&build_silent_wav(5), true);
    assert!(matches!(play_err, Err(ref e) if e.kind == AudioErrorKind::NoOutputDevice));
    let cap_err = engine.start_mic_capture(Box::new(|_| true));
    assert!(matches!(cap_err, Err(ref e) if e.kind == AudioErrorKind::PermissionDenied));
    engine.shutdown();

    let unplug_backend = MockBackend::ok();
    *lock_or_recover(&unplug_backend.capture_read_error, "set_unplug") =
        Some(AudioError::device_unplugged(true, "USB mic unplugged"));
    let unplug_engine = DesktopAudioEngine::new(unplug_backend);
    let unplug_signal = Arc::new((Mutex::new(false), Condvar::new()));
    let signal_clone = Arc::clone(&unplug_signal);
    let started = unplug_engine.start_mic_capture(Box::new(move |ev| {
        if let MicEvent::Error(err) = ev
            && err.kind == AudioErrorKind::DeviceUnplugged
        {
            let mut seen = lock_or_recover(&signal_clone.0, "unplug_seen");
            *seen = true;
            signal_clone.1.notify_all();
        }
        true
    }));
    assert!(matches!(started, Ok(true)));
    let saw_unplug = {
        let guard = lock_or_recover(&unplug_signal.0, "unplug_wait");
        let (guard, _) =
            match unplug_signal
                .1
                .wait_timeout_while(guard, Duration::from_secs(2), |seen| !*seen)
            {
                Ok(pair) => pair,
                Err(poisoned) => poisoned.into_inner(),
            };
        *guard
    };
    unplug_engine.stop_mic_capture();
    assert!(saw_unplug);
    unplug_engine.shutdown();
}

#[test]
fn engine_concurrent_start_stop_cancellation_probe() {
    let backend = MockBackend::ok();
    let barrier = Arc::new(Barrier::new(2));
    *lock_or_recover(&backend.play_barrier, "set_barrier") = Some(Arc::clone(&barrier));
    let engine = Arc::new(DesktopAudioEngine::new(backend));

    let eng_play = Arc::clone(&engine);
    let wav = build_silent_wav(10);
    let join = thread::spawn(move || eng_play.play_wav_bytes(&wav, true));
    barrier.wait();
    engine.stop_playback();
    let outcome = join.join();
    assert!(matches!(outcome, Ok(Ok(false))));
    engine.shutdown();

    let probe_engine = DesktopAudioEngine::new(MockBackend::ok());
    let report = probe_engine.probe_self_test();
    assert_eq!(report.backend, "mock");
    assert_eq!(report.output_devices, 1);
    assert_eq!(report.input_devices, 1);
    assert_eq!(report.playback, "ok");
    assert_eq!(report.capture, "ok");
    probe_engine.shutdown();
}

#[test]
fn engine_device_switch_playback_unplug_recovery() {
    let backend = MockBackend::ok();
    let play_error = Arc::clone(&backend.play_error);
    *lock_or_recover(&play_error, "set_unplug_play") = Some(AudioError::device_unplugged(
        false,
        "USB headset disconnected",
    ));
    let engine = DesktopAudioEngine::new(backend);
    let wav = build_silent_wav(10);

    let unplugged = engine.play_wav_bytes(&wav, true);
    assert!(matches!(
        unplugged,
        Err(ref e) if e.kind == AudioErrorKind::DeviceUnplugged
    ));
    if let Err(err) = unplugged {
        let msg = err.to_string();
        assert!(msg.contains("Audio playback interrupted: "));
        assert!(msg.contains(". "));
    }
    assert_eq!(engine.playback_state(), PlaybackState::Idle);

    // After switching/reconnecting the output device, subsequent playback succeeds cleanly.
    *lock_or_recover(&play_error, "clear_unplug_play") = None;
    let recovered = engine.play_wav_bytes(&wav, true);
    assert!(matches!(recovered, Ok(true)));
    assert_eq!(engine.playback_state(), PlaybackState::Idle);
    engine.shutdown();
}

#[cfg(any(target_os = "linux", windows))]
#[test]
fn native_backend_journey_4_cold_interruption_error_recovery() {
    let engine = DesktopAudioEngine::new(super::NativeAudioBackend::default());
    assert_eq!(engine.playback_state(), PlaybackState::Idle);
    assert_eq!(engine.capture_state(), CaptureState::Idle);

    // Cold/empty state: idempotent stops when idle and non-panicking device enumeration.
    engine.stop_playback();
    engine.stop_mic_capture();
    let devices = engine.list_devices();
    assert!(devices.is_ok());

    // Volume clamping and mute toggles on real native engine.
    let muted = engine.set_volume(0.35, true);
    assert!(muted.muted && (muted.volume - 0.35).abs() < 1e-6);
    assert!((engine.set_volume(2.0, false).volume - 1.0).abs() < 1e-6);
    assert!((engine.set_volume(-1.0, false).volume - 0.0).abs() < 1e-6);
    let restored = engine.set_volume(1.0, false);
    assert!(!restored.muted && (restored.volume - 1.0).abs() < 1e-6);

    // Error recovery: invalid WAV rejected with structured <Failure>: <Cause>. <Fix>.
    let invalid = engine.play_wav_bytes(b"bad", true);
    assert!(matches!(
        invalid,
        Err(ref e) if e.kind == AudioErrorKind::InvalidWav
    ));

    // Rapid fire-and-forget queueing + immediate cancellation does not deadlock.
    let wav = build_silent_wav(10);
    for _ in 0..3 {
        let queued = engine.play_wav_bytes(&wav, false);
        assert!(queued.is_ok());
        engine.stop_playback();
    }

    // Real native self-test probe completes cleanly on both desktop and headless hosts.
    let report = engine.probe_self_test();
    assert_ne!(report.backend, "");
    assert!(report.playback == "ok" || report.playback.contains(": "));
    assert!(report.capture == "ok" || report.capture.contains(": "));
    engine.shutdown();
}

struct PartialThenErrorCapture {
    emitted_partial: bool,
}

impl CaptureStream for PartialThenErrorCapture {
    fn read_pcm16_mono(
        &mut self,
        _stop_flag: &AtomicBool,
        out_pcm: &mut Vec<u8>,
    ) -> Result<(), AudioError> {
        if !self.emitted_partial {
            self.emitted_partial = true;
            // Buffer fewer bytes than CAPTURE_CHUNK_BYTES so tail flush would trigger if stop_flag stayed false.
            out_pcm.extend_from_slice(&[1, 2, 3, 4, 5, 6, 7, 8]);
            return Ok(());
        }
        Err(AudioError::device_unplugged(true, "USB mic disconnected"))
    }

    fn close(&mut self) {}
}

struct PartialErrorBackend;

impl AudioBackend for PartialErrorBackend {
    fn name(&self) -> &'static str {
        "partial-err-mock"
    }

    fn list_devices(&self) -> Result<Vec<AudioDeviceInfo>, AudioError> {
        Ok(Vec::new())
    }

    fn play_pcm(
        &self,
        _format: PcmFormat,
        _pcm: &[u8],
        _gain: f32,
        _is_cancelled: &dyn Fn() -> bool,
    ) -> Result<(), AudioError> {
        Ok(())
    }

    fn open_capture(&self) -> Result<Box<dyn CaptureStream>, AudioError> {
        Ok(Box::new(PartialThenErrorCapture {
            emitted_partial: false,
        }))
    }
}

#[test]
fn capture_read_error_skips_tail_flush_and_ends_with_closed() {
    let engine = DesktopAudioEngine::new(PartialErrorBackend);
    let log = Arc::new((Mutex::new(Vec::<&'static str>::new()), Condvar::new()));
    let log_cb = Arc::clone(&log);

    let started = engine.start_mic_capture(Box::new(move |ev| {
        let tag = match ev {
            MicEvent::Frame(_) => "frame",
            MicEvent::Error(_) => "error",
            MicEvent::Closed => "closed",
        };
        let mut events = lock_or_recover(&log_cb.0, "capture_err_log");
        events.push(tag);
        if tag == "closed" {
            log_cb.1.notify_all();
        }
        true
    }));
    assert!(matches!(started, Ok(true)));

    let events = {
        let guard = lock_or_recover(&log.0, "capture_err_wait");
        let (guard, _) = match log
            .1
            .wait_timeout_while(guard, Duration::from_secs(2), |ev| {
                ev.last().copied() != Some("closed")
            }) {
            Ok(pair) => pair,
            Err(poisoned) => poisoned.into_inner(),
        };
        guard.clone()
    };
    engine.stop_mic_capture();
    engine.shutdown();

    assert_eq!(events, vec!["error", "closed"]);
}

#[test]
fn capture_rapid_restart_closes_prior_session_before_new_session() {
    let engine = DesktopAudioEngine::new(MockBackend::ok());
    let first_closed = Arc::new(AtomicBool::new(false));
    let first_closed_cb = Arc::clone(&first_closed);

    let started1 = engine.start_mic_capture(Box::new(move |ev| {
        if matches!(ev, MicEvent::Closed) {
            first_closed_cb.store(true, Ordering::Release);
        }
        true
    }));
    assert!(matches!(started1, Ok(true)));

    let second_closed = Arc::new(AtomicBool::new(false));
    let second_closed_cb = Arc::clone(&second_closed);
    let started2 = engine.start_mic_capture(Box::new(move |ev| {
        if matches!(ev, MicEvent::Closed) {
            second_closed_cb.store(true, Ordering::Release);
        }
        true
    }));
    assert!(matches!(started2, Ok(true)));
    assert!(first_closed.load(Ordering::Acquire));

    engine.stop_mic_capture();
    assert!(second_closed.load(Ordering::Acquire));
    engine.shutdown();
}
