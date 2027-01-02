//! Windows WASAPI shared-mode `IAudioCaptureClient` 16 kHz mono capture path.

use std::ffi::c_void;
use std::ptr;
use std::sync::atomic::{AtomicBool, Ordering};

use windows_sys::Win32::System::Threading::WaitForSingleObject;

use super::backend_windows::{activate_init_client, get_default_or_first_device};
use super::backend_windows_com::{
    AUDCLNT_BUFFERFLAGS_SILENT, AUDCLNT_S_BUFFER_EMPTY, ComMtaGuard, ComPtr, E_CAPTURE, Guid,
    HResult, IID_IAUDIO_CAPTURE_CLIENT, OwnedHandle, create_enumerator, map_wasapi_err, succeeded,
};
use super::pcm::{CAPTURE_SAMPLE_RATE_HZ, StreamingCaptureResampler};
use super::{AudioError, CaptureStream};

pub(super) struct WasapiCaptureStream {
    // Field drop order is safety-critical: release child COM interface (`capture`),
    // then parent (`client`), then event handle, and uninitialize COM (`_com`) LAST.
    capture: ComPtr,
    client: ComPtr,
    event: OwnedHandle,
    resampler: StreamingCaptureResampler,
    align: usize,
    stopped: bool,
    _com: ComMtaGuard,
}

#[expect(
    unsafe_code,
    reason = "WASAPI capture stream is created and driven on one dedicated thread."
)]
// SAFETY: `DesktopAudioEngine` calls `open_capture` and `read_pcm16_mono` on the same worker thread.
unsafe impl Send for WasapiCaptureStream {}

impl CaptureStream for WasapiCaptureStream {
    fn read_pcm16_mono(
        &mut self,
        stop_flag: &AtomicBool,
        out_pcm: &mut Vec<u8>,
    ) -> Result<(), AudioError> {
        if self.stopped || stop_flag.load(Ordering::Acquire) {
            return Ok(());
        }
        #[expect(
            unsafe_code,
            reason = "Waiting up to 100 ms for WASAPI capture buffer event."
        )]
        // SAFETY: `self.event.0` is a valid Win32 event handle.
        let _wait = unsafe { WaitForSingleObject(self.event.0, 100) };
        if stop_flag.load(Ordering::Acquire) {
            return Ok(());
        }
        loop {
            let mut packet_len: u32 = 0;
            #[expect(
                unsafe_code,
                reason = "Calling IAudioCaptureClient::GetNextPacketSize (slot 5)."
            )]
            // SAFETY: `self.capture` is a valid `IAudioCaptureClient`.
            let next_hr = unsafe {
                let f: unsafe extern "system" fn(*mut c_void, *mut u32) -> HResult =
                    self.capture.vtable_fn(5);
                f(self.capture.0, &raw mut packet_len)
            };
            if !succeeded(next_hr) {
                return Err(map_wasapi_err("capture_next_packet", next_hr, true, true));
            }
            if packet_len == 0 {
                break;
            }
            let mut data_ptr: *mut u8 = ptr::null_mut();
            let mut num_frames: u32 = 0;
            let mut flags: u32 = 0;
            #[expect(
                unsafe_code,
                reason = "Calling IAudioCaptureClient::GetBuffer (slot 3)."
            )]
            // SAFETY: `self.capture` is valid and all out-pointers are initialized.
            let get_hr = unsafe {
                let f: unsafe extern "system" fn(
                    *mut c_void,
                    *mut *mut u8,
                    *mut u32,
                    *mut u32,
                    *mut u64,
                    *mut u64,
                ) -> HResult = self.capture.vtable_fn(3);
                f(
                    self.capture.0,
                    &raw mut data_ptr,
                    &raw mut num_frames,
                    &raw mut flags,
                    ptr::null_mut(),
                    ptr::null_mut(),
                )
            };
            if get_hr == AUDCLNT_S_BUFFER_EMPTY {
                break;
            }
            if !succeeded(get_hr) {
                return Err(map_wasapi_err("capture_get_buffer", get_hr, true, true));
            }
            let silent = (flags & AUDCLNT_BUFFERFLAGS_SILENT) != 0 || data_ptr.is_null();
            let frames_usize = num_frames as usize;
            if silent {
                self.resampler
                    .process_frames(&[], frames_usize, true, out_pcm);
            } else {
                #[expect(unsafe_code, reason = "Reading WASAPI capture packet slice.")]
                // SAFETY: WASAPI guarantees `data_ptr` is readable for `frames_usize * self.align` bytes until `ReleaseBuffer`.
                let slice = unsafe {
                    core::slice::from_raw_parts(data_ptr, frames_usize.saturating_mul(self.align))
                };
                self.resampler
                    .process_frames(slice, frames_usize, false, out_pcm);
            }
            #[expect(
                unsafe_code,
                reason = "Calling IAudioCaptureClient::ReleaseBuffer (slot 4)."
            )]
            // SAFETY: Matches prior `GetBuffer` call.
            let rel_hr = unsafe {
                let f: unsafe extern "system" fn(*mut c_void, u32) -> HResult =
                    self.capture.vtable_fn(4);
                f(self.capture.0, num_frames)
            };
            if !succeeded(rel_hr) {
                return Err(map_wasapi_err("capture_release_buffer", rel_hr, true, true));
            }
        }
        Ok(())
    }

    fn close(&mut self) {
        if !self.stopped {
            self.stopped = true;
            #[expect(
                unsafe_code,
                reason = "Calling IAudioClient::Stop (slot 11) on capture teardown."
            )]
            // SAFETY: `self.client` is a valid `IAudioClient`.
            unsafe {
                let f: unsafe extern "system" fn(*mut c_void) -> HResult =
                    self.client.vtable_fn(11);
                let _stop_hr = f(self.client.0);
            }
        }
    }
}

impl Drop for WasapiCaptureStream {
    fn drop(&mut self) {
        self.close();
    }
}

pub(super) fn open_wasapi_capture() -> Result<Box<dyn CaptureStream>, AudioError> {
    let com = ComMtaGuard::enter(true)?;
    let enumerator = create_enumerator(true)?;
    let device = get_default_or_first_device(&enumerator, E_CAPTURE)?;
    let (client, mix_fmt, event, _buffer_frames) = activate_init_client(&device, true)?;

    let mut cap_raw: *mut c_void = ptr::null_mut();
    #[expect(
        unsafe_code,
        reason = "Calling IAudioClient::GetService (slot 14) for IAudioCaptureClient."
    )]
    // SAFETY: `client` is initialized.
    let svc_hr = unsafe {
        let f: unsafe extern "system" fn(*mut c_void, *const Guid, *mut *mut c_void) -> HResult =
            client.vtable_fn(14);
        f(
            client.0,
            &raw const IID_IAUDIO_CAPTURE_CLIENT,
            &raw mut cap_raw,
        )
    };
    if !succeeded(svc_hr) || cap_raw.is_null() {
        return Err(map_wasapi_err("get_capture_service", svc_hr, true, false));
    }
    let capture = ComPtr(cap_raw);

    #[expect(
        unsafe_code,
        reason = "Calling IAudioClient::Start (slot 10) for capture."
    )]
    // SAFETY: `client` is initialized.
    let start_hr = unsafe {
        let f: unsafe extern "system" fn(*mut c_void) -> HResult = client.vtable_fn(10);
        f(client.0)
    };
    if !succeeded(start_hr) {
        return Err(map_wasapi_err("capture_start", start_hr, true, false));
    }

    Ok(Box::new(WasapiCaptureStream {
        capture,
        client,
        event,
        resampler: StreamingCaptureResampler::new(mix_fmt, CAPTURE_SAMPLE_RATE_HZ),
        align: usize::from(mix_fmt.block_align),
        stopped: false,
        _com: com,
    }))
}
