//! Runtime `dlopen` PulseAudio/PipeWire (`libpulse-simple.so.0`) playback and
//! 16 kHz mono capture backend for Linux.

use std::ffi::{CStr, c_char, c_int, c_void};
use std::ptr;
use std::sync::OnceLock;
use std::sync::atomic::{AtomicBool, Ordering};

use super::backend_linux::load_sym;
use super::pcm::{CAPTURE_CHUNK_BYTES, CAPTURE_SAMPLE_RATE_HZ, PcmFormat};
use super::{AudioError, CaptureStream};

const PA_STREAM_PLAYBACK: c_int = 1;
const PA_STREAM_RECORD: c_int = 2;
const PA_SAMPLE_S16LE: c_int = 3;
const PA_ERR_ACCESS: c_int = 1;
const PA_ERR_NOENTITY: c_int = 5;
const PA_ERR_CONNECTIONREFUSED: c_int = 6;
const PA_ERR_CONNECTIONTERMINATED: c_int = 11;
const PA_ERR_KILLED: c_int = 12;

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

pub(super) struct PulseSimpleLib {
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

static PULSE_LIB: OnceLock<Option<PulseSimpleLib>> = OnceLock::new();

pub(super) fn pulse_lib() -> Option<&'static PulseSimpleLib> {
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

pub(super) fn play_via_pulse(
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
        (lib.free)(handle);
    }
    result
}

pub(super) struct PulseCaptureStream {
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
                (self.lib.free)(self.handle);
            }
            self.handle = ptr::null_mut();
        }
    }
}

impl Drop for PulseCaptureStream {
    fn drop(&mut self) {
        self.close();
    }
}

pub(super) fn open_pulse_capture(
    lib: &'static PulseSimpleLib,
) -> Result<Box<dyn CaptureStream>, AudioError> {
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
    Err(map_pa_error(lib, err_code, true, false))
}
