//! Host unit tests for `jni_raw` using a synthetic `JNINativeInterface_` / `JNIInvokeInterface_` vtable.

use std::ffi::c_void;
use std::ptr;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

use jni_sys::{
    JNI_EDETACHED, JNI_OK, JNIEnv, JNIInvokeInterface_, JNINativeInterface_, JavaVM, jarray,
    jboolean, jbyte, jbyteArray, jchar, jint, jobject, jsize, jstring,
};

use super::{JniEnv, JniError, RawJavaVm};

struct FakeJniState {
    attached: AtomicBool,
    attach_count: AtomicUsize,
    detach_count: AtomicUsize,
    delete_local_count: AtomicUsize,
    delete_global_count: AtomicUsize,
    pending_exc: AtomicBool,
    release_chars_count: AtomicUsize,
}

static STATE: FakeJniState = FakeJniState {
    attached: AtomicBool::new(false),
    attach_count: AtomicUsize::new(0),
    detach_count: AtomicUsize::new(0),
    delete_local_count: AtomicUsize::new(0),
    delete_global_count: AtomicUsize::new(0),
    pending_exc: AtomicBool::new(false),
    release_chars_count: AtomicUsize::new(0),
};

static TEST_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

fn reset_state() {
    STATE.attached.store(false, Ordering::SeqCst);
    STATE.attach_count.store(0, Ordering::SeqCst);
    STATE.detach_count.store(0, Ordering::SeqCst);
    STATE.delete_local_count.store(0, Ordering::SeqCst);
    STATE.delete_global_count.store(0, Ordering::SeqCst);
    STATE.pending_exc.store(false, Ordering::SeqCst);
    STATE.release_chars_count.store(0, Ordering::SeqCst);
}

static mut FAKE_ENV_PTR: *mut JNIEnv = ptr::null_mut();

unsafe extern "system" fn fake_get_env(
    _vm: *mut JavaVM,
    penv: *mut *mut c_void,
    _version: jint,
) -> jint {
    if STATE.attached.load(Ordering::SeqCst) {
        // SAFETY: `penv` is a valid out-pointer from `RawJavaVm::attach_current_thread`.
        unsafe { *penv = FAKE_ENV_PTR.cast::<c_void>() };
        JNI_OK
    } else {
        JNI_EDETACHED
    }
}

unsafe extern "system" fn fake_attach(
    _vm: *mut JavaVM,
    penv: *mut *mut c_void,
    _args: *mut c_void,
) -> jint {
    STATE.attached.store(true, Ordering::SeqCst);
    STATE.attach_count.fetch_add(1, Ordering::SeqCst);
    // SAFETY: `penv` is a valid out-pointer from `RawJavaVm::attach_current_thread`.
    unsafe { *penv = FAKE_ENV_PTR.cast::<c_void>() };
    JNI_OK
}

unsafe extern "system" fn fake_detach(_vm: *mut JavaVM) -> jint {
    STATE.attached.store(false, Ordering::SeqCst);
    STATE.detach_count.fetch_add(1, Ordering::SeqCst);
    JNI_OK
}

unsafe extern "system" fn fake_exception_check(_env: *mut JNIEnv) -> jboolean {
    STATE.pending_exc.load(Ordering::SeqCst)
}

unsafe extern "system" fn fake_exception_clear(_env: *mut JNIEnv) {
    STATE.pending_exc.store(false, Ordering::SeqCst);
}

unsafe extern "system" fn fake_delete_local(_env: *mut JNIEnv, _obj: jobject) {
    STATE.delete_local_count.fetch_add(1, Ordering::SeqCst);
}

unsafe extern "system" fn fake_delete_global(_env: *mut JNIEnv, _obj: jobject) {
    STATE.delete_global_count.fetch_add(1, Ordering::SeqCst);
}

unsafe extern "system" fn fake_new_global(_env: *mut JNIEnv, obj: jobject) -> jobject {
    obj
}

unsafe extern "system" fn fake_new_string(
    _env: *mut JNIEnv,
    chars: *const jchar,
    len: jsize,
) -> jstring {
    let n = usize::try_from(len).unwrap_or(0);
    // SAFETY: `chars` points to `n` UTF-16 code units provided by `JniEnv::new_string`.
    let vec = unsafe { std::slice::from_raw_parts(chars, n) }.to_vec();
    Box::into_raw(Box::new(vec)).cast()
}

unsafe extern "system" fn fake_get_string_len(_env: *mut JNIEnv, s: jstring) -> jsize {
    // SAFETY: `s` was created by `fake_new_string`.
    let vec = unsafe { &*(s.cast::<Vec<u16>>()) };
    jsize::try_from(vec.len()).unwrap_or(0)
}

unsafe extern "system" fn fake_get_string_chars(
    _env: *mut JNIEnv,
    s: jstring,
    _is_copy: *mut jboolean,
) -> *const jchar {
    // SAFETY: `s` was created by `fake_new_string`.
    let vec = unsafe { &*(s.cast::<Vec<u16>>()) };
    vec.as_ptr()
}

unsafe extern "system" fn fake_release_string_chars(
    _env: *mut JNIEnv,
    _s: jstring,
    _chars: *const jchar,
) {
    STATE.release_chars_count.fetch_add(1, Ordering::SeqCst);
}

unsafe extern "system" fn fake_new_byte_array(_env: *mut JNIEnv, len: jsize) -> jbyteArray {
    let n = usize::try_from(len).unwrap_or(0);
    Box::into_raw(Box::new(vec![0_u8; n])).cast()
}

unsafe extern "system" fn fake_set_byte_array_region(
    _env: *mut JNIEnv,
    arr: jbyteArray,
    start: jsize,
    len: jsize,
    buf: *const jbyte,
) {
    let s = usize::try_from(start).unwrap_or(0);
    let n = usize::try_from(len).unwrap_or(0);
    // SAFETY: `arr` was created by `fake_new_byte_array`; `buf` has `n` bytes.
    let dst = unsafe { &mut *(arr.cast::<Vec<u8>>()) };
    // SAFETY: `buf` is valid for `n` bytes.
    let src = unsafe { std::slice::from_raw_parts(buf.cast::<u8>(), n) };
    if let Some(slice) = dst.get_mut(s..s + n) {
        slice.copy_from_slice(src);
    }
}

unsafe extern "system" fn fake_get_array_length(_env: *mut JNIEnv, arr: jarray) -> jsize {
    // SAFETY: `arr` was created by `fake_new_byte_array`.
    let vec = unsafe { &*(arr.cast::<Vec<u8>>()) };
    jsize::try_from(vec.len()).unwrap_or(0)
}

unsafe extern "system" fn fake_get_byte_array_region(
    _env: *mut JNIEnv,
    arr: jbyteArray,
    start: jsize,
    len: jsize,
    buf: *mut jbyte,
) {
    let s = usize::try_from(start).unwrap_or(0);
    let n = usize::try_from(len).unwrap_or(0);
    // SAFETY: `arr` was created by `fake_new_byte_array`.
    let src = unsafe { &*(arr.cast::<Vec<u8>>()) };
    // SAFETY: `buf` is valid for `n` bytes.
    let dst = unsafe { std::slice::from_raw_parts_mut(buf.cast::<u8>(), n) };
    if let Some(slice) = src.get(s..s + n) {
        dst.copy_from_slice(slice);
    }
}

fn with_fake_vm(f: impl FnOnce(RawJavaVm)) {
    let _guard = bistre_protocol::lock_or_recover(&TEST_LOCK, "jni_raw_tests::TEST_LOCK");
    reset_state();
    // SAFETY: Zero-initialized JNI tables have only the tested slots populated before use.
    let mut env_table: JNINativeInterface_ = unsafe { std::mem::zeroed() };
    env_table.v1_2.ExceptionCheck = fake_exception_check;
    env_table.v1_1.ExceptionClear = fake_exception_clear;
    env_table.v1_1.DeleteLocalRef = fake_delete_local;
    env_table.v1_1.DeleteGlobalRef = fake_delete_global;
    env_table.v1_1.NewGlobalRef = fake_new_global;
    env_table.v1_1.NewString = fake_new_string;
    env_table.v1_1.GetStringLength = fake_get_string_len;
    env_table.v1_1.GetStringChars = fake_get_string_chars;
    env_table.v1_1.ReleaseStringChars = fake_release_string_chars;
    env_table.v1_1.NewByteArray = fake_new_byte_array;
    env_table.v1_1.SetByteArrayRegion = fake_set_byte_array_region;
    env_table.v1_1.GetArrayLength = fake_get_array_length;
    env_table.v1_1.GetByteArrayRegion = fake_get_byte_array_region;

    let mut env_obj: JNIEnv = &raw const env_table;
    // SAFETY: Serialized by `TEST_LOCK`; valid for the duration of `f`.
    unsafe { FAKE_ENV_PTR = &raw mut env_obj };

    // SAFETY: Zero-initialized invoke table with GetEnv/Attach/Detach populated.
    let mut vm_table: JNIInvokeInterface_ = unsafe { std::mem::zeroed() };
    vm_table.v1_2.GetEnv = fake_get_env;
    vm_table.v1_1.AttachCurrentThread = fake_attach;
    vm_table.v1_1.DetachCurrentThread = fake_detach;
    let mut vm_obj: JavaVM = &raw const vm_table;
    if let Some(vm) = RawJavaVm::from_raw(&raw mut vm_obj) {
        f(vm);
    }
    // SAFETY: Clear static pointer before releasing `TEST_LOCK`.
    unsafe { FAKE_ENV_PTR = ptr::null_mut() };
}

#[test]
fn attach_detach_and_raii_refs_roundtrip() {
    assert!(RawJavaVm::from_raw(ptr::null_mut()).is_none());
    assert!(JniEnv::from_raw(ptr::null_mut()).is_none());

    with_fake_vm(|vm| {
        let roundtrip = vm.attach_current_thread(|env| {
            let jstr = env.new_string("hello 🌍 bistre")?;
            let decoded = env.jstring_to_string(jstr.as_raw())?;
            // Free the synthetic Vec<u16> backing `jstr` before `LocalRef::drop`.
            // SAFETY: `jstr` was allocated by `fake_new_string`.
            drop(unsafe { Box::from_raw(jstr.as_raw().cast::<Vec<u16>>()) });

            let jbytes = env.byte_array_from_slice(b"abc\x00\xff")?;
            let out_bytes = env.byte_array_to_vec(jbytes.as_raw())?;
            // SAFETY: `jbytes` was allocated by `fake_new_byte_array`.
            drop(unsafe { Box::from_raw(jbytes.as_raw().cast::<Vec<u8>>()) });

            let gref = env.new_global_ref(vm, ptr::dangling_mut())?;
            drop(gref);

            Ok((decoded, out_bytes))
        });

        assert_eq!(
            roundtrip,
            Ok(("hello 🌍 bistre".to_owned(), b"abc\x00\xff".to_vec()))
        );
        assert_eq!(STATE.attach_count.load(Ordering::SeqCst), 1);
        assert_eq!(STATE.detach_count.load(Ordering::SeqCst), 1);
        assert_eq!(STATE.delete_local_count.load(Ordering::SeqCst), 2);
        assert_eq!(STATE.delete_global_count.load(Ordering::SeqCst), 1);
        assert_eq!(STATE.release_chars_count.load(Ordering::SeqCst), 1);

        // Pending Java exception surfaces as `JniError::JavaException` and clears cleanly.
        STATE.pending_exc.store(true, Ordering::SeqCst);
        let exc_res = vm.attach_current_thread(|env| {
            assert!(env.exception_check());
            let err = env.byte_array_from_slice(b"x").err();
            env.exception_clear();
            assert!(!env.exception_check());
            Ok(err)
        });
        assert_eq!(exc_res, Ok(Some(JniError::JavaException)));
    });
}
