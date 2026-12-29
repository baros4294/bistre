//! Windows WASAPI shared-mode `IAudioRenderClient` playback path.

use std::ffi::c_void;
use std::ptr;

use windows_sys::Win32::Foundation::WAIT_OBJECT_0;
use windows_sys::Win32::System::Threading::{WaitForMultipleObjects, WaitForSingleObject};

use super::AudioError;
use super::backend_windows::{activate_and_init_client, get_default_or_first_device};
use super::backend_windows_com::{
    AUDCLNT_E_DEVICE_INVALIDATED, ComMtaGuard, ComPtr, E_RENDER, Guid, HResult,
    IID_IAUDIO_RENDER_CLIENT, create_enumerator, map_wasapi_err, succeeded,
};
use super::pcm::{PcmFormat, convert_pcm};

pub(super) fn play_wasapi_pcm(
    format: PcmFormat,
    pcm: &[u8],
    gain: f32,
    is_cancelled: &dyn Fn() -> bool,
) -> Result<(), AudioError> {
    let _com = ComMtaGuard::enter(false)?;
    let enumerator = create_enumerator(false)?;
    let device = get_default_or_first_device(&enumerator, E_RENDER)?;
    let (client, mix_fmt, event, buffer_frames) = activate_and_init_client(&device, false)?;
    let converted = convert_pcm(format, pcm, mix_fmt, gain);
    if converted.is_empty() {
        return Ok(());
    }

    let mut render_raw: *mut c_void = ptr::null_mut();
    #[expect(
        unsafe_code,
        reason = "Calling IAudioClient::GetService (slot 14) for IAudioRenderClient."
    )]
    // SAFETY: `client` is initialized.
    let svc_hr = unsafe {
        let f: unsafe extern "system" fn(*mut c_void, *const Guid, *mut *mut c_void) -> HResult =
            client.vtable_fn(14);
        f(
            client.0,
            &raw const IID_IAUDIO_RENDER_CLIENT,
            &raw mut render_raw,
        )
    };
    if !succeeded(svc_hr) || render_raw.is_null() {
        return Err(map_wasapi_err("get_render_service", svc_hr, false, false));
    }
    let render = ComPtr(render_raw);

    let align = usize::from(mix_fmt.block_align);
    let total_frames = converted.len() / align;
    let mut cursor_frames = 0_usize;
    let mut started = false;
    let mut stalled = 0_u32;

    while cursor_frames < total_frames && !is_cancelled() {
        let mut padding: u32 = 0;
        #[expect(
            unsafe_code,
            reason = "Calling IAudioClient::GetCurrentPadding (slot 6)."
        )]
        // SAFETY: `client` is initialized.
        let pad_hr = unsafe {
            let f: unsafe extern "system" fn(*mut c_void, *mut u32) -> HResult =
                client.vtable_fn(6);
            f(client.0, &raw mut padding)
        };
        if !succeeded(pad_hr) {
            return Err(map_wasapi_err("render_padding", pad_hr, false, true));
        }
        let avail = buffer_frames.saturating_sub(padding) as usize;
        if avail > 0 {
            stalled = 0;
            let to_write = avail.min(total_frames - cursor_frames);
            let mut dst: *mut u8 = ptr::null_mut();
            #[expect(
                unsafe_code,
                reason = "Calling IAudioRenderClient::GetBuffer (slot 3)."
            )]
            // SAFETY: `to_write <= avail`.
            let get_hr = unsafe {
                let f: unsafe extern "system" fn(*mut c_void, u32, *mut *mut u8) -> HResult =
                    render.vtable_fn(3);
                f(render.0, u32::try_from(to_write).unwrap_or(0), &raw mut dst)
            };
            if !succeeded(get_hr) || dst.is_null() {
                return Err(map_wasapi_err("render_get_buffer", get_hr, false, true));
            }
            let src_start = cursor_frames.saturating_mul(align);
            let byte_len = to_write.saturating_mul(align);
            if let Some(src) = converted.get(src_start..src_start.saturating_add(byte_len)) {
                #[expect(unsafe_code, reason = "Copying PCM frames into WASAPI render buffer.")]
                // SAFETY: `dst` is writable for `to_write * align` bytes until `ReleaseBuffer`.
                unsafe {
                    ptr::copy_nonoverlapping(src.as_ptr(), dst, src.len());
                }
            }
            #[expect(
                unsafe_code,
                reason = "Calling IAudioRenderClient::ReleaseBuffer (slot 4)."
            )]
            // SAFETY: Matches prior `GetBuffer`.
            let rel_hr = unsafe {
                let f: unsafe extern "system" fn(*mut c_void, u32, u32) -> HResult =
                    render.vtable_fn(4);
                f(render.0, u32::try_from(to_write).unwrap_or(0), 0)
            };
            if !succeeded(rel_hr) {
                return Err(map_wasapi_err("render_release_buffer", rel_hr, false, true));
            }
            cursor_frames += to_write;
            if !started {
                #[expect(unsafe_code, reason = "Calling IAudioClient::Start (slot 10).")]
                // SAFETY: `client` is initialized and pre-filled.
                let start_hr = unsafe {
                    let f: unsafe extern "system" fn(*mut c_void) -> HResult = client.vtable_fn(10);
                    f(client.0)
                };
                if !succeeded(start_hr) {
                    return Err(map_wasapi_err("render_start", start_hr, false, false));
                }
                started = true;
            }
        } else {
            #[expect(unsafe_code, reason = "Waiting for WASAPI render buffer event.")]
            // SAFETY: `event.0` is a valid Win32 event handle.
            let w = unsafe { WaitForMultipleObjects(1, &raw const event.0, 0, 200) };
            if w != WAIT_OBJECT_0 {
                stalled += 1;
                if stalled > 15 {
                    return Err(map_wasapi_err(
                        "render_stalled",
                        AUDCLNT_E_DEVICE_INVALIDATED,
                        false,
                        true,
                    ));
                }
            }
        }
    }

    while started && !is_cancelled() {
        let mut padding: u32 = 0;
        #[expect(
            unsafe_code,
            reason = "Polling IAudioClient::GetCurrentPadding during drain."
        )]
        // SAFETY: `client` is valid.
        let pad_hr = unsafe {
            let f: unsafe extern "system" fn(*mut c_void, *mut u32) -> HResult =
                client.vtable_fn(6);
            f(client.0, &raw mut padding)
        };
        if !succeeded(pad_hr) || padding == 0 {
            break;
        }
        #[expect(unsafe_code, reason = "Waiting for WASAPI render drain event.")]
        // SAFETY: `event.0` is a valid Win32 event handle.
        let _wait = unsafe { WaitForSingleObject(event.0, 50) };
    }
    if started {
        #[expect(
            unsafe_code,
            reason = "Calling IAudioClient::Stop (slot 11) after render."
        )]
        // SAFETY: `client` is valid.
        unsafe {
            let f: unsafe extern "system" fn(*mut c_void) -> HResult = client.vtable_fn(11);
            let _stop_hr = f(client.0);
        }
    }
    Ok(())
}
