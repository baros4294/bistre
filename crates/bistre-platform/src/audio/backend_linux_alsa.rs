//! Runtime `dlopen` ALSA (`libasound.so.2`) fallback playback and
//! 16 kHz mono capture backend for Linux.

use std::ffi::{CStr, c_char, c_int, c_uint, c_void};
use std::ptr;
use std::sync::OnceLock;
use std::sync::atomic::{AtomicBool, Ordering};

use super::backend_linux::load_sym;
use super::pcm::{CAPTURE_CHUNK_BYTES, CAPTURE_SAMPLE_RATE_HZ, PcmFormat};
use super::{AudioError, CaptureStream};

const SND_PCM_STREAM_PLAYBACK: c_int = 0;
const SND_PCM_STREAM_CAPTURE: c_int = 1;
const SND_PCM_FORMAT_S16_LE: c_int = 2;
const SND_PCM_ACCESS_RW_INTERLEAVED: c_int = 3;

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

pub(super) struct AlsaLib {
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

static ALSA_LIB: OnceLock<Option<AlsaLib>> = OnceLock::new();

#[expect(unsafe_code, reason = "Loading documented ALSA PCM API symbols.")]
unsafe fn load_alsa_symbols(handle: *mut c_void) -> Option<AlsaLib> {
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
}

pub(super) fn alsa_lib() -> Option<&'static AlsaLib> {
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
            #[expect(
                unsafe_code,
                reason = "Resolving ALSA symbols and releasing handle via dlclose on failure."
            )]
            // SAFETY: `handle` is non-null and closed if symbol resolution fails.
            let loaded = unsafe { load_alsa_symbols(handle) };
            if loaded.is_none() {
                #[expect(unsafe_code, reason = "Closing failed dlopen handle to avoid leak.")]
                // SAFETY: `handle` failed symbol loading and is not retained.
                unsafe {
                    let _rc = libc::dlclose(handle);
                }
            }
            loaded
        })
        .as_ref()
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

pub(super) fn play_via_alsa(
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

    let align = usize::from(fmt.block_align).max(1);
    let chunk_frames = ((fmt.sample_rate as usize) / 25).max(1);
    let mut result = Ok(());
    'chunks: for chunk in pcm_s16.chunks(chunk_frames.saturating_mul(align)) {
        let total_frames = chunk.len() / align;
        let mut offset_frames = 0_usize;
        let mut recoveries = 0_u8;
        while offset_frames < total_frames {
            if is_cancelled() {
                #[expect(unsafe_code, reason = "Dropping ALSA stream on cancellation.")]
                // SAFETY: `handle` is open and closed immediately after drop.
                unsafe {
                    let _drop_rc = (lib.drop_pcm)(handle);
                    let _close_rc = (lib.close)(handle);
                }
                return Ok(());
            }
            let remaining = total_frames - offset_frames;
            let Some(slice) = chunk.get(offset_frames.saturating_mul(align)..) else {
                break;
            };
            #[expect(unsafe_code, reason = "Writing interleaved PCM16 frames to ALSA.")]
            // SAFETY: `slice` contains at least `remaining * align` readable bytes.
            let written =
                unsafe { (lib.writei)(handle, slice.as_ptr().cast::<c_void>(), remaining) };
            if written > 0 {
                let advanced = usize::try_from(written).unwrap_or(remaining).min(remaining);
                offset_frames = offset_frames.saturating_add(advanced);
                recoveries = 0;
                continue;
            }
            let err_code = if written < 0 {
                c_int::try_from(written).unwrap_or(-libc::EIO)
            } else {
                -libc::EPIPE
            };
            recoveries = recoveries.saturating_add(1);
            if recoveries > 3 {
                result = Err(map_alsa_error(lib, err_code, false, true));
                break 'chunks;
            }
            #[expect(unsafe_code, reason = "Recovering ALSA underrun/suspend.")]
            // SAFETY: `handle` is valid.
            let rec = unsafe { (lib.recover)(handle, err_code, 1) };
            if rec < 0 {
                result = Err(map_alsa_error(lib, rec, false, true));
                break 'chunks;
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

pub(super) struct AlsaCaptureStream {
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

pub(super) fn open_alsa_capture(
    lib: &'static AlsaLib,
) -> Result<Box<dyn CaptureStream>, AudioError> {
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
    if open_rc < 0 || handle.is_null() {
        return Err(map_alsa_error(lib, open_rc, true, false));
    }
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
    Err(map_alsa_error(lib, param_rc, true, false))
}
