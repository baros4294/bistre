//! Minimal direct `jni-sys` wrapper for the Android HTTP/TLS bridge.
//!
//! Replaces the `jni` crate (and its `combine`/`cesu8` transitive dependencies) with a
//! thin, RAII-scoped wrapper that deletes every local reference on drop and clears/maps
//! every Java exception explicitly.

#![expect(
    unsafe_code,
    reason = "Direct JNI C-ABI calls against Android ART through jni-sys function tables."
)]

use std::ffi::{CStr, c_void};
use std::marker::PhantomData;
use std::ptr;

use jni_sys::{
    JNI_EDETACHED, JNI_OK, JNI_VERSION_1_6, JNIEnv, JavaVM, jarray, jbyte, jbyteArray, jchar,
    jclass, jmethodID, jobject, jobjectArray, jsize, jstring, jvalue,
};

pub(super) use super::jni_raw_types::{JniError, jval_int, jval_obj};
use super::jni_raw_types::{
    MAX_JNI_BYTE_ARRAY_LEN, MAX_JNI_STRING_UNITS, checked_jni_len, checked_non_negative_i32,
};

/// RAII-managed JNI local reference that calls `DeleteLocalRef` on drop.
pub(super) struct LocalRef<'a> {
    env: *mut JNIEnv,
    raw: jobject,
    _marker: PhantomData<&'a JNIEnv>,
}

impl LocalRef<'_> {
    #[must_use]
    pub(super) const fn as_raw(&self) -> jobject {
        self.raw
    }

    #[must_use]
    pub(super) fn is_null(&self) -> bool {
        self.raw.is_null()
    }
}

impl Drop for LocalRef<'_> {
    fn drop(&mut self) {
        if !self.raw.is_null() {
            // SAFETY: `self.env` is valid for `'a` and `self.raw` is a live local reference.
            unsafe {
                let vtable = *self.env;
                if !vtable.is_null() {
                    ((*vtable).v1_1.DeleteLocalRef)(self.env, self.raw);
                }
            }
        }
    }
}

struct StringCharsGuard {
    env: *mut JNIEnv,
    jstr: jstring,
    chars: *const jchar,
}

impl Drop for StringCharsGuard {
    fn drop(&mut self) {
        // SAFETY: Matches `GetStringChars` on the same `jstr` and `chars` pointer.
        unsafe {
            let vtable = *self.env;
            if !vtable.is_null() {
                ((*vtable).v1_1.ReleaseStringChars)(self.env, self.jstr, self.chars);
            }
        }
    }
}

/// Non-null, process-lifetime handle to the Android `JavaVM`.
#[derive(Clone, Copy)]
pub(super) struct RawJavaVm {
    raw: *mut JavaVM,
}

// SAFETY: `JavaVM` is explicitly thread-safe per the JNI specification and lives for the process.
unsafe impl Send for RawJavaVm {}
// SAFETY: `JavaVM` is explicitly thread-safe per the JNI specification and lives for the process.
unsafe impl Sync for RawJavaVm {}

impl RawJavaVm {
    /// Wraps a non-null `JavaVM*` provided by `JNI_OnLoad`.
    #[must_use]
    pub(super) fn from_raw(raw: *mut JavaVM) -> Option<Self> {
        (!raw.is_null()).then_some(Self { raw })
    }

    /// Attaches the current thread if needed, runs `f`, and detaches on exit iff this call attached.
    pub(super) fn attach_current_thread<T>(
        self,
        f: impl FnOnce(&JniEnv<'_>) -> Result<T, JniError>,
    ) -> Result<T, JniError> {
        // SAFETY: `self.raw` is non-null and points to a valid `JavaVM` function table.
        let vtable = unsafe { *self.raw };
        if vtable.is_null() {
            return Err(JniError::NullVm);
        }
        let mut env_ptr: *mut c_void = ptr::null_mut();
        // SAFETY: `GetEnv` writes a `JNIEnv*` into `env_ptr` when the thread is attached.
        let status =
            unsafe { ((*vtable).v1_2.GetEnv)(self.raw, &raw mut env_ptr, JNI_VERSION_1_6) };
        let detach_guard = if status == JNI_OK {
            None
        } else if status == JNI_EDETACHED {
            // SAFETY: `AttachCurrentThread` attaches this OS thread and writes `JNIEnv*`.
            let rc = unsafe {
                ((*vtable).v1_1.AttachCurrentThread)(self.raw, &raw mut env_ptr, ptr::null_mut())
            };
            if rc != JNI_OK {
                return Err(JniError::AttachFailed(rc));
            }
            Some(DetachGuard { vm: self.raw })
        } else {
            return Err(JniError::AttachFailed(status));
        };
        let env = JniEnv::from_raw(env_ptr.cast::<JNIEnv>()).ok_or(JniError::NullVm)?;
        let out = f(&env);
        drop(detach_guard);
        out
    }
}

struct DetachGuard {
    vm: *mut JavaVM,
}

impl Drop for DetachGuard {
    fn drop(&mut self) {
        // SAFETY: `self.vm` was attached by this guard; detaching releases JVM thread state.
        unsafe {
            let vtable = *self.vm;
            if !vtable.is_null() {
                let rc = ((*vtable).v1_1.DetachCurrentThread)(self.vm);
                if rc != JNI_OK {
                    tracing::trace!(rc, "JNI DetachCurrentThread returned non-OK");
                }
            }
        }
    }
}

/// Owned JNI global reference that calls `DeleteGlobalRef` on drop.
pub(super) struct GlobalRef {
    vm: RawJavaVm,
    raw: jobject,
}

// SAFETY: JNI global references are valid across all attached threads until `DeleteGlobalRef`.
unsafe impl Send for GlobalRef {}
// SAFETY: JNI global references are valid across all attached threads until `DeleteGlobalRef`.
unsafe impl Sync for GlobalRef {}

impl GlobalRef {
    #[must_use]
    pub(super) const fn as_raw(&self) -> jobject {
        self.raw
    }
}

impl Drop for GlobalRef {
    fn drop(&mut self) {
        let raw = std::mem::replace(&mut self.raw, ptr::null_mut());
        if raw.is_null() {
            return;
        }
        if self
            .vm
            .attach_current_thread(|env| {
                // SAFETY: `raw` is a valid global reference created from `self.vm`.
                unsafe { ((*env.vtable()).v1_1.DeleteGlobalRef)(env.raw, raw) };
                Ok(())
            })
            .is_err()
        {
            tracing::trace!("failed to attach thread to delete JNI GlobalRef");
        }
    }
}

/// Thread-local JNI environment wrapper scoped to an active attachment or JNI callback.
pub(super) struct JniEnv<'a> {
    raw: *mut JNIEnv,
    _marker: PhantomData<&'a mut JNIEnv>,
}

impl<'a> JniEnv<'a> {
    /// Wraps a non-null `JNIEnv*` from an active JNI frame.
    #[must_use]
    pub(super) fn from_raw(raw: *mut JNIEnv) -> Option<Self> {
        if raw.is_null() {
            return None;
        }
        // SAFETY: Caller guarantees `raw` is a valid JNIEnv pointer for `'a`.
        let vtable = unsafe { *raw };
        (!vtable.is_null()).then_some(Self {
            raw,
            _marker: PhantomData,
        })
    }

    #[inline]
    fn vtable(&self) -> *const jni_sys::JNINativeInterface_ {
        // SAFETY: `self.raw` was validated non-null with a non-null vtable in `from_raw`.
        unsafe { *self.raw }
    }

    #[inline]
    fn wrap_local(&self, raw: jobject) -> LocalRef<'a> {
        LocalRef {
            env: self.raw,
            raw,
            _marker: PhantomData,
        }
    }

    fn finish_non_null_local(
        &self,
        raw: jobject,
        op: &'static str,
    ) -> Result<LocalRef<'a>, JniError> {
        let local = self.wrap_local(raw);
        self.check_exc()?;
        if local.is_null() {
            return Err(JniError::NullResult(op));
        }
        Ok(local)
    }

    fn require_non_null<T>(ptr: *mut T, op: &'static str) -> Result<(), JniError> {
        if ptr.is_null() {
            return Err(JniError::NullResult(op));
        }
        Ok(())
    }

    #[must_use]
    pub(super) fn exception_check(&self) -> bool {
        // SAFETY: `ExceptionCheck` is safe to call at any time on an attached `JNIEnv`.
        unsafe { ((*self.vtable()).v1_2.ExceptionCheck)(self.raw) }
    }

    #[must_use]
    pub(super) fn exception_occurred(&self) -> Option<LocalRef<'a>> {
        // SAFETY: `ExceptionOccurred` returns null or a local ref to the pending throwable.
        let raw = unsafe { ((*self.vtable()).v1_1.ExceptionOccurred)(self.raw) };
        (!raw.is_null()).then(|| self.wrap_local(raw))
    }

    pub(super) fn exception_clear(&self) {
        // SAFETY: `ExceptionClear` is safe even when no exception is pending.
        unsafe { ((*self.vtable()).v1_1.ExceptionClear)(self.raw) };
    }

    fn check_exc(&self) -> Result<(), JniError> {
        if self.exception_check() {
            Err(JniError::JavaException)
        } else {
            Ok(())
        }
    }

    pub(super) fn get_method_id(
        &self,
        obj: jobject,
        name: &CStr,
        sig: &CStr,
    ) -> Result<jmethodID, JniError> {
        let cls = self.get_object_class(obj)?;
        // SAFETY: `cls` is `obj`'s runtime class; `name`/`sig` are NUL-terminated descriptors.
        let mid = unsafe {
            ((*self.vtable()).v1_1.GetMethodID)(self.raw, cls.as_raw(), name.as_ptr(), sig.as_ptr())
        };
        self.check_exc()?;
        Self::require_non_null(mid, "get_method_id")?;
        Ok(mid)
    }

    pub(super) fn find_class(&self, name: &CStr) -> Result<LocalRef<'a>, JniError> {
        // SAFETY: `name` is a NUL-terminated UTF-8/MUTF-8 class descriptor.
        let cls = unsafe { ((*self.vtable()).v1_1.FindClass)(self.raw, name.as_ptr()) };
        self.finish_non_null_local(cls, "find_class")
    }

    pub(super) fn new_global_ref(
        &self,
        vm: RawJavaVm,
        obj: jobject,
    ) -> Result<GlobalRef, JniError> {
        Self::require_non_null(obj, "new_global_ref")?;
        // SAFETY: `obj` is a valid JNI reference; `NewGlobalRef` promotes it to a global ref.
        let gref = unsafe { ((*self.vtable()).v1_1.NewGlobalRef)(self.raw, obj) };
        self.check_exc()?;
        Self::require_non_null(gref, "new_global_ref")?;
        Ok(GlobalRef { vm, raw: gref })
    }

    pub(super) fn get_object_class(&self, obj: jobject) -> Result<LocalRef<'a>, JniError> {
        Self::require_non_null(obj, "get_object_class")?;
        // SAFETY: `obj` is a non-null Java object reference.
        let cls = unsafe { ((*self.vtable()).v1_1.GetObjectClass)(self.raw, obj) };
        self.finish_non_null_local(cls, "get_object_class")
    }

    pub(super) fn is_instance_of(&self, obj: jobject, class_name: &CStr) -> Result<bool, JniError> {
        if obj.is_null() {
            return Ok(false);
        }
        let cls = self.find_class(class_name)?;
        // SAFETY: `obj` and `cls` are valid JNI references.
        let res = unsafe { ((*self.vtable()).v1_1.IsInstanceOf)(self.raw, obj, cls.as_raw()) };
        self.check_exc()?;
        Ok(res)
    }

    pub(super) fn call_static_object_method(
        &self,
        cls: jclass,
        name: &CStr,
        sig: &CStr,
        args: &[jvalue],
    ) -> Result<LocalRef<'a>, JniError> {
        if cls.is_null() {
            return Err(JniError::NullResult("call_static_object_method"));
        }
        // SAFETY: `cls` is a valid class ref; `name`/`sig` are NUL-terminated descriptors.
        let mid = unsafe {
            ((*self.vtable()).v1_1.GetStaticMethodID)(self.raw, cls, name.as_ptr(), sig.as_ptr())
        };
        self.check_exc()?;
        if mid.is_null() {
            return Err(JniError::NullResult("get_static_method_id"));
        }
        // SAFETY: `args` matches `sig` as verified by the caller.
        let obj = unsafe {
            ((*self.vtable()).v1_1.CallStaticObjectMethodA)(self.raw, cls, mid, args.as_ptr())
        };
        let local = self.wrap_local(obj);
        self.check_exc()?;
        Ok(local)
    }

    pub(super) fn call_object_method_id(
        &self,
        obj: jobject,
        mid: jmethodID,
        args: &[jvalue],
    ) -> Result<LocalRef<'a>, JniError> {
        Self::require_non_null(obj, "call_object_method_id")?;
        Self::require_non_null(mid, "call_object_method_id")?;
        // SAFETY: `mid` was resolved from `obj`'s class and `args` matches its signature.
        let ret =
            unsafe { ((*self.vtable()).v1_1.CallObjectMethodA)(self.raw, obj, mid, args.as_ptr()) };
        let local = self.wrap_local(ret);
        self.check_exc()?;
        Ok(local)
    }

    pub(super) fn call_void_method_id(
        &self,
        obj: jobject,
        mid: jmethodID,
        args: &[jvalue],
    ) -> Result<(), JniError> {
        Self::require_non_null(obj, "call_void_method_id")?;
        Self::require_non_null(mid, "call_void_method_id")?;
        // SAFETY: `mid` was resolved from `obj`'s class and `args` matches its signature.
        unsafe { ((*self.vtable()).v1_1.CallVoidMethodA)(self.raw, obj, mid, args.as_ptr()) };
        self.check_exc()
    }

    pub(super) fn call_object_method(
        &self,
        obj: jobject,
        name: &CStr,
        sig: &CStr,
        args: &[jvalue],
    ) -> Result<LocalRef<'a>, JniError> {
        let mid = self.get_method_id(obj, name, sig)?;
        self.call_object_method_id(obj, mid, args)
    }

    pub(super) fn call_int_method(
        &self,
        obj: jobject,
        name: &CStr,
        sig: &CStr,
        args: &[jvalue],
    ) -> Result<i32, JniError> {
        let mid = self.get_method_id(obj, name, sig)?;
        // SAFETY: `args` matches `sig` as verified by the caller.
        let ret =
            unsafe { ((*self.vtable()).v1_1.CallIntMethodA)(self.raw, obj, mid, args.as_ptr()) };
        self.check_exc()?;
        Ok(ret)
    }

    pub(super) fn call_void_method(
        &self,
        obj: jobject,
        name: &CStr,
        sig: &CStr,
        args: &[jvalue],
    ) -> Result<(), JniError> {
        let mid = self.get_method_id(obj, name, sig)?;
        self.call_void_method_id(obj, mid, args)
    }

    pub(super) fn new_string(&self, s: &str) -> Result<LocalRef<'a>, JniError> {
        let utf16: Vec<u16> = s.encode_utf16().collect();
        let len = jsize::try_from(utf16.len()).map_err(|_| JniError::LengthOverflow)?;
        // SAFETY: `utf16.as_ptr()` is valid for `len` `jchar` (`u16`) elements.
        let jstr = unsafe { ((*self.vtable()).v1_1.NewString)(self.raw, utf16.as_ptr(), len) };
        self.finish_non_null_local(jstr, "new_string")
    }

    pub(super) fn jstring_to_string(&self, jstr: jstring) -> Result<String, JniError> {
        Self::require_non_null(jstr, "jstring_to_string")?;
        // SAFETY: `jstr` is a non-null `jstring`.
        let len = unsafe { ((*self.vtable()).v1_1.GetStringLength)(self.raw, jstr) };
        self.check_exc()?;
        let len_usize = checked_jni_len(len, MAX_JNI_STRING_UNITS)?;
        if len_usize == 0 {
            return Ok(String::new());
        }
        // SAFETY: `GetStringChars` returns a pointer to `len_usize` UTF-16 code units.
        let chars =
            unsafe { ((*self.vtable()).v1_1.GetStringChars)(self.raw, jstr, ptr::null_mut()) };
        if chars.is_null() {
            self.check_exc()?;
            return Err(JniError::NullResult("get_string_chars"));
        }
        let guard = StringCharsGuard {
            env: self.raw,
            jstr,
            chars,
        };
        // SAFETY: `guard.chars` is valid for `len_usize` `u16` elements until `guard` drops.
        let out =
            unsafe { String::from_utf16_lossy(std::slice::from_raw_parts(guard.chars, len_usize)) };
        drop(guard);
        self.check_exc()?;
        Ok(out)
    }

    pub(super) fn byte_array_from_slice(&self, data: &[u8]) -> Result<LocalRef<'a>, JniError> {
        let len = jsize::try_from(data.len()).map_err(|_| JniError::LengthOverflow)?;
        // SAFETY: `NewByteArray` allocates a Java `byte[len]`.
        let arr = unsafe { ((*self.vtable()).v1_1.NewByteArray)(self.raw, len) };
        let local = self.finish_non_null_local(arr, "new_byte_array")?;
        if len > 0 {
            // SAFETY: `data` has `len` bytes; `jbyte` (`i8`) has identical layout to `u8`.
            unsafe {
                ((*self.vtable()).v1_1.SetByteArrayRegion)(
                    self.raw,
                    local.as_raw(),
                    0,
                    len,
                    data.as_ptr().cast::<jbyte>(),
                );
            }
            self.check_exc()?;
        }
        Ok(local)
    }

    pub(super) fn byte_array_to_vec(&self, arr: jbyteArray) -> Result<Vec<u8>, JniError> {
        let len = self.get_array_length(arr)?;
        let len_usize = checked_jni_len(len, MAX_JNI_BYTE_ARRAY_LEN)?;
        let mut buf = vec![0_u8; len_usize];
        if len > 0 {
            // SAFETY: `buf` has `len` bytes; `GetByteArrayRegion` writes `len` `jbyte`s into `buf`.
            unsafe {
                ((*self.vtable()).v1_1.GetByteArrayRegion)(
                    self.raw,
                    arr,
                    0,
                    len,
                    buf.as_mut_ptr().cast::<jbyte>(),
                );
            }
            self.check_exc()?;
        }
        Ok(buf)
    }

    pub(super) fn new_object_array(
        &self,
        len: i32,
        cls: jclass,
        init: jobject,
    ) -> Result<LocalRef<'a>, JniError> {
        let len = checked_non_negative_i32(len)?;
        Self::require_non_null(cls, "new_object_array")?;
        // SAFETY: `cls` is a valid class reference and `init` is null or an instance of `cls`.
        let arr = unsafe { ((*self.vtable()).v1_1.NewObjectArray)(self.raw, len, cls, init) };
        self.finish_non_null_local(arr, "new_object_array")
    }

    pub(super) fn set_object_array_element(
        &self,
        arr: jobjectArray,
        idx: i32,
        val: jobject,
    ) -> Result<(), JniError> {
        Self::require_non_null(arr, "set_object_array_element")?;
        let idx = checked_non_negative_i32(idx)?;
        // SAFETY: `arr` is a valid object array and `val` is a compatible object reference.
        unsafe { ((*self.vtable()).v1_1.SetObjectArrayElement)(self.raw, arr, idx, val) };
        self.check_exc()
    }

    pub(super) fn get_array_length(&self, arr: jarray) -> Result<i32, JniError> {
        Self::require_non_null(arr, "get_array_length")?;
        // SAFETY: `arr` is a non-null Java array reference.
        let len = unsafe { ((*self.vtable()).v1_1.GetArrayLength)(self.raw, arr) };
        self.check_exc()?;
        Ok(len)
    }

    pub(super) fn get_object_array_element(
        &self,
        arr: jobjectArray,
        idx: i32,
    ) -> Result<LocalRef<'a>, JniError> {
        Self::require_non_null(arr, "get_object_array_element")?;
        let idx = checked_non_negative_i32(idx)?;
        // SAFETY: `arr` is a valid object array and `idx` is checked by ART.
        let elem = unsafe { ((*self.vtable()).v1_1.GetObjectArrayElement)(self.raw, arr, idx) };
        let local = self.wrap_local(elem);
        self.check_exc()?;
        Ok(local)
    }
}

#[cfg(test)]
#[path = "jni_raw_tests.rs"]
mod tests;
