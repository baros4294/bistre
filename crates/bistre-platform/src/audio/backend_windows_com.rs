//! Classic COM MTA primitives, WASAPI GUIDs/constants, `WAVEFORMATEX` decoding,
//! and structured HRESULT error mapping for the Windows WASAPI audio backend.

use std::ffi::c_void;
use std::ptr;

use windows_sys::Win32::Foundation::{CloseHandle, HANDLE};

use super::AudioError;
use super::pcm::{PcmFormat, PcmSampleKind};

pub(super) type HResult = i32;

pub(super) const E_ACCESSDENIED: HResult = 0x8007_0005_u32.cast_signed();
pub(super) const E_NOTFOUND: HResult = 0x8007_0490_u32.cast_signed();
pub(super) const RPC_E_CHANGED_MODE: HResult = 0x8001_0106_u32.cast_signed();
pub(super) const AUDCLNT_E_DEVICE_INVALIDATED: HResult = 0x8889_0004_u32.cast_signed();
pub(super) const AUDCLNT_E_SERVICE_NOT_RUNNING: HResult = 0x8889_0010_u32.cast_signed();
pub(super) const AUDCLNT_S_BUFFER_EMPTY: HResult = 0x0889_0001_u32.cast_signed();
pub(super) const AUDCLNT_BUFFERFLAGS_SILENT: u32 = 0x2;

const COINIT_MULTITHREADED: u32 = 0x0;
pub(super) const CLSCTX_ALL: u32 = 0x17;
pub(super) const E_RENDER: u32 = 0;
pub(super) const E_CAPTURE: u32 = 1;
pub(super) const E_CONSOLE: u32 = 0;
pub(super) const DEVICE_STATE_ACTIVE: u32 = 0x0000_0001;
pub(super) const AUDCLNT_SHAREMODE_SHARED: u32 = 0;
pub(super) const AUDCLNT_STREAMFLAGS_EVENTCALLBACK: u32 = 0x0004_0000;
pub(super) const MIN_BUFFER_100NS: i64 = 400_000; // 40 ms

const WAVE_FORMAT_PCM: u16 = 0x0001;
const WAVE_FORMAT_IEEE_FLOAT: u16 = 0x0003;
const WAVE_FORMAT_EXTENSIBLE: u16 = 0xFFFE;

#[repr(C)]
#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) struct Guid {
    pub(super) d1: u32,
    pub(super) d2: u16,
    pub(super) d3: u16,
    pub(super) d4: [u8; 8],
}

static CLSID_MM_DEVICE_ENUMERATOR: Guid = Guid {
    d1: 0xBCDE_0395,
    d2: 0xE52F,
    d3: 0x467C,
    d4: [0x8E, 0x3D, 0xC4, 0x57, 0x92, 0x91, 0x69, 0x2E],
};
static IID_IMM_DEVICE_ENUMERATOR: Guid = Guid {
    d1: 0xA956_64D2,
    d2: 0x9614,
    d3: 0x4F35,
    d4: [0xA7, 0x46, 0xDE, 0x8D, 0xB6, 0x36, 0x17, 0xE6],
};
pub(super) static IID_IAUDIO_CLIENT: Guid = Guid {
    d1: 0x1CB9_AD4C,
    d2: 0xDBFA,
    d3: 0x4C32,
    d4: [0xB1, 0x78, 0xC2, 0xF5, 0x68, 0xA7, 0x03, 0xB2],
};
pub(super) static IID_IAUDIO_RENDER_CLIENT: Guid = Guid {
    d1: 0xF294_ACFC,
    d2: 0x3146,
    d3: 0x4483,
    d4: [0xA7, 0xBF, 0xAD, 0xDC, 0xA7, 0xC2, 0x60, 0xE2],
};
pub(super) static IID_IAUDIO_CAPTURE_CLIENT: Guid = Guid {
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
pub(super) struct WaveFormatEx {
    pub(super) format_tag: u16,
    pub(super) channels: u16,
    pub(super) samples_per_sec: u32,
    pub(super) avg_bytes_per_sec: u32,
    pub(super) block_align: u16,
    pub(super) bits_per_sample: u16,
    pub(super) cb_size: u16,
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
pub(super) const fn succeeded(hr: HResult) -> bool {
    hr >= 0
}

fn format_hr(hr: HResult) -> String {
    format!("0x{:08X}", hr.cast_unsigned())
}

pub(super) fn map_wasapi_err(
    stage: &str,
    hr: HResult,
    is_capture: bool,
    mid_stream: bool,
) -> AudioError {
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

pub(super) struct ComMtaGuard {
    should_uninit: bool,
}

impl ComMtaGuard {
    pub(super) fn enter(is_capture: bool) -> Result<Self, AudioError> {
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
                CoUninitialize();
            }
        }
    }
}

pub(super) struct ComPtr(pub(super) *mut c_void);

impl ComPtr {
    #[expect(unsafe_code, reason = "Reading COM IUnknown vtable slot.")]
    pub(super) unsafe fn vtable_fn<T: Copy>(&self, slot: usize) -> T {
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
                let _refs = release(self.0);
            }
            self.0 = ptr::null_mut();
        }
    }
}

pub(super) struct CoTaskMem(pub(super) *mut c_void);

impl Drop for CoTaskMem {
    fn drop(&mut self) {
        if !self.0.is_null() {
            #[expect(unsafe_code, reason = "Freeing COM task memory via CoTaskMemFree.")]
            // SAFETY: `self.0` was allocated by COM (`GetMixFormat` / `GetId`).
            unsafe {
                CoTaskMemFree(self.0);
            }
            self.0 = ptr::null_mut();
        }
    }
}

pub(super) struct OwnedHandle(pub(super) HANDLE);

impl Drop for OwnedHandle {
    fn drop(&mut self) {
        if !self.0.is_null() {
            #[expect(unsafe_code, reason = "Closing Win32 event handle.")]
            // SAFETY: `self.0` was created by `CreateEventW` and is closed once.
            unsafe {
                let _closed = CloseHandle(self.0);
            }
            self.0 = ptr::null_mut();
        }
    }
}

pub(super) fn create_enumerator(is_capture: bool) -> Result<ComPtr, AudioError> {
    let mut raw: *mut c_void = ptr::null_mut();
    #[expect(
        unsafe_code,
        reason = "Creating WASAPI IMMDeviceEnumerator via CoCreateInstance."
    )]
    // SAFETY: GUIDs and out-pointer are valid.
    let hr = unsafe {
        CoCreateInstance(
            &raw const CLSID_MM_DEVICE_ENUMERATOR,
            ptr::null_mut(),
            CLSCTX_ALL,
            &raw const IID_IMM_DEVICE_ENUMERATOR,
            &raw mut raw,
        )
    };
    if !succeeded(hr) || raw.is_null() {
        return Err(map_wasapi_err("create_enumerator", hr, is_capture, false));
    }
    Ok(ComPtr(raw))
}

pub(super) fn read_device_id(device: &ComPtr) -> Option<String> {
    let mut wide_ptr: *mut u16 = ptr::null_mut();
    #[expect(unsafe_code, reason = "Calling IMMDevice::GetId (slot 5).")]
    // SAFETY: `device` is a valid `IMMDevice`.
    let hr = unsafe {
        let f: unsafe extern "system" fn(*mut c_void, *mut *mut u16) -> HResult =
            device.vtable_fn(5);
        f(device.0, &raw mut wide_ptr)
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

pub(super) fn waveformat_to_pcm(wfx_ptr: *const WaveFormatEx) -> Option<PcmFormat> {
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
