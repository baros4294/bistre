//! Audited dynamic `libcurl.so.4` FFI shim (`dlopen`/`dlsym`) and safe RAII handles.

use std::ffi::{CStr, CString, c_char, c_int, c_long, c_void};
use std::io;
use std::os::fd::RawFd;
use std::sync::OnceLock;

use tokio::io::Interest;
use tokio::io::unix::AsyncFd;

pub(super) use super::curl_consts::*;

type CurlEasy = c_void;
type CurlMulti = c_void;
type CurlSlist = c_void;

#[repr(C)]
union CurlMsgData {
    _whatever: *mut c_void,
    result: c_int,
}

#[repr(C)]
struct CurlMsg {
    msg: c_int,
    easy_handle: *mut CurlEasy,
    data: CurlMsgData,
}

type WriteCb = unsafe extern "C" fn(*const c_char, usize, usize, *mut c_void) -> usize;
type SocketCb =
    unsafe extern "C" fn(*mut CurlEasy, CurlSocket, c_int, *mut c_void, *mut c_void) -> c_int;
type TimerCb = unsafe extern "C" fn(*mut CurlMulti, c_long, *mut c_void) -> c_int;

pub(super) struct CurlLib {
    easy_init: unsafe extern "C" fn() -> *mut CurlEasy,
    easy_cleanup: unsafe extern "C" fn(*mut CurlEasy),
    easy_setopt_ptr: unsafe extern "C" fn(*mut CurlEasy, c_int, *const c_void) -> c_int,
    easy_setopt_long: unsafe extern "C" fn(*mut CurlEasy, c_int, c_long) -> c_int,
    easy_setopt_i64: unsafe extern "C" fn(*mut CurlEasy, c_int, i64) -> c_int,
    easy_setopt_write_cb: unsafe extern "C" fn(*mut CurlEasy, c_int, WriteCb) -> c_int,
    easy_perform: unsafe extern "C" fn(*mut CurlEasy) -> c_int,
    easy_pause: unsafe extern "C" fn(*mut CurlEasy, c_int) -> c_int,
    easy_getinfo_socket: unsafe extern "C" fn(*mut CurlEasy, c_int, *mut CurlSocket) -> c_int,
    easy_recv: unsafe extern "C" fn(*mut CurlEasy, *mut c_void, usize, *mut usize) -> c_int,
    easy_send: unsafe extern "C" fn(*mut CurlEasy, *const c_void, usize, *mut usize) -> c_int,
    easy_strerror: unsafe extern "C" fn(c_int) -> *const c_char,
    slist_append: unsafe extern "C" fn(*mut CurlSlist, *const c_char) -> *mut CurlSlist,
    slist_free_all: unsafe extern "C" fn(*mut CurlSlist),
    multi_init: unsafe extern "C" fn() -> *mut CurlMulti,
    multi_cleanup: unsafe extern "C" fn(*mut CurlMulti) -> c_int,
    multi_add_handle: unsafe extern "C" fn(*mut CurlMulti, *mut CurlEasy) -> c_int,
    multi_remove_handle: unsafe extern "C" fn(*mut CurlMulti, *mut CurlEasy) -> c_int,
    multi_setopt_ptr: unsafe extern "C" fn(*mut CurlMulti, c_int, *const c_void) -> c_int,
    multi_setopt_socket_cb: unsafe extern "C" fn(*mut CurlMulti, c_int, SocketCb) -> c_int,
    multi_setopt_timer_cb: unsafe extern "C" fn(*mut CurlMulti, c_int, TimerCb) -> c_int,
    multi_socket_action:
        unsafe extern "C" fn(*mut CurlMulti, CurlSocket, c_int, *mut c_int) -> c_int,
    multi_info_read: unsafe extern "C" fn(*mut CurlMulti, *mut c_int) -> *mut CurlMsg,
}

static CURL_LIB: OnceLock<Result<CurlLib, String>> = OnceLock::new();

#[expect(
    unsafe_code,
    reason = "dlsym resolves C function pointers from libcurl.so.4."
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
    reason = "Loads system libcurl.so.4 once via dlopen/dlsym."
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

#[expect(
    unsafe_code,
    reason = "Reads static NUL-terminated error string from libcurl."
)]
pub(super) fn curl_error_string(lib: &CurlLib, code: c_int) -> String {
    // SAFETY: `curl_easy_strerror` always returns a valid static C string.
    let ptr = unsafe { (lib.easy_strerror)(code) };
    if ptr.is_null() {
        return format!("curl_error_{code}");
    }
    // SAFETY: `ptr` is non-null and guaranteed NUL-terminated by libcurl.
    unsafe { CStr::from_ptr(ptr) }
        .to_string_lossy()
        .into_owned()
}

#[expect(unsafe_code, reason = "Registers libcurl-owned fd with Tokio AsyncFd.")]
pub(super) fn register_borrowed_fd(
    fd: RawFd,
    interest: Interest,
) -> io::Result<AsyncFd<BorrowedSocket>> {
    // SAFETY: Caller drops `AsyncFd` before libcurl closes `fd`.
    unsafe { AsyncFd::register_with_interest(BorrowedSocket(fd), interest) }
        .map_err(io::Error::from)
}

#[expect(
    unsafe_code,
    reason = "Registers libcurl CONNECT_ONLY fd with Tokio AsyncFd."
)]
pub(super) fn register_borrowed_fd_rw(fd: RawFd) -> io::Result<AsyncFd<BorrowedSocket>> {
    // SAFETY: Caller drops `AsyncFd` before `SafeEasy` drops.
    unsafe { AsyncFd::register(BorrowedSocket(fd)) }.map_err(io::Error::from)
}

pub(super) struct OwnedSlist {
    lib: &'static CurlLib,
    ptr: *mut CurlSlist,
}

#[expect(
    unsafe_code,
    reason = "OwnedSlist exclusively owns its libcurl linked list."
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

    #[expect(
        unsafe_code,
        reason = "Appends a NUL-terminated C string to the libcurl slist."
    )]
    pub(super) fn append(&mut self, value: &str) -> Result<(), String> {
        let cstr = CString::new(value).map_err(|_| "curl_slist_nul_byte".to_owned())?;
        // SAFETY: `self.ptr` is null or a valid slist, and `cstr` is NUL-terminated.
        let next = unsafe { (self.lib.slist_append)(self.ptr, cstr.as_ptr()) };
        if next.is_null() {
            return Err("curl_slist_oom".to_owned());
        }
        self.ptr = next;
        Ok(())
    }
}

impl Drop for OwnedSlist {
    #[expect(unsafe_code, reason = "Frees the owned libcurl linked list on drop.")]
    fn drop(&mut self) {
        if !self.ptr.is_null() {
            // SAFETY: `self.ptr` was allocated by `curl_slist_append` and is freed once here.
            unsafe { (self.lib.slist_free_all)(self.ptr) };
            self.ptr = std::ptr::null_mut();
        }
    }
}

#[expect(
    unsafe_code,
    reason = "libcurl invokes header callback with valid slice and sink."
)]
unsafe extern "C" fn header_trampoline<T: CurlTransferSink>(
    ptr: *const c_char,
    size: usize,
    nmemb: usize,
    userp: *mut c_void,
) -> usize {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let total = size.saturating_mul(nmemb);
        // SAFETY: `ptr` points to `total` valid bytes; `userp` points to pinned `T`.
        unsafe {
            (&mut *userp.cast::<T>()).on_header(std::slice::from_raw_parts(ptr.cast(), total));
        }
        total
    }))
    .unwrap_or(0)
}

#[expect(
    unsafe_code,
    reason = "libcurl invokes write callback with valid slice and sink."
)]
unsafe extern "C" fn write_trampoline<T: CurlTransferSink>(
    ptr: *const c_char,
    size: usize,
    nmemb: usize,
    userp: *mut c_void,
) -> usize {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let total = size.saturating_mul(nmemb);
        if total == 0 {
            return 0;
        }
        // SAFETY: `ptr` points to `total` valid bytes; `userp` points to pinned `T`.
        unsafe { (&mut *userp.cast::<T>()).on_write(std::slice::from_raw_parts(ptr.cast(), total)) }
    }))
    .unwrap_or(0)
}

pub(super) struct SafeEasy {
    lib: &'static CurlLib,
    ptr: *mut CurlEasy,
}

#[expect(
    unsafe_code,
    reason = "SafeEasy exclusively owns its libcurl easy handle."
)]
// SAFETY: `SafeEasy` owns the `CURL*` handle exclusively and cleans it up on drop.
unsafe impl Send for SafeEasy {}

impl Drop for SafeEasy {
    #[expect(
        unsafe_code,
        reason = "Cleans up the owned libcurl easy handle on drop."
    )]
    fn drop(&mut self) {
        if !self.ptr.is_null() {
            // SAFETY: `self.ptr` is valid and owned exclusively by `SafeEasy`.
            unsafe { (self.lib.easy_cleanup)(self.ptr) };
            self.ptr = std::ptr::null_mut();
        }
    }
}

#[expect(
    unsafe_code,
    reason = "SafeEasy wraps libcurl easy FFI calls behind Rust types."
)]
impl SafeEasy {
    pub(super) fn new(lib: &'static CurlLib) -> Option<Self> {
        // SAFETY: `curl_easy_init` allocates a fresh easy handle or returns null.
        let ptr = unsafe { (lib.easy_init)() };
        (!ptr.is_null()).then_some(Self { lib, ptr })
    }

    pub(super) fn id(&self) -> usize {
        self.ptr as usize
    }

    pub(super) fn setopt_cstr(&self, opt: c_int, val: &CStr) {
        // SAFETY: `self.ptr` is valid and `val` is NUL-terminated.
        let _rc = unsafe { (self.lib.easy_setopt_ptr)(self.ptr, opt, val.as_ptr().cast()) };
    }

    pub(super) fn setopt_long(&self, opt: c_int, val: c_long) {
        // SAFETY: `self.ptr` is valid.
        let _rc = unsafe { (self.lib.easy_setopt_long)(self.ptr, opt, val) };
    }

    pub(super) fn setopt_slist(&self, opt: c_int, slist: &OwnedSlist) {
        // SAFETY: `self.ptr` and `slist.ptr` are valid; caller keeps `slist` alive past `SafeEasy`.
        let _rc = unsafe { (self.lib.easy_setopt_ptr)(self.ptr, opt, slist.ptr.cast()) };
    }

    pub(super) fn setopt_postfields(&self, body: &[u8]) {
        let len = i64::try_from(body.len()).unwrap_or(i64::MAX);
        // SAFETY: Caller keeps `body` alive for the lifetime of `SafeEasy`.
        unsafe {
            let _r1 =
                (self.lib.easy_setopt_ptr)(self.ptr, CURLOPT_POSTFIELDS, body.as_ptr().cast());
            let _r2 = (self.lib.easy_setopt_i64)(self.ptr, CURLOPT_POSTFIELDSIZE_LARGE, len);
        }
    }

    pub(super) fn set_transfer_sink<T: CurlTransferSink>(&self, sink: &mut T) {
        let ctx: *mut c_void = (&raw mut *sink).cast();
        // SAFETY: Caller keeps heap-allocated `sink` pinned and alive past `SafeEasy::drop`.
        unsafe {
            let _r1 = (self.lib.easy_setopt_write_cb)(
                self.ptr,
                CURLOPT_HEADERFUNCTION,
                header_trampoline::<T>,
            );
            let _r2 = (self.lib.easy_setopt_ptr)(self.ptr, CURLOPT_HEADERDATA, ctx);
            let _r3 = (self.lib.easy_setopt_write_cb)(
                self.ptr,
                CURLOPT_WRITEFUNCTION,
                write_trampoline::<T>,
            );
            let _r4 = (self.lib.easy_setopt_ptr)(self.ptr, CURLOPT_WRITEDATA, ctx);
        }
    }

    pub(super) fn pause_cont(&self) {
        // SAFETY: `self.ptr` is valid.
        let _rc = unsafe { (self.lib.easy_pause)(self.ptr, CURLPAUSE_CONT) };
    }

    pub(super) fn perform(&self) -> c_int {
        // SAFETY: `self.ptr` is configured with valid options.
        unsafe { (self.lib.easy_perform)(self.ptr) }
    }

    pub(super) fn active_socket(&self) -> Result<RawFd, c_int> {
        let mut sock: CurlSocket = -1;
        // SAFETY: `self.ptr` completed `CURLOPT_CONNECT_ONLY`.
        let rc = unsafe {
            (self.lib.easy_getinfo_socket)(self.ptr, CURLINFO_ACTIVESOCKET, &raw mut sock)
        };
        if rc == CURLE_OK && sock >= 0 {
            Ok(sock)
        } else {
            Err(rc)
        }
    }

    pub(super) fn recv(&self, dst: &mut [u8]) -> Result<usize, c_int> {
        let mut n = 0_usize;
        // SAFETY: `dst` is writable for `dst.len()` bytes.
        let rc = unsafe {
            (self.lib.easy_recv)(self.ptr, dst.as_mut_ptr().cast(), dst.len(), &raw mut n)
        };
        if rc == CURLE_OK { Ok(n) } else { Err(rc) }
    }

    pub(super) fn send(&self, src: &[u8]) -> Result<usize, c_int> {
        let mut n = 0_usize;
        // SAFETY: `src` is readable for `src.len()` bytes.
        let rc =
            unsafe { (self.lib.easy_send)(self.ptr, src.as_ptr().cast(), src.len(), &raw mut n) };
        if rc == CURLE_OK { Ok(n) } else { Err(rc) }
    }
}

#[expect(
    unsafe_code,
    reason = "libcurl invokes socket callback on the multi driver task."
)]
unsafe extern "C" fn socket_trampoline<S: CurlMultiSink>(
    _easy: *mut CurlEasy,
    fd: CurlSocket,
    what: c_int,
    userp: *mut c_void,
    _socketp: *mut c_void,
) -> c_int {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        // SAFETY: `userp` points to the pinned `S` owned by the driver task.
        unsafe { (&mut *userp.cast::<S>()).on_socket(fd, what) };
        0
    }))
    .unwrap_or(-1)
}

#[expect(
    unsafe_code,
    reason = "libcurl invokes timer callback on the multi driver task."
)]
unsafe extern "C" fn timer_trampoline<S: CurlMultiSink>(
    _multi: *mut CurlMulti,
    timeout_ms: c_long,
    userp: *mut c_void,
) -> c_int {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        // SAFETY: `userp` points to the pinned `S` owned by the driver task.
        unsafe { (&mut *userp.cast::<S>()).on_timer(timeout_ms) };
        0
    }))
    .unwrap_or(-1)
}

pub(super) struct SafeMulti {
    lib: &'static CurlLib,
    ptr: *mut CurlMulti,
}

#[expect(
    unsafe_code,
    reason = "SafeMulti exclusively owns its libcurl multi handle."
)]
// SAFETY: `SafeMulti` is owned and polled exclusively by a single Tokio multi driver task.
unsafe impl Send for SafeMulti {}

impl Drop for SafeMulti {
    #[expect(
        unsafe_code,
        reason = "Cleans up the owned libcurl multi handle on drop."
    )]
    fn drop(&mut self) {
        if !self.ptr.is_null() {
            // SAFETY: All easy handles are removed before `SafeMulti` drops.
            let _rc = unsafe { (self.lib.multi_cleanup)(self.ptr) };
            self.ptr = std::ptr::null_mut();
        }
    }
}

#[expect(
    unsafe_code,
    reason = "SafeMulti wraps libcurl multi FFI calls behind Rust types."
)]
impl SafeMulti {
    pub(super) fn new<S: CurlMultiSink>(lib: &'static CurlLib, sink: &mut S) -> Option<Self> {
        // SAFETY: `curl_multi_init` allocates a fresh multi handle or returns null.
        let ptr = unsafe { (lib.multi_init)() };
        if ptr.is_null() {
            return None;
        }
        let userp: *mut c_void = (&raw mut *sink).cast();
        // SAFETY: Caller keeps `sink` pinned and alive past `SafeMulti::drop`.
        unsafe {
            let _r1 =
                (lib.multi_setopt_socket_cb)(ptr, CURLMOPT_SOCKETFUNCTION, socket_trampoline::<S>);
            let _r2 = (lib.multi_setopt_ptr)(ptr, CURLMOPT_SOCKETDATA, userp);
            let _r3 =
                (lib.multi_setopt_timer_cb)(ptr, CURLMOPT_TIMERFUNCTION, timer_trampoline::<S>);
            let _r4 = (lib.multi_setopt_ptr)(ptr, CURLMOPT_TIMERDATA, userp);
        }
        Some(Self { lib, ptr })
    }

    pub(super) fn add_handle(&self, easy: &SafeEasy) {
        // SAFETY: `self.ptr` and `easy.ptr` are valid handles owned by the driver task.
        let _rc = unsafe { (self.lib.multi_add_handle)(self.ptr, easy.ptr) };
    }

    pub(super) fn remove_handle(&self, easy: &SafeEasy) {
        // SAFETY: `easy.ptr` belongs to `self.ptr`.
        let _rc = unsafe { (self.lib.multi_remove_handle)(self.ptr, easy.ptr) };
    }

    pub(super) fn socket_action(&self, fd: CurlSocket, ev_bitmask: c_int, running: &mut c_int) {
        // SAFETY: `self.ptr` is valid and owned exclusively by the driver task.
        let _rc = unsafe { (self.lib.multi_socket_action)(self.ptr, fd, ev_bitmask, running) };
    }

    pub(super) fn next_done(&self) -> Option<(usize, c_int)> {
        loop {
            let mut msgs_left: c_int = 0;
            // SAFETY: `self.ptr` is valid and owned exclusively by the driver task.
            let msg_ptr = unsafe { (self.lib.multi_info_read)(self.ptr, &raw mut msgs_left) };
            if msg_ptr.is_null() {
                return None;
            }
            // SAFETY: `msg_ptr` is non-null and valid until the next multi call.
            let (kind, easy, result) = unsafe {
                (
                    (*msg_ptr).msg,
                    (*msg_ptr).easy_handle,
                    (*msg_ptr).data.result,
                )
            };
            if kind == CURLMSG_DONE {
                return Some((easy as usize, result));
            }
        }
    }
}

#[expect(
    unsafe_code,
    reason = "Non-blocking libc::poll checks edge-triggered fd readiness."
)]
pub(super) fn poll_fd_nonblocking(fd: CurlSocket, readable: bool, writable: bool) -> c_int {
    let events = if readable { libc::POLLIN } else { 0 } | if writable { libc::POLLOUT } else { 0 };
    let mut pfd = libc::pollfd {
        fd,
        events,
        revents: 0,
    };
    // SAFETY: `pfd` points to a valid single `libc::pollfd` struct.
    if unsafe { libc::poll(&raw mut pfd, 1, 0) } <= 0 {
        return 0;
    }
    let in_mask = if (pfd.revents & (libc::POLLIN | libc::POLLHUP | libc::POLLERR)) != 0 && readable
    {
        CURL_CSELECT_IN
    } else {
        0
    };
    let out_mask = if (pfd.revents & (libc::POLLOUT | libc::POLLERR)) != 0 && writable {
        CURL_CSELECT_OUT
    } else {
        0
    };
    in_mask | out_mask
}
