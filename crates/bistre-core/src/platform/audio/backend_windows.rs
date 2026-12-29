//! Native Windows WASAPI desktop audio backend (classic COM MTA against `ole32.dll`
//! and `windows-sys`). Supports shared-mode MixFormat render playback, 16 kHz mono
//! microphone capture with in-process resampling, device enumeration, and structured
//! hot-plug / permission error reporting.

use std::ffi::c_void;
use std::ptr;
use std::sync::atomic::{AtomicBool, Ordering};

use windows_sys::Win32::Foundation::{CloseHandle, HANDLE, WAIT_OBJECT_0};
use windows_sys::Win32::System::Threading::{
    CreateEventW, WaitForMultipleObjects, WaitForSingleObject,
};

use super::pcm::{
    CAPTURE_SAMPLE_RATE_HZ, PcmFormat, PcmSampleKind, StreamingCaptureResampler, convert_pcm,
};
use super::{AudioBackend, AudioDeviceInfo, AudioDeviceKind, AudioError, CaptureStream};

type HResult = i32;

const S_OK: HResult = 0;
const S_FALSE: HResult = 1;
const E_ACCESSDENIED: HResult = 0x8007_0005_u32 as i32;
const E_NOTFOUND: HResult = 0x8007_0490_u32 as i32;
const RPC_E_CHANGED_MODE: HResult = 0x8001_0106_u32 as i32;
const AUDCLNT_E_DEVICE_INVALIDATED: HResult = 0x8889_0004_u32 as i32;
const AUDCLNT_E_SERVICE_NOT_RUNNING: HResult = 0x8889_0010_u32 as i32;
const AUDCLNT_S_BUFFER_EMPTY: HResult = 0x0889_0001_u32 as i32;
const AUDCLNT_BUFFERFLAGS_SILENT: u32 = 0x2;

const COINIT_MULTITHREADED: u32 = 0x0;
const CLSCTX_ALL: u32 = 0x17;
const E_RENDER: u32 = 0;
const E_CAPTURE: u32 = 1;
const E_CONSOLE: u32 = 0;
const DEVICE_STATE_ACTIVE: u32 = 0x0000_0001;
const AUDCLNT_SHAREMODE_SHARED: u32 = 0;
const AUDCLNT_STREAMFLAGS_EVENTCALLBACK: u32 = 0x0004_0000;
const MIN_BUFFER_100NS: i64 = 400_000; // 40 ms

const WAVE_FORMAT_PCM: u16 = 0x0001;
const WAVE_FORMAT_IEEE_FLOAT: u16 = 0x0003;
const WAVE_FORMAT_EXTENSIBLE: u16 = 0xFFFE;

#[repr(C)]
#[derive(Clone, Copy, PartialEq, Eq)]
struct Guid {
    d1: u32,
    d2: u16,
    d3: u16,
    d4: [u8; 8],
}

const CLSID_MM_DEVICE_ENUMERATOR: Guid = Guid {
    d1: 0xBCDE_0395,
    d2: 0xE52F,
    d3: 0x467C,
    d4: [0x8E, 0x3D, 0xC4, 0x57, 0x92, 0x91, 0x69, 0x2E],
};
const IID_IMM_DEVICE_ENUMERATOR: Guid = Guid {
    d1: 0xA956_64D2,
    d2: 0x9614,
    d3: 0x4F35,
    d4: [0xA7, 0x46, 0xDE, 0x8D, 0xB6, 0x36, 0x17, 0xE6],
};
const IID_IAUDIO_CLIENT: Guid = Guid {
    d1: 0x1CB9_AD4C,
    d2: 0xDBFA,
    d3: 0x4C32,
    d4: [0xB1, 0x78, 0xC2, 0xF5, 0x68, 0xA7, 0x03, 0xB2],
};
const IID_IAUDIO_RENDER_CLIENT: Guid = Guid {
    d1: 0xF294_ACFC,
    d2: 0x3146,
    d3: 0x4483,
    d4: [0xA7, 0xBF, 0xAD, 0xDC, 0xA7, 0xC2, 0x60, 0xE2],
};
const IID_IAUDIO_CAPTURE_CLIENT: Guid = Guid {
    d1: 0xC8AD_BD64,
    d2: 0xE71E,
    d3: 0x48A0,
    d4: [0xA4, 0xDE, 0x18, 0x5C, 0x39, 0x5C, 0xD3, 0x17],
};
const SUBFORMAT_PCM: Guid = Guid {
    d1: 0x0000_0001,
    d2: 0x0000,
    d3: 0x0010,
    d4: [0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71],
};
const SUBFORMAT_IEEE_FLOAT: Guid = Guid {
    d1: 0x0000_0003,
    d2: 0x0000,
    d3: 0x0010,
    d4: [0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71],
};

#[repr(C, packed)]
#[derive(Clone, Copy)]
struct WaveFormatEx {
    format_tag: u16,
    channels: u16,
    samples_per_sec: u32,
    avg_bytes_per_sec: u32,
    block_align: u16,
    bits_per_sample: u16,
    cb_size: u16,
}

#[repr(C, packed)]
#[derive(Clone, Copy)]
struct WaveFormatExtensible {
    format: WaveFormatEx,
    valid_bits_per_sample: u16,
    channel_mask: u32,
    sub_format: Guid,
}

#[expect(unsafe_code, reason = "Standard Win32 ole32 COM functions for WASAPI.")]
#[link(name = "ole32")]
unsafe extern "system" {
    fn CoInitializeEx(reserved: *const c_void, coinit: u32) -> HResult;
    fn CoUninitialize();
    fn CoCreateInstance(
        rclsid: *const Guid,
        outer: *mut c_void,
        clsctx: u32,
        riid: *const Guid,
        ppv: *mut *mut c_void,
    ) -> HResult;
    fn CoTaskMemFree(pv: *mut c_void);
}

#[inline]
const fn succeeded(hr: HResult) -> bool {
    hr >= 0
}

fn format_hr(hr: HResult) -> String {
    format!("0x{:08X}", hr as u32)
}

fn map_wasapi_err(stage: &str, hr: HResult, is_capture: bool, mid_stream: bool) -> AudioError {
    if hr == E_ACCESSDENIED {
        return AudioError::permission_denied(format!(
            "Windows WASAPI {stage} denied access ({})",
            format_hr(hr)
        ));
    }
    if mid_stream || hr == AUDCLNT_E_DEVICE_INVALIDATED || hr == AUDCLNT_E_SERVICE_NOT_RUNNING {
        return AudioError::device_unplugged(
            is_capture,
            format!("Windows WASAPI {stage} lost device ({})", format_hr(hr)),
        );
    }
    let cause = if hr == E_NOTFOUND {
        format!(
            "No active Windows WASAPI device in {stage} ({})",
            format_hr(hr)
        )
    } else {
        format!("Windows WASAPI {stage} failed ({})", format_hr(hr))
    };
    if is_capture {
        AudioError::no_input_device(cause)
    } else {
        AudioError::no_output_device(cause)
    }
}

struct ComMtaGuard {
    should_uninit: bool,
}

impl ComMtaGuard {
    fn enter(is_capture: bool) -> Result<Self, AudioError> {
        #[expect(
            unsafe_code,
            reason = "Initializing COM MTA on dedicated audio worker thread."
        )]
        // SAFETY: `CoInitializeEx` is safe to call on any thread.
        let hr = unsafe { CoInitializeEx(ptr::null(), COINIT_MULTITHREADED) };
        if succeeded(hr) {
            return Ok(Self {
                should_uninit: true,
            });
        }
        if hr == RPC_E_CHANGED_MODE {
            return Ok(Self {
                should_uninit: false,
            });
        }
        Err(map_wasapi_err("com_init", hr, is_capture, false))
    }
}

impl Drop for ComMtaGuard {
    fn drop(&mut self) {
        if self.should_uninit {
            #[expect(unsafe_code, reason = "Matching CoUninitialize for CoInitializeEx.")]
            // SAFETY: Paired 1:1 with successful `CoInitializeEx` on this thread.
            unsafe {
                CoUninitialize()
            };
        }
    }
}

struct ComPtr(*mut c_void);

impl ComPtr {
    #[expect(unsafe_code, reason = "Reading COM IUnknown vtable slot.")]
    unsafe fn vtable_fn<T: Copy>(&self, slot: usize) -> T {
        // SAFETY: `self.0` is a valid non-null COM interface pointer whose first field is a vtable pointer.
        let vt = unsafe { *(self.0.cast::<*const *const c_void>()) };
        // SAFETY: Caller passes the documented COM vtable slot index and exact extern "system" fn type.
        unsafe { core::mem::transmute_copy::<*const c_void, T>(&*vt.add(slot)) }
    }
}

impl Drop for ComPtr {
    fn drop(&mut self) {
        if !self.0.is_null() {
            #[expect(unsafe_code, reason = "Calling IUnknown::Release (vtable slot 2).")]
            // SAFETY: `self.0` is an owned COM interface pointer released exactly once.
            unsafe {
                let release: unsafe extern "system" fn(*mut c_void) -> u32 = self.vtable_fn(2);
                let _ = release(self.0);
            }
            self.0 = ptr::null_mut();
        }
    }
}

struct CoTaskMem(*mut c_void);

impl Drop for CoTaskMem {
    fn drop(&mut self) {
        if !self.0.is_null() {
            #[expect(unsafe_code, reason = "Freeing COM task memory via CoTaskMemFree.")]
            // SAFETY: `self.0` was allocated by COM (`GetMixFormat` / `GetId`).
            unsafe {
                CoTaskMemFree(self.0)
            };
            self.0 = ptr::null_mut();
        }
    }
}

struct OwnedHandle(HANDLE);

impl Drop for OwnedHandle {
    fn drop(&mut self) {
        if !self.0.is_null() {
            #[expect(unsafe_code, reason = "Closing Win32 event handle.")]
            // SAFETY: `self.0` was created by `CreateEventW` and is closed once.
            unsafe {
                let _ = CloseHandle(self.0);
            }
            self.0 = ptr::null_mut();
        }
    }
}

fn create_enumerator(is_capture: bool) -> Result<ComPtr, AudioError> {
    let mut raw: *mut c_void = ptr::null_mut();
    #[expect(
        unsafe_code,
        reason = "Creating WASAPI IMMDeviceEnumerator via CoCreateInstance."
    )]
    // SAFETY: GUIDs and out-pointer are valid.
    let hr = unsafe {
        CoCreateInstance(
            &CLSID_MM_DEVICE_ENUMERATOR,
            ptr::null_mut(),
            CLSCTX_ALL,
            &IID_IMM_DEVICE_ENUMERATOR,
            &mut raw,
        )
    };
    if !succeeded(hr) || raw.is_null() {
        return Err(map_wasapi_err("create_enumerator", hr, is_capture, false));
    }
    Ok(ComPtr(raw))
}

fn get_default_or_first_device(enumerator: &ComPtr, flow: u32) -> Result<ComPtr, AudioError> {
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
        f(enumerator.0, flow, E_CONSOLE, &mut dev)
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
        f(enumerator.0, flow, DEVICE_STATE_ACTIVE, &mut coll_raw)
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
        f(coll.0, &mut count)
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
        f(coll.0, 0, &mut dev)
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

fn read_device_id(device: &ComPtr) -> Option<String> {
    let mut wide_ptr: *mut u16 = ptr::null_mut();
    #[expect(unsafe_code, reason = "Calling IMMDevice::GetId (slot 5).")]
    // SAFETY: `device` is a valid `IMMDevice`.
    let hr = unsafe {
        let f: unsafe extern "system" fn(*mut c_void, *mut *mut u16) -> HResult =
            device.vtable_fn(5);
        f(device.0, &mut wide_ptr)
    };
    if !succeeded(hr) || wide_ptr.is_null() {
        return None;
    }
    let _guard = CoTaskMem(wide_ptr.cast::<c_void>());
    let mut len = 0_usize;
    #[expect(
        unsafe_code,
        reason = "Reading NUL-terminated UTF-16 device ID from IMMDevice::GetId."
    )]
    // SAFETY: `wide_ptr` is a valid NUL-terminated UTF-16 string allocated by COM.
    let slice = unsafe {
        while len < 1024 && *wide_ptr.add(len) != 0 {
            len += 1;
        }
        core::slice::from_raw_parts(wide_ptr, len)
    };
    Some(String::from_utf16_lossy(slice))
}

fn waveformat_to_pcm(wfx_ptr: *const WaveFormatEx) -> Option<PcmFormat> {
    if wfx_ptr.is_null() {
        return None;
    }
    #[expect(
        unsafe_code,
        reason = "Reading WASAPI GetMixFormat WAVEFORMATEX header."
    )]
    // SAFETY: `wfx_ptr` is a valid pointer returned by `IAudioClient::GetMixFormat`.
    let wfx = unsafe { ptr::read_unaligned(wfx_ptr) };
    let tag = wfx.format_tag;
    let is_float = match tag {
        WAVE_FORMAT_PCM => false,
        WAVE_FORMAT_IEEE_FLOAT => true,
        WAVE_FORMAT_EXTENSIBLE if wfx.cb_size >= 22 => {
            #[expect(unsafe_code, reason = "Reading WAVEFORMATEXTENSIBLE subformat GUID.")]
            // SAFETY: `cb_size >= 22` guarantees the full `WaveFormatExtensible` layout.
            let ext = unsafe { ptr::read_unaligned(wfx_ptr.cast::<WaveFormatExtensible>()) };
            let sub = ext.sub_format;
            if sub == SUBFORMAT_PCM {
                false
            } else if sub == SUBFORMAT_IEEE_FLOAT {
                true
            } else {
                return None;
            }
        }
        _ => return None,
    };
    let kind = PcmSampleKind::from_bits(is_float, wfx.bits_per_sample)?;
    PcmFormat::new(kind, wfx.channels, wfx.samples_per_sec)
}

fn activate_and_init_client(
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
            &IID_IAUDIO_CLIENT,
            CLSCTX_ALL,
            ptr::null_mut(),
            &mut client_raw,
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
        f(client.0, &mut mix_raw)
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
        f(client.0, &mut buffer_frames)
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

struct WasapiCaptureStream {
    _com: ComMtaGuard,
    client: ComPtr,
    capture: ComPtr,
    event: OwnedHandle,
    resampler: StreamingCaptureResampler,
    align: usize,
    stopped: bool,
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
                f(self.capture.0, &mut packet_len)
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
                    &mut data_ptr,
                    &mut num_frames,
                    &mut flags,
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
                let _ = f(self.client.0);
            }
        }
    }
}

impl Drop for WasapiCaptureStream {
    fn drop(&mut self) {
        self.close();
    }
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
            let default_id = get_default_or_first_device(&enumerator, flow)
                .ok()
                .and_then(|d| read_device_id(&d));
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
                f(enumerator.0, flow, DEVICE_STATE_ACTIVE, &mut coll_raw)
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
                f(coll.0, &mut count)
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
                    f(coll.0, i, &mut dev_raw)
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
            let f: unsafe extern "system" fn(
                *mut c_void,
                *const Guid,
                *mut *mut c_void,
            ) -> HResult = client.vtable_fn(14);
            f(client.0, &IID_IAUDIO_RENDER_CLIENT, &mut render_raw)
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
                f(client.0, &mut padding)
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
                    f(render.0, u32::try_from(to_write).unwrap_or(0), &mut dst)
                };
                if !succeeded(get_hr) || dst.is_null() {
                    return Err(map_wasapi_err("render_get_buffer", get_hr, false, true));
                }
                let src_start = cursor_frames.saturating_mul(align);
                let byte_len = to_write.saturating_mul(align);
                if let Some(src) = converted.get(src_start..src_start.saturating_add(byte_len)) {
                    #[expect(
                        unsafe_code,
                        reason = "Copying PCM frames into WASAPI render buffer."
                    )]
                    // SAFETY: `dst` is writable for `to_write * align` bytes until `ReleaseBuffer`.
                    unsafe {
                        ptr::copy_nonoverlapping(src.as_ptr(), dst, src.len())
                    };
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
                        let f: unsafe extern "system" fn(*mut c_void) -> HResult =
                            client.vtable_fn(10);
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
                let w = unsafe { WaitForMultipleObjects(1, &event.0, 0, 200) };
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
                f(client.0, &mut padding)
            };
            if !succeeded(pad_hr) || padding == 0 {
                break;
            }
            #[expect(unsafe_code, reason = "Waiting for WASAPI render drain event.")]
            // SAFETY: `event.0` is a valid Win32 event handle.
            let _ = unsafe { WaitForSingleObject(event.0, 50) };
        }
        if started {
            #[expect(
                unsafe_code,
                reason = "Calling IAudioClient::Stop (slot 11) after render."
            )]
            // SAFETY: `client` is valid.
            unsafe {
                let f: unsafe extern "system" fn(*mut c_void) -> HResult = client.vtable_fn(11);
                let _ = f(client.0);
            }
        }
        let _ = S_OK;
        let _ = S_FALSE;
        Ok(())
    }

    fn open_capture(&self) -> Result<Box<dyn CaptureStream>, AudioError> {
        let com = ComMtaGuard::enter(true)?;
        let enumerator = create_enumerator(true)?;
        let device = get_default_or_first_device(&enumerator, E_CAPTURE)?;
        let (client, mix_fmt, event, _buffer_frames) = activate_and_init_client(&device, true)?;

        let mut cap_raw: *mut c_void = ptr::null_mut();
        #[expect(
            unsafe_code,
            reason = "Calling IAudioClient::GetService (slot 14) for IAudioCaptureClient."
        )]
        // SAFETY: `client` is initialized.
        let svc_hr = unsafe {
            let f: unsafe extern "system" fn(
                *mut c_void,
                *const Guid,
                *mut *mut c_void,
            ) -> HResult = client.vtable_fn(14);
            f(client.0, &IID_IAUDIO_CAPTURE_CLIENT, &mut cap_raw)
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
            _com: com,
            client,
            capture,
            event,
            resampler: StreamingCaptureResampler::new(mix_fmt, CAPTURE_SAMPLE_RATE_HZ),
            align: usize::from(mix_fmt.block_align),
            stopped: false,
        }))
    }
}
