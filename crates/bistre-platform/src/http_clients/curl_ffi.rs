//! Audited dynamic `libcurl.so.4` FFI shim (`dlopen`/`dlsym`) and safe RAII handles.

use std::ffi::{CStr, CString, c_char, c_int, c_long, c_void};
use std::io;
use std::os::fd::RawFd;
use std::sync::OnceLock;

use tokio::io::Interest;
use tokio::io::unix::AsyncFd;

pub(super) use super::curl_consts::*;

static CURL_LIB: OnceLock<Result<CurlLib, String>> = OnceLock::new();

#[expect(unsafe_code, reason = "dlsym resolves libcurl C symbols.")]
unsafe fn load_sym<T: Copy>(handle: *mut c_void, name: &CStr) -> Result<T, String> {
    // SAFETY: `handle` is a valid dlopen handle and `name` is NUL-terminated.
    let sym = unsafe { libc::dlsym(handle, name.as_ptr()) };
    if sym.is_null() {
        return Err(format!("missing_libcurl_symbol:{}", name.to_string_lossy()));
    }
    // SAFETY: Caller specifies the exact C ABI signature matching the libcurl symbol.
    Ok(unsafe { std::mem::transmute_copy(&sym) })
}

#[expect(unsafe_code, reason = "Loads libcurl.so.4 symbols via dlsym.")]
unsafe fn load_curl_symbols(handle: *mut c_void) -> Result<CurlLib, String> {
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
            multi_setopt_long: load_sym(handle, c"curl_multi_setopt")?,
            multi_setopt_socket_cb: load_sym(handle, c"curl_multi_setopt")?,
            multi_setopt_timer_cb: load_sym(handle, c"curl_multi_setopt")?,
            multi_socket_action: load_sym(handle, c"curl_multi_socket_action")?,
            multi_info_read: load_sym(handle, c"curl_multi_info_read")?,
        })
    }
}

#[expect(unsafe_code, reason = "Loads libcurl.so.4 via dlopen/dlclose.")]
fn init_curl_lib() -> Result<CurlLib, String> {
    // SAFETY: `dlopen` with a NUL-terminated soname returns a valid handle or null.
    let handle =
        unsafe { libc::dlopen(c"libcurl.so.4".as_ptr(), libc::RTLD_NOW | libc::RTLD_LOCAL) };
    if handle.is_null() {
        return Err("libcurl.so.4_load_failed".to_owned());
    }
    // SAFETY: `handle` is a valid non-null dlopen handle.
    match unsafe { load_curl_symbols(handle) } {
        Ok(lib) => Ok(lib),
        Err(err) => {
            // SAFETY: `handle` failed initialization and is not retained anywhere.
            unsafe {
                let rc = libc::dlclose(handle);
                if rc != 0 {
                    tracing::trace!(rc, "dlclose failed after libcurl init error");
                }
            }
            Err(err)
        }
    }
}

pub(super) fn curl_lib() -> Result<&'static CurlLib, String> {
    match CURL_LIB.get_or_init(init_curl_lib) {
        Ok(lib) => Ok(lib),
        Err(err) => Err(err.clone()),
    }
}

#[expect(unsafe_code, reason = "Reads static libcurl strerror C string.")]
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

#[expect(unsafe_code, reason = "Registers CONNECT_ONLY fd with AsyncFd.")]
pub(super) fn register_borrowed_fd_rw(fd: RawFd) -> io::Result<AsyncFd<BorrowedSocket>> {
    // SAFETY: Caller drops `AsyncFd` before `SafeEasy` drops.
    unsafe { AsyncFd::register(BorrowedSocket(fd)) }.map_err(io::Error::from)
}

pub(super) struct OwnedSlist {
    lib: &'static CurlLib,
    ptr: *mut CurlSlist,
}

#[expect(unsafe_code, reason = "OwnedSlist exclusively owns its slist.")]
// SAFETY: `OwnedSlist` has exclusive ownership of the libcurl linked list and frees it on drop.
unsafe impl Send for OwnedSlist {}

impl OwnedSlist {
    pub(super) const fn new(lib: &'static CurlLib) -> Self {
        Self {
            lib,
            ptr: std::ptr::null_mut(),
        }
    }

    #[expect(unsafe_code, reason = "Appends C string to libcurl slist.")]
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

#[expect(unsafe_code, reason = "libcurl header callback FFI trampoline.")]
unsafe extern "C" fn header_trampoline<T: CurlTransferSink>(
    ptr: *const c_char,
    size: usize,
    nmemb: usize,
    userp: *mut c_void,
) -> usize {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let Some(total) = size.checked_mul(nmemb) else {
            return 0;
        };
        if userp.is_null() || (total > 0 && ptr.is_null()) {
            return 0;
        }
        // SAFETY: `ptr` points to `total` valid bytes (or `total == 0`); `userp` points to pinned `T`.
        let ok = unsafe {
            let slice = if total == 0 {
                &[]
            } else {
                std::slice::from_raw_parts(ptr.cast(), total)
            };
            (&mut *userp.cast::<T>()).on_header(slice)
        };
        if ok { total } else { 0 }
    }))
    .unwrap_or(0)
}

#[expect(unsafe_code, reason = "libcurl write callback FFI trampoline.")]
unsafe extern "C" fn write_trampoline<T: CurlTransferSink>(
    ptr: *const c_char,
    size: usize,
    nmemb: usize,
    userp: *mut c_void,
) -> usize {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let Some(total) = size.checked_mul(nmemb) else {
            return 0;
        };
        if total == 0 || ptr.is_null() || userp.is_null() {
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

#[expect(unsafe_code, reason = "SafeEasy exclusively owns its handle.")]
// SAFETY: `SafeEasy` owns the `CURL*` handle exclusively and cleans it up on drop.
unsafe impl Send for SafeEasy {}

impl Drop for SafeEasy {
    #[expect(unsafe_code, reason = "Cleans up owned libcurl easy handle.")]
    fn drop(&mut self) {
        if !self.ptr.is_null() {
            // SAFETY: `self.ptr` is valid and owned exclusively by `SafeEasy`.
            unsafe { (self.lib.easy_cleanup)(self.ptr) };
            self.ptr = std::ptr::null_mut();
        }
    }
}

#[expect(unsafe_code, reason = "SafeEasy wraps libcurl easy FFI calls.")]
impl SafeEasy {
    pub(super) fn new(lib: &'static CurlLib) -> Option<Self> {
        // SAFETY: `curl_easy_init` allocates a fresh easy handle or returns null.
        let ptr = unsafe { (lib.easy_init)() };
        (!ptr.is_null()).then_some(Self { lib, ptr })
    }

    pub(super) fn id(&self) -> usize {
        self.ptr as usize
    }

    fn check_rc(&self, rc: c_int) -> Result<(), String> {
        if rc == CURLE_OK {
            Ok(())
        } else {
            Err(curl_error_string(self.lib, rc))
        }
    }

    pub(super) fn setopt_cstr(&self, opt: c_int, val: &CStr) -> Result<(), String> {
        // SAFETY: `self.ptr` is valid and `val` is NUL-terminated.
        self.check_rc(unsafe { (self.lib.easy_setopt_ptr)(self.ptr, opt, val.as_ptr().cast()) })
    }

    pub(super) fn setopt_long(&self, opt: c_int, val: c_long) -> Result<(), String> {
        // SAFETY: `self.ptr` is valid.
        self.check_rc(unsafe { (self.lib.easy_setopt_long)(self.ptr, opt, val) })
    }

    pub(super) fn setopt_slist(&self, opt: c_int, slist: &OwnedSlist) -> Result<(), String> {
        // SAFETY: `self.ptr` and `slist.ptr` are valid; caller keeps `slist` alive past `SafeEasy`.
        self.check_rc(unsafe { (self.lib.easy_setopt_ptr)(self.ptr, opt, slist.ptr.cast()) })
    }

    pub(super) fn setopt_postfields(&self, body: &[u8]) -> Result<(), String> {
        let len = i64::try_from(body.len()).map_err(|_| "curl_postfields_too_large".to_owned())?;
        // SAFETY: `self.ptr` is valid; caller keeps `body` alive for the lifetime of `SafeEasy`.
        let (r1, r2) = unsafe {
            (
                (self.lib.easy_setopt_ptr)(self.ptr, CURLOPT_POSTFIELDS, body.as_ptr().cast()),
                (self.lib.easy_setopt_i64)(self.ptr, CURLOPT_POSTFIELDSIZE_LARGE, len),
            )
        };
        self.check_rc(r1)?;
        self.check_rc(r2)
    }

    pub(super) fn set_transfer_sink<T: CurlTransferSink>(
        &self,
        sink: &mut T,
    ) -> Result<(), String> {
        let ctx: *mut c_void = (&raw mut *sink).cast();
        // SAFETY: Caller keeps heap-allocated `sink` pinned and alive past `SafeEasy::drop`.
        let rcs = unsafe {
            [
                (self.lib.easy_setopt_write_cb)(
                    self.ptr,
                    CURLOPT_HEADERFUNCTION,
                    header_trampoline::<T>,
                ),
                (self.lib.easy_setopt_ptr)(self.ptr, CURLOPT_HEADERDATA, ctx),
                (self.lib.easy_setopt_write_cb)(
                    self.ptr,
                    CURLOPT_WRITEFUNCTION,
                    write_trampoline::<T>,
                ),
                (self.lib.easy_setopt_ptr)(self.ptr, CURLOPT_WRITEDATA, ctx),
            ]
        };
        for rc in rcs {
            self.check_rc(rc)?;
        }
        Ok(())
    }

    pub(super) fn pause_cont(&self) -> Result<(), String> {
        // SAFETY: `self.ptr` is valid.
        self.check_rc(unsafe { (self.lib.easy_pause)(self.ptr, CURLPAUSE_CONT) })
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

#[expect(unsafe_code, reason = "libcurl socket callback FFI trampoline.")]
unsafe extern "C" fn socket_trampoline<S: CurlMultiSink>(
    _easy: *mut CurlEasy,
    fd: CurlSocket,
    what: c_int,
    userp: *mut c_void,
    _socketp: *mut c_void,
) -> c_int {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if userp.is_null() {
            return -1;
        }
        // SAFETY: `userp` is non-null and points to the pinned `S` owned by the driver task.
        unsafe { (&mut *userp.cast::<S>()).on_socket(fd, what) };
        0
    }))
    .unwrap_or(-1)
}

#[expect(unsafe_code, reason = "libcurl timer callback FFI trampoline.")]
unsafe extern "C" fn timer_trampoline<S: CurlMultiSink>(
    _multi: *mut CurlMulti,
    timeout_ms: c_long,
    userp: *mut c_void,
) -> c_int {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if userp.is_null() {
            return -1;
        }
        // SAFETY: `userp` is non-null and points to the pinned `S` owned by the driver task.
        unsafe { (&mut *userp.cast::<S>()).on_timer(timeout_ms) };
        0
    }))
    .unwrap_or(-1)
}

pub(super) struct SafeMulti {
    lib: &'static CurlLib,
    ptr: *mut CurlMulti,
}

#[expect(unsafe_code, reason = "SafeMulti exclusively owns its handle.")]
// SAFETY: `SafeMulti` is owned and polled exclusively by a single Tokio multi driver task.
unsafe impl Send for SafeMulti {}

impl Drop for SafeMulti {
    #[expect(unsafe_code, reason = "Cleans up owned libcurl multi handle.")]
    fn drop(&mut self) {
        if !self.ptr.is_null() {
            // SAFETY: All easy handles are removed before `SafeMulti` drops.
            let rc = unsafe { (self.lib.multi_cleanup)(self.ptr) };
            if rc != CURLM_OK {
                tracing::trace!(rc, "curl_multi_cleanup returned non-zero");
            }
            self.ptr = std::ptr::null_mut();
        }
    }
}

#[expect(unsafe_code, reason = "SafeMulti wraps libcurl multi FFI calls.")]
impl SafeMulti {
    pub(super) fn new<S: CurlMultiSink>(lib: &'static CurlLib, sink: &mut S) -> Option<Self> {
        // SAFETY: `curl_multi_init` allocates a fresh multi handle or returns null.
        let ptr = unsafe { (lib.multi_init)() };
        if ptr.is_null() {
            return None;
        }
        let multi = Self { lib, ptr };
        let userp: *mut c_void = (&raw mut *sink).cast();
        // SAFETY: Caller keeps `sink` pinned and alive past `SafeMulti::drop`.
        let ok = unsafe {
            (lib.multi_setopt_socket_cb)(ptr, CURLMOPT_SOCKETFUNCTION, socket_trampoline::<S>)
                == CURLM_OK
                && (lib.multi_setopt_ptr)(ptr, CURLMOPT_SOCKETDATA, userp) == CURLM_OK
                && (lib.multi_setopt_timer_cb)(ptr, CURLMOPT_TIMERFUNCTION, timer_trampoline::<S>)
                    == CURLM_OK
                && (lib.multi_setopt_ptr)(ptr, CURLMOPT_TIMERDATA, userp) == CURLM_OK
        };
        if !ok {
            tracing::warn!("failed to configure libcurl multi callbacks");
            return None;
        }
        // Enable HTTP/2 stream multiplexing on reused TLS connections; degrade gracefully if unsupported.
        // SAFETY: `ptr` is valid and `CURLMOPT_PIPELINING` takes a `c_long` bitmask.
        let mux_rc =
            unsafe { (lib.multi_setopt_long)(ptr, CURLMOPT_PIPELINING, CURLPIPE_MULTIPLEX) };
        if mux_rc != CURLM_OK {
            tracing::debug!(
                rc = mux_rc,
                "libcurl HTTP/2 multiplexing unavailable; falling back to HTTP/1.1"
            );
        }
        Some(multi)
    }

    pub(super) fn add_handle(&self, easy: &SafeEasy) -> Result<(), c_int> {
        // SAFETY: `self.ptr` and `easy.ptr` are valid handles owned by the driver task.
        let rc = unsafe { (self.lib.multi_add_handle)(self.ptr, easy.ptr) };
        if rc == CURLM_OK { Ok(()) } else { Err(rc) }
    }

    pub(super) fn remove_handle(&self, easy: &SafeEasy) -> Result<(), c_int> {
        // SAFETY: `easy.ptr` belongs to `self.ptr`.
        let rc = unsafe { (self.lib.multi_remove_handle)(self.ptr, easy.ptr) };
        if rc == CURLM_OK { Ok(()) } else { Err(rc) }
    }

    pub(super) fn socket_action(
        &self,
        fd: CurlSocket,
        ev_bitmask: c_int,
        running: &mut c_int,
    ) -> Result<(), c_int> {
        // SAFETY: `self.ptr` is valid and owned exclusively by the driver task.
        let rc = unsafe { (self.lib.multi_socket_action)(self.ptr, fd, ev_bitmask, running) };
        if rc == CURLM_OK { Ok(()) } else { Err(rc) }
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

#[expect(unsafe_code, reason = "Non-blocking libc::poll checks fd readiness.")]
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
    decode_poll_revents(pfd.revents, readable, writable)
}
