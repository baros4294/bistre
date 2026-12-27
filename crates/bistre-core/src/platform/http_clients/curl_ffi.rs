//! Dynamic `libcurl.so.4` loader (`dlopen`/`dlsym`), C ABI constants, and RAII handles.

use std::ffi::{CStr, CString, c_char, c_int, c_long, c_void};
use std::sync::OnceLock;

pub(super) type CurlEasy = c_void;
pub(super) type CurlMulti = c_void;
pub(super) type CurlSlist = c_void;
pub(super) type CurlSocket = c_int;

pub(super) const CURL_GLOBAL_DEFAULT: c_long = 3;
pub(super) const CURLE_OK: c_int = 0;
pub(super) const CURLE_OPERATION_TIMEDOUT: c_int = 28;
pub(super) const CURLE_AGAIN: c_int = 81;
pub(super) const CURL_WRITEFUNC_PAUSE: usize = 0x1000_0001;
pub(super) const CURLPAUSE_CONT: c_int = 0;
pub(super) const CURL_HTTP_VERSION_1_1: c_long = 2;

pub(super) const CURLOPT_WRITEDATA: c_int = 10_001;
pub(super) const CURLOPT_URL: c_int = 10_002;
pub(super) const CURLOPT_PROXY: c_int = 10_004;
pub(super) const CURLOPT_PROXYUSERPWD: c_int = 10_006;
pub(super) const CURLOPT_POSTFIELDS: c_int = 10_015;
pub(super) const CURLOPT_HTTPHEADER: c_int = 10_023;
pub(super) const CURLOPT_HEADERDATA: c_int = 10_029;
pub(super) const CURLOPT_CUSTOMREQUEST: c_int = 10_036;
pub(super) const CURLOPT_NOBODY: c_int = 44;
pub(super) const CURLOPT_FOLLOWLOCATION: c_int = 52;
pub(super) const CURLOPT_SSL_VERIFYPEER: c_int = 64;
pub(super) const CURLOPT_SSL_VERIFYHOST: c_int = 81;
pub(super) const CURLOPT_HTTP_VERSION: c_int = 84;
pub(super) const CURLOPT_NOSIGNAL: c_int = 99;
pub(super) const CURLOPT_TCP_NODELAY: c_int = 121;
pub(super) const CURLOPT_CONNECT_ONLY: c_int = 141;
pub(super) const CURLOPT_CONNECTTIMEOUT_MS: c_int = 156;
pub(super) const CURLOPT_RESOLVE: c_int = 10_203;
pub(super) const CURLOPT_TCP_KEEPALIVE: c_int = 213;
pub(super) const CURLOPT_TCP_KEEPIDLE: c_int = 214;
pub(super) const CURLOPT_TCP_KEEPINTVL: c_int = 215;
pub(super) const CURLOPT_MAXAGE_CONN: c_int = 288;
pub(super) const CURLOPT_POSTFIELDSIZE_LARGE: c_int = 30_120;
pub(super) const CURLOPT_WRITEFUNCTION: c_int = 20_011;
pub(super) const CURLOPT_HEADERFUNCTION: c_int = 20_079;
pub(super) const CURLINFO_ACTIVESOCKET: c_int = 0x0050_002C;

pub(super) const CURLMOPT_SOCKETFUNCTION: c_int = 20_001;
pub(super) const CURLMOPT_SOCKETDATA: c_int = 10_002;
pub(super) const CURLMOPT_TIMERFUNCTION: c_int = 20_004;
pub(super) const CURLMOPT_TIMERDATA: c_int = 10_005;

pub(super) const CURL_POLL_IN: c_int = 1;
pub(super) const CURL_POLL_OUT: c_int = 2;
pub(super) const CURL_POLL_INOUT: c_int = 3;
pub(super) const CURL_POLL_REMOVE: c_int = 4;
pub(super) const CURL_CSELECT_IN: c_int = 0x01;
pub(super) const CURL_CSELECT_OUT: c_int = 0x02;
pub(super) const CURL_SOCKET_TIMEOUT: CurlSocket = -1;
pub(super) const CURLMSG_DONE: c_int = 1;

#[repr(C)]
pub(super) union CurlMsgData {
    pub(super) whatever: *mut c_void,
    pub(super) result: c_int,
}

#[repr(C)]
pub(super) struct CurlMsg {
    pub(super) msg: c_int,
    pub(super) easy_handle: *mut CurlEasy,
    pub(super) data: CurlMsgData,
}

pub(super) type WriteCb = unsafe extern "C" fn(*const c_char, usize, usize, *mut c_void) -> usize;
pub(super) type SocketCb =
    unsafe extern "C" fn(*mut CurlEasy, CurlSocket, c_int, *mut c_void, *mut c_void) -> c_int;
pub(super) type TimerCb = unsafe extern "C" fn(*mut CurlMulti, c_long, *mut c_void) -> c_int;

pub(super) struct CurlLib {
    pub(super) easy_init: unsafe extern "C" fn() -> *mut CurlEasy,
    pub(super) easy_cleanup: unsafe extern "C" fn(*mut CurlEasy),
    pub(super) easy_setopt_ptr: unsafe extern "C" fn(*mut CurlEasy, c_int, *const c_void) -> c_int,
    pub(super) easy_setopt_long: unsafe extern "C" fn(*mut CurlEasy, c_int, c_long) -> c_int,
    pub(super) easy_setopt_i64: unsafe extern "C" fn(*mut CurlEasy, c_int, i64) -> c_int,
    pub(super) easy_setopt_write_cb: unsafe extern "C" fn(*mut CurlEasy, c_int, WriteCb) -> c_int,
    pub(super) easy_perform: unsafe extern "C" fn(*mut CurlEasy) -> c_int,
    pub(super) easy_pause: unsafe extern "C" fn(*mut CurlEasy, c_int) -> c_int,
    pub(super) easy_getinfo_socket:
        unsafe extern "C" fn(*mut CurlEasy, c_int, *mut CurlSocket) -> c_int,
    pub(super) easy_recv:
        unsafe extern "C" fn(*mut CurlEasy, *mut c_void, usize, *mut usize) -> c_int,
    pub(super) easy_send:
        unsafe extern "C" fn(*mut CurlEasy, *const c_void, usize, *mut usize) -> c_int,
    pub(super) easy_strerror: unsafe extern "C" fn(c_int) -> *const c_char,
    pub(super) slist_append: unsafe extern "C" fn(*mut CurlSlist, *const c_char) -> *mut CurlSlist,
    pub(super) slist_free_all: unsafe extern "C" fn(*mut CurlSlist),
    pub(super) multi_init: unsafe extern "C" fn() -> *mut CurlMulti,
    pub(super) multi_cleanup: unsafe extern "C" fn(*mut CurlMulti) -> c_int,
    pub(super) multi_add_handle: unsafe extern "C" fn(*mut CurlMulti, *mut CurlEasy) -> c_int,
    pub(super) multi_remove_handle: unsafe extern "C" fn(*mut CurlMulti, *mut CurlEasy) -> c_int,
    pub(super) multi_setopt_ptr:
        unsafe extern "C" fn(*mut CurlMulti, c_int, *const c_void) -> c_int,
    pub(super) multi_setopt_socket_cb:
        unsafe extern "C" fn(*mut CurlMulti, c_int, SocketCb) -> c_int,
    pub(super) multi_setopt_timer_cb: unsafe extern "C" fn(*mut CurlMulti, c_int, TimerCb) -> c_int,
    pub(super) multi_socket_action:
        unsafe extern "C" fn(*mut CurlMulti, CurlSocket, c_int, *mut c_int) -> c_int,
    pub(super) multi_info_read: unsafe extern "C" fn(*mut CurlMulti, *mut c_int) -> *mut CurlMsg,
}

static CURL_LIB: OnceLock<Result<CurlLib, String>> = OnceLock::new();

#[expect(
    unsafe_code,
    reason = "dlsym resolves C function pointers from the loaded libcurl.so.4 handle."
)]
unsafe fn load_sym<T: Copy>(handle: *mut c_void, name: &CStr) -> Result<T, String> {
    // SAFETY: `handle` is a valid dlopen handle and `name` is NUL-terminated.
    let sym = unsafe { libc::dlsym(handle, name.as_ptr()) };
    if sym.is_null() {
        return Err(format!("missing_libcurl_symbol:{}", name.to_string_lossy()));
    }
    // SAFETY: Caller specifies the exact C ABI signature matching the libcurl symbol.
    Ok(unsafe { std::mem::transmute_copy(&sym) })
}

#[expect(
    unsafe_code,
    reason = "Dynamically loads system libcurl.so.4 once and initializes libcurl globals."
)]
fn init_curl_lib() -> Result<CurlLib, String> {
    // SAFETY: `dlopen` with a NUL-terminated soname returns a valid handle or null.
    let handle =
        unsafe { libc::dlopen(c"libcurl.so.4".as_ptr(), libc::RTLD_NOW | libc::RTLD_LOCAL) };
    if handle.is_null() {
        return Err("libcurl.so.4_load_failed".to_owned());
    }
    // SAFETY: Every symbol name matches the documented libcurl.so.4 C ABI.
    unsafe {
        let global_init: unsafe extern "C" fn(c_long) -> c_int =
            load_sym(handle, c"curl_global_init")?;
        if global_init(CURL_GLOBAL_DEFAULT) != CURLE_OK {
            return Err("curl_global_init_failed".to_owned());
        }
        Ok(CurlLib {
            easy_init: load_sym(handle, c"curl_easy_init")?,
            easy_cleanup: load_sym(handle, c"curl_easy_cleanup")?,
            easy_setopt_ptr: load_sym(handle, c"curl_easy_setopt")?,
            easy_setopt_long: load_sym(handle, c"curl_easy_setopt")?,
            easy_setopt_i64: load_sym(handle, c"curl_easy_setopt")?,
            easy_setopt_write_cb: load_sym(handle, c"curl_easy_setopt")?,
            easy_perform: load_sym(handle, c"curl_easy_perform")?,
            easy_pause: load_sym(handle, c"curl_easy_pause")?,
            easy_getinfo_socket: load_sym(handle, c"curl_easy_getinfo")?,
            easy_recv: load_sym(handle, c"curl_easy_recv")?,
            easy_send: load_sym(handle, c"curl_easy_send")?,
            easy_strerror: load_sym(handle, c"curl_easy_strerror")?,
            slist_append: load_sym(handle, c"curl_slist_append")?,
            slist_free_all: load_sym(handle, c"curl_slist_free_all")?,
            multi_init: load_sym(handle, c"curl_multi_init")?,
            multi_cleanup: load_sym(handle, c"curl_multi_cleanup")?,
            multi_add_handle: load_sym(handle, c"curl_multi_add_handle")?,
            multi_remove_handle: load_sym(handle, c"curl_multi_remove_handle")?,
            multi_setopt_ptr: load_sym(handle, c"curl_multi_setopt")?,
            multi_setopt_socket_cb: load_sym(handle, c"curl_multi_setopt")?,
            multi_setopt_timer_cb: load_sym(handle, c"curl_multi_setopt")?,
            multi_socket_action: load_sym(handle, c"curl_multi_socket_action")?,
            multi_info_read: load_sym(handle, c"curl_multi_info_read")?,
        })
    }
}

pub(super) fn curl_lib() -> Result<&'static CurlLib, String> {
    match CURL_LIB.get_or_init(init_curl_lib) {
        Ok(lib) => Ok(lib),
        Err(err) => Err(err.clone()),
    }
}

pub(super) fn curl_error_string(lib: &CurlLib, code: c_int) -> String {
    #[expect(
        unsafe_code,
        reason = "curl_easy_strerror returns a static NUL-terminated C string."
    )]
    // SAFETY: `curl_easy_strerror` always returns a valid static C string.
    let ptr = unsafe { (lib.easy_strerror)(code) };
    if ptr.is_null() {
        return format!("curl_error_{code}");
    }
    #[expect(
        unsafe_code,
        reason = "CStr::from_ptr reads the static NUL-terminated error message from libcurl."
    )]
    // SAFETY: `ptr` is non-null and guaranteed NUL-terminated by libcurl.
    unsafe { CStr::from_ptr(ptr) }
        .to_string_lossy()
        .into_owned()
}

pub(super) struct OwnedSlist {
    lib: &'static CurlLib,
    ptr: *mut CurlSlist,
}

#[expect(
    unsafe_code,
    reason = "OwnedSlist has exclusive ownership of its libcurl linked list."
)]
// SAFETY: `OwnedSlist` has exclusive ownership of the libcurl linked list and frees it on drop.
unsafe impl Send for OwnedSlist {}

impl OwnedSlist {
    pub(super) const fn new(lib: &'static CurlLib) -> Self {
        Self {
            lib,
            ptr: std::ptr::null_mut(),
        }
    }

    pub(super) fn append(&mut self, value: &str) -> Result<(), String> {
        let cstr = CString::new(value).map_err(|_| "curl_slist_nul_byte".to_owned())?;
        #[expect(
            unsafe_code,
            reason = "curl_slist_append appends a NUL-terminated C string to the linked list."
        )]
        // SAFETY: `self.ptr` is null or a valid slist, and `cstr` is NUL-terminated.
        let next = unsafe { (self.lib.slist_append)(self.ptr, cstr.as_ptr()) };
        if next.is_null() {
            return Err("curl_slist_oom".to_owned());
        }
        self.ptr = next;
        Ok(())
    }

    pub(super) const fn as_ptr(&self) -> *mut CurlSlist {
        self.ptr
    }
}

impl Drop for OwnedSlist {
    fn drop(&mut self) {
        if !self.ptr.is_null() {
            #[expect(
                unsafe_code,
                reason = "curl_slist_free_all frees the owned linked list allocated by libcurl."
            )]
            // SAFETY: `self.ptr` was allocated by `curl_slist_append` and is freed once here.
            unsafe {
                (self.lib.slist_free_all)(self.ptr);
            }
            self.ptr = std::ptr::null_mut();
        }
    }
}

pub(super) fn poll_fd_nonblocking(fd: CurlSocket, readable: bool, writable: bool) -> c_int {
    let mut events: i16 = 0;
    if readable {
        events |= libc::POLLIN;
    }
    if writable {
        events |= libc::POLLOUT;
    }
    let mut pfd = libc::pollfd {
        fd,
        events,
        revents: 0,
    };
    #[expect(
        unsafe_code,
        reason = "Non-blocking libc::poll checks whether edge-triggered AsyncFd still has ready I/O."
    )]
    // SAFETY: `pfd` points to a valid single `libc::pollfd` struct.
    let rc = unsafe { libc::poll(&raw mut pfd, 1, 0) };
    if rc <= 0 {
        return 0;
    }
    let mut mask = 0_i32;
    if (pfd.revents & (libc::POLLIN | libc::POLLHUP | libc::POLLERR)) != 0 && readable {
        mask |= CURL_CSELECT_IN;
    }
    if (pfd.revents & (libc::POLLOUT | libc::POLLERR)) != 0 && writable {
        mask |= CURL_CSELECT_OUT;
    }
    mask
}
