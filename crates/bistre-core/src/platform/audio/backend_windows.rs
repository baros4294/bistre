//! Native Windows WASAPI desktop audio backend (classic COM MTA against `ole32.dll`
//! and `windows-sys`). Supports shared-mode `MixFormat` render playback, 16 kHz mono
//! microphone capture with in-process resampling, device enumeration, and structured
//! hot-plug / permission error reporting.

use std::ffi::c_void;
use std::ptr;

use windows_sys::Win32::Foundation::HANDLE;
use windows_sys::Win32::System::Threading::CreateEventW;

use super::backend_windows_capture::open_wasapi_capture;
use super::backend_windows_com::{
    AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_EVENTCALLBACK, CLSCTX_ALL, CoTaskMem,
    ComMtaGuard, ComPtr, DEVICE_STATE_ACTIVE, E_CAPTURE, E_CONSOLE, E_NOTFOUND, E_RENDER, Guid,
    HResult, IID_IAUDIO_CLIENT, MIN_BUFFER_100NS, OwnedHandle, WaveFormatEx, create_enumerator,
    map_wasapi_err, read_device_id, succeeded, waveformat_to_pcm,
};
use super::backend_windows_render::play_wasapi_pcm;
use super::pcm::PcmFormat;
use super::{AudioBackend, AudioDeviceInfo, AudioDeviceKind, AudioError, CaptureStream};

pub(super) fn get_default_or_first_device(
    enumerator: &ComPtr,
    flow: u32,
) -> Result<ComPtr, AudioError> {
    let is_capture = flow == E_CAPTURE;
    let mut dev: *mut c_void = ptr::null_mut();
    #[expect(
        unsafe_code,
        reason = "Calling IMMDeviceEnumerator::GetDefaultAudioEndpoint (slot 4)."
    )]
    // SAFETY: `enumerator` is a valid `IMMDeviceEnumerator`.
    let hr = unsafe {
        let f: unsafe extern "system" fn(*mut c_void, u32, u32, *mut *mut c_void) -> HResult =
            enumerator.vtable_fn(4);
        f(enumerator.0, flow, E_CONSOLE, &raw mut dev)
    };
    if succeeded(hr) && !dev.is_null() {
        return Ok(ComPtr(dev));
    }

    let mut coll_raw: *mut c_void = ptr::null_mut();
    #[expect(
        unsafe_code,
        reason = "Calling IMMDeviceEnumerator::EnumAudioEndpoints (slot 3)."
    )]
    // SAFETY: `enumerator` is a valid `IMMDeviceEnumerator`.
    let enum_hr = unsafe {
        let f: unsafe extern "system" fn(*mut c_void, u32, u32, *mut *mut c_void) -> HResult =
            enumerator.vtable_fn(3);
        f(enumerator.0, flow, DEVICE_STATE_ACTIVE, &raw mut coll_raw)
    };
    if !succeeded(enum_hr) || coll_raw.is_null() {
        return Err(map_wasapi_err(
            "get_default_endpoint",
            hr,
            is_capture,
            false,
        ));
    }
    let coll = ComPtr(coll_raw);
    let mut count: u32 = 0;
    #[expect(
        unsafe_code,
        reason = "Calling IMMDeviceCollection::GetCount (slot 3)."
    )]
    // SAFETY: `coll` is a valid `IMMDeviceCollection`.
    let count_hr = unsafe {
        let f: unsafe extern "system" fn(*mut c_void, *mut u32) -> HResult = coll.vtable_fn(3);
        f(coll.0, &raw mut count)
    };
    if !succeeded(count_hr) || count == 0 {
        return Err(map_wasapi_err(
            "enum_endpoints_empty",
            hr,
            is_capture,
            false,
        ));
    }
    #[expect(unsafe_code, reason = "Calling IMMDeviceCollection::Item (slot 4).")]
    // SAFETY: `count > 0`, so index 0 is valid.
    let item_hr = unsafe {
        let f: unsafe extern "system" fn(*mut c_void, u32, *mut *mut c_void) -> HResult =
            coll.vtable_fn(4);
        f(coll.0, 0, &raw mut dev)
    };
    if !succeeded(item_hr) || dev.is_null() {
        return Err(map_wasapi_err(
            "enum_endpoints_item",
            item_hr,
            is_capture,
            false,
        ));
    }
    Ok(ComPtr(dev))
}

pub(super) fn activate_and_init_client(
    device: &ComPtr,
    is_capture: bool,
) -> Result<(ComPtr, PcmFormat, OwnedHandle, u32), AudioError> {
    let mut client_raw: *mut c_void = ptr::null_mut();
    #[expect(
        unsafe_code,
        reason = "Calling IMMDevice::Activate (slot 3) for IAudioClient."
    )]
    // SAFETY: `device` is a valid `IMMDevice`.
    let act_hr = unsafe {
        let f: unsafe extern "system" fn(
            *mut c_void,
            *const Guid,
            u32,
            *mut c_void,
            *mut *mut c_void,
        ) -> HResult = device.vtable_fn(3);
        f(
            device.0,
            &raw const IID_IAUDIO_CLIENT,
            CLSCTX_ALL,
            ptr::null_mut(),
            &raw mut client_raw,
        )
    };
    if !succeeded(act_hr) || client_raw.is_null() {
        return Err(map_wasapi_err("activate_client", act_hr, is_capture, false));
    }
    let client = ComPtr(client_raw);

    let mut mix_raw: *mut WaveFormatEx = ptr::null_mut();
    #[expect(unsafe_code, reason = "Calling IAudioClient::GetMixFormat (slot 8).")]
    // SAFETY: `client` is a valid `IAudioClient`.
    let mix_hr = unsafe {
        let f: unsafe extern "system" fn(*mut c_void, *mut *mut WaveFormatEx) -> HResult =
            client.vtable_fn(8);
        f(client.0, &raw mut mix_raw)
    };
    if !succeeded(mix_hr) || mix_raw.is_null() {
        return Err(map_wasapi_err("get_mix_format", mix_hr, is_capture, false));
    }
    let _mix_guard = CoTaskMem(mix_raw.cast::<c_void>());
    let pcm_fmt = waveformat_to_pcm(mix_raw)
        .ok_or_else(|| map_wasapi_err("unsupported_mix_format", E_NOTFOUND, is_capture, false))?;

    #[expect(
        unsafe_code,
        reason = "Creating auto-reset Win32 event for WASAPI buffer signaling."
    )]
    // SAFETY: Standard `CreateEventW` call with null security attributes and name.
    let event_raw = unsafe { CreateEventW(ptr::null(), 0, 0, ptr::null()) };
    if event_raw.is_null() {
        return Err(map_wasapi_err(
            "create_event",
            E_NOTFOUND,
            is_capture,
            false,
        ));
    }
    let event = OwnedHandle(event_raw);

    #[expect(unsafe_code, reason = "Calling IAudioClient::Initialize (slot 3).")]
    // SAFETY: `client` and `mix_raw` are valid.
    let init_hr = unsafe {
        let f: unsafe extern "system" fn(
            *mut c_void,
            u32,
            u32,
            i64,
            i64,
            *const WaveFormatEx,
            *const Guid,
        ) -> HResult = client.vtable_fn(3);
        f(
            client.0,
            AUDCLNT_SHAREMODE_SHARED,
            AUDCLNT_STREAMFLAGS_EVENTCALLBACK,
            MIN_BUFFER_100NS,
            0,
            mix_raw,
            ptr::null(),
        )
    };
    if !succeeded(init_hr) {
        return Err(map_wasapi_err("initialize", init_hr, is_capture, false));
    }

    #[expect(
        unsafe_code,
        reason = "Calling IAudioClient::SetEventHandle (slot 13)."
    )]
    // SAFETY: `client` and `event.0` are valid.
    let ev_hr = unsafe {
        let f: unsafe extern "system" fn(*mut c_void, HANDLE) -> HResult = client.vtable_fn(13);
        f(client.0, event.0)
    };
    if !succeeded(ev_hr) {
        return Err(map_wasapi_err("set_event_handle", ev_hr, is_capture, false));
    }

    let mut buffer_frames: u32 = 0;
    #[expect(unsafe_code, reason = "Calling IAudioClient::GetBufferSize (slot 4).")]
    // SAFETY: `client` is initialized.
    let size_hr = unsafe {
        let f: unsafe extern "system" fn(*mut c_void, *mut u32) -> HResult = client.vtable_fn(4);
        f(client.0, &raw mut buffer_frames)
    };
    if !succeeded(size_hr) || buffer_frames == 0 {
        return Err(map_wasapi_err(
            "get_buffer_size",
            size_hr,
            is_capture,
            false,
        ));
    }
    Ok((client, pcm_fmt, event, buffer_frames))
}

/// Native Windows WASAPI audio backend.
#[derive(Debug, Default)]
pub struct WindowsAudioBackend;

impl AudioBackend for WindowsAudioBackend {
    fn name(&self) -> &'static str {
        "wasapi"
    }

    fn list_devices(&self) -> Result<Vec<AudioDeviceInfo>, AudioError> {
        let _com = ComMtaGuard::enter(false)?;
        let enumerator = create_enumerator(false)?;
        let mut out = Vec::new();
        for (flow, kind) in [
            (E_RENDER, AudioDeviceKind::Output),
            (E_CAPTURE, AudioDeviceKind::Input),
        ] {
            let default_id = match get_default_or_first_device(&enumerator, flow) {
                Ok(dev) => read_device_id(&dev),
                Err(_) => None,
            };
            let mut coll_raw: *mut c_void = ptr::null_mut();
            #[expect(
                unsafe_code,
                reason = "Calling IMMDeviceEnumerator::EnumAudioEndpoints (slot 3)."
            )]
            // SAFETY: `enumerator` is valid.
            let hr = unsafe {
                let f: unsafe extern "system" fn(
                    *mut c_void,
                    u32,
                    u32,
                    *mut *mut c_void,
                ) -> HResult = enumerator.vtable_fn(3);
                f(enumerator.0, flow, DEVICE_STATE_ACTIVE, &raw mut coll_raw)
            };
            if !succeeded(hr) || coll_raw.is_null() {
                continue;
            }
            let coll = ComPtr(coll_raw);
            let mut count: u32 = 0;
            #[expect(
                unsafe_code,
                reason = "Calling IMMDeviceCollection::GetCount (slot 3)."
            )]
            // SAFETY: `coll` is valid.
            let c_hr = unsafe {
                let f: unsafe extern "system" fn(*mut c_void, *mut u32) -> HResult =
                    coll.vtable_fn(3);
                f(coll.0, &raw mut count)
            };
            if !succeeded(c_hr) {
                continue;
            }
            for i in 0..count {
                let mut dev_raw: *mut c_void = ptr::null_mut();
                #[expect(unsafe_code, reason = "Calling IMMDeviceCollection::Item (slot 4).")]
                // SAFETY: `i < count`.
                let i_hr = unsafe {
                    let f: unsafe extern "system" fn(
                        *mut c_void,
                        u32,
                        *mut *mut c_void,
                    ) -> HResult = coll.vtable_fn(4);
                    f(coll.0, i, &raw mut dev_raw)
                };
                if !succeeded(i_hr) || dev_raw.is_null() {
                    continue;
                }
                let dev = ComPtr(dev_raw);
                let id =
                    read_device_id(&dev).unwrap_or_else(|| format!("wasapi-{}-{i}", kind.as_str()));
                let is_default =
                    default_id.as_deref() == Some(id.as_str()) || (default_id.is_none() && i == 0);
                out.push(AudioDeviceInfo {
                    name: if is_default {
                        format!("Default Windows {} Device", kind.as_str())
                    } else {
                        format!("Windows {} Device {}", kind.as_str(), i + 1)
                    },
                    id,
                    kind,
                    is_default,
                });
            }
        }
        Ok(out)
    }

    fn play_pcm(
        &self,
        format: PcmFormat,
        pcm: &[u8],
        gain: f32,
        is_cancelled: &dyn Fn() -> bool,
    ) -> Result<(), AudioError> {
        play_wasapi_pcm(format, pcm, gain, is_cancelled)
    }

    fn open_capture(&self) -> Result<Box<dyn CaptureStream>, AudioError> {
        open_wasapi_capture()
    }
}
