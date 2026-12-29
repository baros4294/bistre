//! Native Linux desktop audio backend using runtime `dlopen` against
//! `libpulse-simple.so.0` (`PulseAudio` and `PipeWire` `pipewire-pulse`) with
//! direct `libasound.so.2` (ALSA) fallback. Zero hard link dependencies so
//! headless Linux systems load `libbistre_ffi.so` cleanly.

use std::ffi::{CStr, c_char, c_int, c_uint, c_void};
use std::ptr;
use std::sync::OnceLock;
use std::sync::atomic::{AtomicBool, Ordering};

use super::pcm::{
    CAPTURE_CHUNK_BYTES, CAPTURE_SAMPLE_RATE_HZ, PcmFormat, PcmSampleKind, convert_pcm,
};
use super::{AudioBackend, AudioDeviceInfo, AudioDeviceKind, AudioError, CaptureStream};

const PA_STREAM_PLAYBACK: c_int = 1;
const PA_STREAM_RECORD: c_int = 2;
const PA_SAMPLE_S16LE: c_int = 3;
const PA_ERR_ACCESS: c_int = 1;
const PA_ERR_NOENTITY: c_int = 5;
const PA_ERR_CONNECTIONREFUSED: c_int = 6;
const PA_ERR_KILLED: c_int = 12;
const PA_ERR_CONNECTIONTERMINATED: c_int = 11;

const SND_PCM_STREAM_PLAYBACK: c_int = 0;
const SND_PCM_STREAM_CAPTURE: c_int = 1;
const SND_PCM_FORMAT_S16_LE: c_int = 2;
const SND_PCM_ACCESS_RW_INTERLEAVED: c_int = 3;

#[repr(C)]
struct PaSampleSpec {
    format: c_int,
    rate: u32,
    channels: u8,
}

#[repr(C)]
struct PaBufferAttr {
    maxlength: u32,
    tlength: u32,
    prebuf: u32,
    minreq: u32,
    fragsize: u32,
}

type PaSimpleNewFn = unsafe extern "C" fn(
    server: *const c_char,
    name: *const c_char,
    dir: c_int,
    dev: *const c_char,
    stream_name: *const c_char,
    ss: *const PaSampleSpec,
    map: *const c_void,
    attr: *const PaBufferAttr,
    error: *mut c_int,
) -> *mut c_void;
type PaSimpleWriteFn = unsafe extern "C" fn(
    s: *mut c_void,
    data: *const c_void,
    bytes: usize,
    error: *mut c_int,
) -> c_int;
type PaSimpleReadFn = unsafe extern "C" fn(
    s: *mut c_void,
    data: *mut c_void,
    bytes: usize,
    error: *mut c_int,
) -> c_int;
type PaSimpleDrainFn = unsafe extern "C" fn(s: *mut c_void, error: *mut c_int) -> c_int;
type PaSimpleFlushFn = unsafe extern "C" fn(s: *mut c_void, error: *mut c_int) -> c_int;
type PaSimpleFreeFn = unsafe extern "C" fn(s: *mut c_void);
type PaStrerrorFn = unsafe extern "C" fn(error: c_int) -> *const c_char;

struct PulseSimpleLib {
    new: PaSimpleNewFn,
    write: PaSimpleWriteFn,
    read: PaSimpleReadFn,
    drain: PaSimpleDrainFn,
    flush: PaSimpleFlushFn,
    free: PaSimpleFreeFn,
    strerror: PaStrerrorFn,
}

#[expect(
    unsafe_code,
    reason = "Function pointers from dlopen are process-global and thread-safe."
)]
// SAFETY: Resolved symbol pointers from `libpulse-simple.so.0` are immutable for process lifetime.
unsafe impl Send for PulseSimpleLib {}
#[expect(
    unsafe_code,
    reason = "Function pointers from dlopen are process-global and thread-safe."
)]
// SAFETY: Resolved symbol pointers from `libpulse-simple.so.0` are immutable for process lifetime.
unsafe impl Sync for PulseSimpleLib {}

type SndPcmOpenFn = unsafe extern "C" fn(
    pcmp: *mut *mut c_void,
    name: *const c_char,
    stream: c_int,
    mode: c_int,
) -> c_int;
type SndPcmSetParamsFn = unsafe extern "C" fn(
    pcm: *mut c_void,
    format: c_int,
    access: c_int,
    channels: c_uint,
    rate: c_uint,
    soft_resample: c_int,
    latency: c_uint,
) -> c_int;
type SndPcmWriteiFn =
    unsafe extern "C" fn(pcm: *mut c_void, buffer: *const c_void, size: usize) -> isize;
type SndPcmReadiFn =
    unsafe extern "C" fn(pcm: *mut c_void, buffer: *mut c_void, size: usize) -> isize;
type SndPcmDrainFn = unsafe extern "C" fn(pcm: *mut c_void) -> c_int;
type SndPcmDropFn = unsafe extern "C" fn(pcm: *mut c_void) -> c_int;
type SndPcmRecoverFn = unsafe extern "C" fn(pcm: *mut c_void, err: c_int, silent: c_int) -> c_int;
type SndPcmCloseFn = unsafe extern "C" fn(pcm: *mut c_void) -> c_int;
type SndStrerrorFn = unsafe extern "C" fn(errnum: c_int) -> *const c_char;

struct AlsaLib {
    open: SndPcmOpenFn,
    set_params: SndPcmSetParamsFn,
    writei: SndPcmWriteiFn,
    readi: SndPcmReadiFn,
    drain: SndPcmDrainFn,
    drop_pcm: SndPcmDropFn,
    recover: SndPcmRecoverFn,
    close: SndPcmCloseFn,
    strerror: SndStrerrorFn,
}

#[expect(
    unsafe_code,
    reason = "Function pointers from dlopen are process-global and thread-safe."
)]
// SAFETY: Resolved symbol pointers from `libasound.so.2` are immutable for process lifetime.
unsafe impl Send for AlsaLib {}
#[expect(
    unsafe_code,
    reason = "Function pointers from dlopen are process-global and thread-safe."
)]
// SAFETY: Resolved symbol pointers from `libasound.so.2` are immutable for process lifetime.
unsafe impl Sync for AlsaLib {}

static PULSE_LIB: OnceLock<Option<PulseSimpleLib>> = OnceLock::new();
static ALSA_LIB: OnceLock<Option<AlsaLib>> = OnceLock::new();

#[expect(unsafe_code, reason = "Dynamic symbol lookup via libc::dlsym.")]
unsafe fn load_sym<T: Copy>(handle: *mut c_void, name: &CStr) -> Option<T> {
    // SAFETY: `handle` is a valid dlopen handle and `name` is a NUL-terminated C string.
    let ptr = unsafe { libc::dlsym(handle, name.as_ptr()) };
    if ptr.is_null() {
        return None;
    }
    // SAFETY: Caller specifies the exact C ABI function pointer type matching `name`.
    Some(unsafe { core::mem::transmute_copy::<*mut c_void, T>(&ptr) })
}

fn pulse_lib() -> Option<&'static PulseSimpleLib> {
    PULSE_LIB
        .get_or_init(|| {
            #[expect(
                unsafe_code,
                reason = "Runtime optional dlopen of libpulse-simple.so.0."
            )]
            // SAFETY: Literal C string is NUL-terminated for static lifetime.
            let handle = unsafe {
                libc::dlopen(
                    c"libpulse-simple.so.0".as_ptr(),
                    libc::RTLD_NOW | libc::RTLD_LOCAL,
                )
            };
            if handle.is_null() {
                return None;
            }
            #[expect(
                unsafe_code,
                reason = "Loading documented PulseAudio simple API symbols."
            )]
            // SAFETY: `handle` is non-null and symbols match official `pulse/simple.h` signatures.
            unsafe {
                Some(PulseSimpleLib {
                    new: load_sym(handle, c"pa_simple_new")?,
                    write: load_sym(handle, c"pa_simple_write")?,
                    read: load_sym(handle, c"pa_simple_read")?,
                    drain: load_sym(handle, c"pa_simple_drain")?,
                    flush: load_sym(handle, c"pa_simple_flush")?,
                    free: load_sym(handle, c"pa_simple_free")?,
                    strerror: load_sym(handle, c"pa_strerror")?,
                })
            }
        })
        .as_ref()
}

fn alsa_lib() -> Option<&'static AlsaLib> {
    ALSA_LIB
        .get_or_init(|| {
            #[expect(unsafe_code, reason = "Runtime optional dlopen of libasound.so.2.")]
            // SAFETY: Literal C string is NUL-terminated for static lifetime.
            let handle = unsafe {
                libc::dlopen(
                    c"libasound.so.2".as_ptr(),
                    libc::RTLD_NOW | libc::RTLD_LOCAL,
                )
            };
            if handle.is_null() {
                return None;
            }
            #[expect(unsafe_code, reason = "Loading documented ALSA PCM API symbols.")]
            // SAFETY: `handle` is non-null and symbols match official `alsa/asoundlib.h` signatures.
            unsafe {
                Some(AlsaLib {
                    open: load_sym(handle, c"snd_pcm_open")?,
                    set_params: load_sym(handle, c"snd_pcm_set_params")?,
                    writei: load_sym(handle, c"snd_pcm_writei")?,
                    readi: load_sym(handle, c"snd_pcm_readi")?,
                    drain: load_sym(handle, c"snd_pcm_drain")?,
                    drop_pcm: load_sym(handle, c"snd_pcm_drop")?,
                    recover: load_sym(handle, c"snd_pcm_recover")?,
                    close: load_sym(handle, c"snd_pcm_close")?,
                    strerror: load_sym(handle, c"snd_strerror")?,
                })
            }
        })
        .as_ref()
}

fn pa_err_text(lib: &PulseSimpleLib, code: c_int) -> String {
    #[expect(
        unsafe_code,
        reason = "Calling pa_strerror on a PulseAudio error code."
    )]
    // SAFETY: `pa_strerror` returns a static NUL-terminated C string or null.
    let ptr = unsafe { (lib.strerror)(code) };
    if ptr.is_null() {
        return format!("PulseAudio error {code}");
    }
    #[expect(
        unsafe_code,
        reason = "Converting static pa_strerror pointer to UTF-8."
    )]
    // SAFETY: `ptr` is non-null and guaranteed NUL-terminated by libpulse.
    unsafe { CStr::from_ptr(ptr) }
        .to_string_lossy()
        .into_owned()
}

fn map_pa_error(
    lib: &PulseSimpleLib,
    code: c_int,
    is_capture: bool,
    mid_stream: bool,
) -> AudioError {
    let text = pa_err_text(lib, code);
    if code == PA_ERR_ACCESS {
        return AudioError::permission_denied(format!(
            "PulseAudio/PipeWire denied access ({text})"
        ));
    }
    if mid_stream && (code == PA_ERR_KILLED || code == PA_ERR_CONNECTIONTERMINATED) {
        return AudioError::device_unplugged(
            is_capture,
            format!("PulseAudio/PipeWire stream ended ({text})"),
        );
    }
    let cause = if code == PA_ERR_CONNECTIONREFUSED || code == PA_ERR_NOENTITY {
        format!("No active PulseAudio/PipeWire device ({text})")
    } else {
        format!("PulseAudio/PipeWire error ({text})")
    };
    if is_capture {
        AudioError::no_input_device(cause)
    } else {
        AudioError::no_output_device(cause)
    }
}

fn alsa_err_text(lib: &AlsaLib, code: c_int) -> String {
    #[expect(unsafe_code, reason = "Calling snd_strerror on an ALSA error code.")]
    // SAFETY: `snd_strerror` returns a static NUL-terminated C string or null.
    let ptr = unsafe { (lib.strerror)(code) };
    if ptr.is_null() {
        return format!("ALSA error {code}");
    }
    #[expect(
        unsafe_code,
        reason = "Converting static snd_strerror pointer to UTF-8."
    )]
    // SAFETY: `ptr` is non-null and guaranteed NUL-terminated by libasound.
    unsafe { CStr::from_ptr(ptr) }
        .to_string_lossy()
        .into_owned()
}

fn map_alsa_error(lib: &AlsaLib, code: c_int, is_capture: bool, mid_stream: bool) -> AudioError {
    let text = alsa_err_text(lib, code);
    let errno_abs = code.unsigned_abs().cast_signed();
    if errno_abs == libc::EACCES || errno_abs == libc::EPERM {
        return AudioError::permission_denied(format!("ALSA denied access ({text})"));
    }
    if mid_stream && (errno_abs == libc::ENODEV || errno_abs == libc::ESTRPIPE) {
        return AudioError::device_unplugged(is_capture, format!("ALSA device lost ({text})"));
    }
    let cause = format!("ALSA audio device unavailable ({text})");
    if is_capture {
        AudioError::no_input_device(cause)
    } else {
        AudioError::no_output_device(cause)
    }
}

fn play_via_pulse(
    lib: &PulseSimpleLib,
    fmt: PcmFormat,
    pcm_s16: &[u8],
    is_cancelled: &dyn Fn() -> bool,
) -> Result<(), AudioError> {
    let spec = PaSampleSpec {
        format: PA_SAMPLE_S16LE,
        rate: fmt.sample_rate,
        channels: u8::try_from(fmt.channels).unwrap_or(2),
    };
    let mut err_code: c_int = 0;
    #[expect(unsafe_code, reason = "Opening PulseAudio playback stream.")]
    // SAFETY: All C string literals and pointers are valid for the duration of `pa_simple_new`.
    let handle = unsafe {
        (lib.new)(
            ptr::null(),
            c"Bistre".as_ptr(),
            PA_STREAM_PLAYBACK,
            ptr::null(),
            c"Playback".as_ptr(),
            &raw const spec,
            ptr::null(),
            ptr::null(),
            &raw mut err_code,
        )
    };
    if handle.is_null() {
        return Err(map_pa_error(lib, err_code, false, false));
    }

    let chunk_bytes = usize::from(fmt.block_align)
        .saturating_mul((fmt.sample_rate as usize) / 25)
        .max(usize::from(fmt.block_align));
    let mut result = Ok(());
    for chunk in pcm_s16.chunks(chunk_bytes) {
        if is_cancelled() {
            #[expect(unsafe_code, reason = "Flushing PulseAudio stream on cancel.")]
            // SAFETY: `handle` is an open `pa_simple` stream.
            unsafe {
                let mut flush_err: c_int = 0;
                let _rc = (lib.flush)(handle, &raw mut flush_err);
                (lib.free)(handle);
            }
            return Ok(());
        }
        #[expect(
            unsafe_code,
            reason = "Writing PCM16 chunk to PulseAudio playback stream."
        )]
        // SAFETY: `handle` is open and `chunk` is a valid readable slice.
        let rc = unsafe {
            (lib.write)(
                handle,
                chunk.as_ptr().cast::<c_void>(),
                chunk.len(),
                &raw mut err_code,
            )
        };
        if rc < 0 {
            result = Err(map_pa_error(lib, err_code, false, true));
            break;
        }
    }
    if result.is_ok() && !is_cancelled() {
        #[expect(unsafe_code, reason = "Draining PulseAudio playback stream.")]
        // SAFETY: `handle` is an open `pa_simple` stream.
        let rc = unsafe { (lib.drain)(handle, &raw mut err_code) };
        if rc < 0 {
            result = Err(map_pa_error(lib, err_code, false, true));
        }
    }
    #[expect(unsafe_code, reason = "Freeing PulseAudio playback stream.")]
    // SAFETY: `handle` is freed exactly once before returning.
    unsafe {
        (lib.free)(handle)
    };
    result
}

fn play_via_alsa(
    lib: &AlsaLib,
    fmt: PcmFormat,
    pcm_s16: &[u8],
    is_cancelled: &dyn Fn() -> bool,
) -> Result<(), AudioError> {
    let mut handle: *mut c_void = ptr::null_mut();
    #[expect(unsafe_code, reason = "Opening ALSA default playback PCM device.")]
    // SAFETY: `handle` out-pointer and `"default"` C string are valid.
    let open_rc = unsafe {
        (lib.open)(
            &raw mut handle,
            c"default".as_ptr(),
            SND_PCM_STREAM_PLAYBACK,
            0,
        )
    };
    if open_rc < 0 || handle.is_null() {
        return Err(map_alsa_error(lib, open_rc, false, false));
    }
    #[expect(
        unsafe_code,
        reason = "Configuring ALSA S16_LE interleaved playback parameters."
    )]
    // SAFETY: `handle` is a valid open `snd_pcm_t`.
    let param_rc = unsafe {
        (lib.set_params)(
            handle,
            SND_PCM_FORMAT_S16_LE,
            SND_PCM_ACCESS_RW_INTERLEAVED,
            c_uint::from(fmt.channels),
            fmt.sample_rate,
            1,
            50_000,
        )
    };
    if param_rc < 0 {
        #[expect(unsafe_code, reason = "Closing ALSA handle after parameter failure.")]
        // SAFETY: `handle` is valid and closed once.
        unsafe {
            let _rc = (lib.close)(handle);
        }
        return Err(map_alsa_error(lib, param_rc, false, false));
    }

    let align = usize::from(fmt.block_align);
    let chunk_frames = ((fmt.sample_rate as usize) / 25).max(1);
    let mut result = Ok(());
    for chunk in pcm_s16.chunks(chunk_frames.saturating_mul(align)) {
        if is_cancelled() {
            #[expect(unsafe_code, reason = "Dropping ALSA stream on cancellation.")]
            // SAFETY: `handle` is open and closed immediately after drop.
            unsafe {
                let _drop_rc = (lib.drop_pcm)(handle);
                let _close_rc = (lib.close)(handle);
            }
            return Ok(());
        }
        let frames = chunk.len() / align;
        #[expect(unsafe_code, reason = "Writing interleaved PCM16 frames to ALSA.")]
        // SAFETY: `chunk` contains at least `frames * align` readable bytes.
        let written = unsafe { (lib.writei)(handle, chunk.as_ptr().cast::<c_void>(), frames) };
        if written < 0 {
            let err_code = c_int::try_from(written).unwrap_or(-libc::EIO);
            #[expect(unsafe_code, reason = "Recovering ALSA underrun/suspend once.")]
            // SAFETY: `handle` is valid.
            let rec = unsafe { (lib.recover)(handle, err_code, 1) };
            if rec < 0 {
                result = Err(map_alsa_error(lib, rec, false, true));
                break;
            }
            #[expect(unsafe_code, reason = "Retrying ALSA write after recovery.")]
            // SAFETY: `chunk` contains at least `frames * align` readable bytes.
            let retry_written =
                unsafe { (lib.writei)(handle, chunk.as_ptr().cast::<c_void>(), frames) };
            if retry_written < 0 {
                let retry_err = c_int::try_from(retry_written).unwrap_or(-libc::EIO);
                result = Err(map_alsa_error(lib, retry_err, false, true));
                break;
            }
        }
    }
    if result.is_ok() && !is_cancelled() {
        #[expect(unsafe_code, reason = "Draining ALSA playback stream.")]
        // SAFETY: `handle` is valid.
        unsafe {
            let _rc = (lib.drain)(handle);
        }
    }
    #[expect(unsafe_code, reason = "Closing ALSA playback handle.")]
    // SAFETY: `handle` is closed exactly once.
    unsafe {
        let _rc = (lib.close)(handle);
    }
    result
}

struct PulseCaptureStream {
    lib: &'static PulseSimpleLib,
    handle: *mut c_void,
}

#[expect(
    unsafe_code,
    reason = "PulseSimple handle is owned exclusively by one capture thread."
)]
// SAFETY: `handle` is never shared concurrently across threads; moved once into capture worker.
unsafe impl Send for PulseCaptureStream {}

impl CaptureStream for PulseCaptureStream {
    fn read_pcm16_mono(
        &mut self,
        stop_flag: &AtomicBool,
        out_pcm: &mut Vec<u8>,
    ) -> Result<(), AudioError> {
        if self.handle.is_null() || stop_flag.load(Ordering::Acquire) {
            return Ok(());
        }
        let mut buf = [0_u8; CAPTURE_CHUNK_BYTES];
        let mut err_code: c_int = 0;
        #[expect(
            unsafe_code,
            reason = "Reading 16 kHz mono S16_LE PCM from PulseAudio."
        )]
        // SAFETY: `handle` is open and `buf` is writable for `buf.len()` bytes.
        let rc = unsafe {
            (self.lib.read)(
                self.handle,
                buf.as_mut_ptr().cast::<c_void>(),
                buf.len(),
                &raw mut err_code,
            )
        };
        if rc < 0 {
            return Err(map_pa_error(self.lib, err_code, true, true));
        }
        out_pcm.extend_from_slice(&buf);
        Ok(())
    }

    fn close(&mut self) {
        if !self.handle.is_null() {
            #[expect(unsafe_code, reason = "Freeing PulseAudio capture handle.")]
            // SAFETY: `handle` is non-null and nulled out immediately after free.
            unsafe {
                (self.lib.free)(self.handle)
            };
            self.handle = ptr::null_mut();
        }
    }
}

impl Drop for PulseCaptureStream {
    fn drop(&mut self) {
        self.close();
    }
}

struct AlsaCaptureStream {
    lib: &'static AlsaLib,
    handle: *mut c_void,
}

#[expect(
    unsafe_code,
    reason = "ALSA capture handle is owned exclusively by one capture thread."
)]
// SAFETY: `handle` is never shared concurrently across threads; moved once into capture worker.
unsafe impl Send for AlsaCaptureStream {}

impl CaptureStream for AlsaCaptureStream {
    fn read_pcm16_mono(
        &mut self,
        stop_flag: &AtomicBool,
        out_pcm: &mut Vec<u8>,
    ) -> Result<(), AudioError> {
        if self.handle.is_null() || stop_flag.load(Ordering::Acquire) {
            return Ok(());
        }
        let frames = CAPTURE_CHUNK_BYTES / 2;
        let mut buf = vec![0_u8; CAPTURE_CHUNK_BYTES];
        #[expect(unsafe_code, reason = "Reading 16 kHz mono S16_LE PCM from ALSA.")]
        // SAFETY: `handle` is open and `buf` has space for `frames * 2` bytes.
        let read_frames =
            unsafe { (self.lib.readi)(self.handle, buf.as_mut_ptr().cast::<c_void>(), frames) };
        if read_frames < 0 {
            let err_code = c_int::try_from(read_frames).unwrap_or(-libc::EIO);
            #[expect(unsafe_code, reason = "Recovering ALSA overrun once.")]
            // SAFETY: `handle` is valid.
            let rec = unsafe { (self.lib.recover)(self.handle, err_code, 1) };
            if rec < 0 {
                return Err(map_alsa_error(self.lib, rec, true, true));
            }
            return Ok(());
        }
        let byte_len = usize::try_from(read_frames)
            .unwrap_or(0)
            .saturating_mul(2)
            .min(buf.len());
        out_pcm.extend_from_slice(buf.get(..byte_len).unwrap_or(&[]));
        Ok(())
    }

    fn close(&mut self) {
        if !self.handle.is_null() {
            #[expect(unsafe_code, reason = "Closing ALSA capture handle.")]
            // SAFETY: `handle` is non-null and nulled out immediately after close.
            unsafe {
                let _drop_rc = (self.lib.drop_pcm)(self.handle);
                let _close_rc = (self.lib.close)(self.handle);
            }
            self.handle = ptr::null_mut();
        }
    }
}

impl Drop for AlsaCaptureStream {
    fn drop(&mut self) {
        self.close();
    }
}

fn parse_proc_asound_cards() -> Vec<AudioDeviceInfo> {
    let Ok(text) = std::fs::read_to_string("/proc/asound/cards") else {
        return Vec::new();
    };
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
            let spec = PaSampleSpec {
                format: PA_SAMPLE_S16LE,
                rate: CAPTURE_SAMPLE_RATE_HZ,
                channels: 1,
            };
            let attr = PaBufferAttr {
                maxlength: u32::MAX,
                tlength: u32::MAX,
                prebuf: u32::MAX,
                minreq: u32::MAX,
                fragsize: u32::try_from(CAPTURE_CHUNK_BYTES).unwrap_or(3_200),
            };
            let mut err_code: c_int = 0;
            #[expect(unsafe_code, reason = "Opening PulseAudio 16 kHz mono capture stream.")]
            // SAFETY: All C string literals and struct pointers are valid for `pa_simple_new`.
            let handle = unsafe {
                (lib.new)(
                    ptr::null(),
                    c"Bistre".as_ptr(),
                    PA_STREAM_RECORD,
                    ptr::null(),
                    c"Microphone".as_ptr(),
                    &raw const spec,
                    ptr::null(),
                    &raw const attr,
                    &raw mut err_code,
                )
            };
            if !handle.is_null() {
                return Ok(Box::new(PulseCaptureStream { lib, handle }));
            }
            last_err = Some(map_pa_error(lib, err_code, true, false));
        }

        if let Some(lib) = alsa_lib() {
            let mut handle: *mut c_void = ptr::null_mut();
            #[expect(unsafe_code, reason = "Opening ALSA default capture PCM device.")]
            // SAFETY: `handle` out-pointer and `"default"` C string are valid.
            let open_rc = unsafe {
                (lib.open)(
                    &raw mut handle,
                    c"default".as_ptr(),
                    SND_PCM_STREAM_CAPTURE,
                    0,
                )
            };
            if open_rc >= 0 && !handle.is_null() {
                #[expect(unsafe_code, reason = "Configuring ALSA 16 kHz mono S16_LE capture.")]
                // SAFETY: `handle` is an open `snd_pcm_t`.
                let param_rc = unsafe {
                    (lib.set_params)(
                        handle,
                        SND_PCM_FORMAT_S16_LE,
                        SND_PCM_ACCESS_RW_INTERLEAVED,
                        1,
                        CAPTURE_SAMPLE_RATE_HZ,
                        1,
                        100_000,
                    )
                };
                if param_rc >= 0 {
                    return Ok(Box::new(AlsaCaptureStream { lib, handle }));
                }
                #[expect(unsafe_code, reason = "Closing ALSA handle after capture param error.")]
                // SAFETY: `handle` is valid and closed once.
                unsafe {
                    let _rc = (lib.close)(handle);
                }
                last_err = Some(map_alsa_error(lib, param_rc, true, false));
            } else {
                last_err = Some(map_alsa_error(lib, open_rc, true, false));
            }
        }

        Err(last_err.unwrap_or_else(|| {
            AudioError::no_input_device(
                "Neither libpulse-simple.so.0 nor libasound.so.2 is available",
            )
        }))
    }
}
