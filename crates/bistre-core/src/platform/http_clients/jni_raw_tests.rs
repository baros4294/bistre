//! Host unit tests for `jni_raw` using a synthetic `JNINativeInterface_` / `JNIInvokeInterface_` vtable.

use std::ffi::{c_char, c_void};
use std::ptr;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

use jni_sys::{
    JNI_EDETACHED, JNI_OK, JNIEnv, JNIInvokeInterface_, JNINativeInterface_, JavaVM, jarray,
    jboolean, jbyte, jbyteArray, jchar, jclass, jint, jmethodID, jobject, jobjectArray, jsize,
    jstring, jthrowable, jvalue,
};

use super::{JniEnv, JniError, RawJavaVm, jval_int, jval_obj};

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

unsafe extern "system" fn fake_exception_occurred(_env: *mut JNIEnv) -> jthrowable {
    if STATE.pending_exc.load(Ordering::SeqCst) {
        ptr::dangling_mut()
    } else {
        ptr::null_mut()
    }
}

unsafe extern "system" fn fake_find_class(_env: *mut JNIEnv, _name: *const c_char) -> jclass {
    ptr::dangling_mut()
}

unsafe extern "system" fn fake_get_object_class(_env: *mut JNIEnv, _obj: jobject) -> jclass {
    ptr::dangling_mut()
}

unsafe extern "system" fn fake_is_instance_of(
    _env: *mut JNIEnv,
    _obj: jobject,
    _cls: jclass,
) -> jboolean {
    true
}

unsafe extern "system" fn fake_get_method_id(
    _env: *mut JNIEnv,
    _cls: jclass,
    _name: *const c_char,
    _sig: *const c_char,
) -> jmethodID {
    ptr::dangling_mut()
}

unsafe extern "system" fn fake_call_static_object_method_a(
    _env: *mut JNIEnv,
    _cls: jclass,
    _mid: jmethodID,
    _args: *const jvalue,
) -> jobject {
    ptr::dangling_mut()
}

unsafe extern "system" fn fake_call_object_method_a(
    _env: *mut JNIEnv,
    _obj: jobject,
    _mid: jmethodID,
    _args: *const jvalue,
) -> jobject {
    ptr::dangling_mut()
}

unsafe extern "system" fn fake_call_int_method_a(
    _env: *mut JNIEnv,
    _obj: jobject,
    _mid: jmethodID,
    args: *const jvalue,
) -> jint {
    // SAFETY: `args` points to at least one `jvalue` constructed by `jval_int` in the test.
    unsafe { (*args).i }
}

unsafe extern "system" fn fake_call_void_method_a(
    _env: *mut JNIEnv,
    _obj: jobject,
    _mid: jmethodID,
    _args: *const jvalue,
) {
}

unsafe extern "system" fn fake_new_object_array(
    _env: *mut JNIEnv,
    len: jsize,
    _cls: jclass,
    init: jobject,
) -> jobjectArray {
    let n = usize::try_from(len).unwrap_or(0);
    Box::into_raw(Box::new(vec![init; n])).cast()
}

unsafe extern "system" fn fake_set_object_array_element(
    _env: *mut JNIEnv,
    arr: jobjectArray,
    idx: jsize,
    val: jobject,
) {
    let i = usize::try_from(idx).unwrap_or(0);
    // SAFETY: `arr` was created by `fake_new_object_array`.
    let dst = unsafe { &mut *(arr.cast::<Vec<jobject>>()) };
    if let Some(slot) = dst.get_mut(i) {
        *slot = val;
    }
}

unsafe extern "system" fn fake_get_object_array_element(
    _env: *mut JNIEnv,
    arr: jobjectArray,
    idx: jsize,
) -> jobject {
    let i = usize::try_from(idx).unwrap_or(0);
    // SAFETY: `arr` was created by `fake_new_object_array`.
    let src = unsafe { &*(arr.cast::<Vec<jobject>>()) };
    src.get(i).copied().unwrap_or(ptr::null_mut())
}

fn with_fake_vm(f: impl FnOnce(RawJavaVm)) {
    let _guard = bistre_protocol::lock_or_recover(&TEST_LOCK, "jni_raw_tests::TEST_LOCK");
    reset_state();
    // SAFETY: Zero-initialized JNI tables have only the tested slots populated before use.
    let mut env_table: JNINativeInterface_ = unsafe { std::mem::zeroed() };
    env_table.v1_2.ExceptionCheck = fake_exception_check;
    env_table.v1_1.ExceptionOccurred = fake_exception_occurred;
    env_table.v1_1.ExceptionClear = fake_exception_clear;
    env_table.v1_1.DeleteLocalRef = fake_delete_local;
    env_table.v1_1.DeleteGlobalRef = fake_delete_global;
    env_table.v1_1.NewGlobalRef = fake_new_global;
    env_table.v1_1.FindClass = fake_find_class;
    env_table.v1_1.GetObjectClass = fake_get_object_class;
    env_table.v1_1.IsInstanceOf = fake_is_instance_of;
    env_table.v1_1.GetMethodID = fake_get_method_id;
    env_table.v1_1.GetStaticMethodID = fake_get_method_id;
    env_table.v1_1.CallStaticObjectMethodA = fake_call_static_object_method_a;
    env_table.v1_1.CallObjectMethodA = fake_call_object_method_a;
    env_table.v1_1.CallIntMethodA = fake_call_int_method_a;
    env_table.v1_1.CallVoidMethodA = fake_call_void_method_a;
    env_table.v1_1.NewString = fake_new_string;
    env_table.v1_1.GetStringLength = fake_get_string_len;
    env_table.v1_1.GetStringChars = fake_get_string_chars;
    env_table.v1_1.ReleaseStringChars = fake_release_string_chars;
    env_table.v1_1.NewByteArray = fake_new_byte_array;
    env_table.v1_1.SetByteArrayRegion = fake_set_byte_array_region;
    env_table.v1_1.GetArrayLength = fake_get_array_length;
    env_table.v1_1.GetByteArrayRegion = fake_get_byte_array_region;
    env_table.v1_1.NewObjectArray = fake_new_object_array;
    env_table.v1_1.SetObjectArrayElement = fake_set_object_array_element;
    env_table.v1_1.GetObjectArrayElement = fake_get_object_array_element;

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

#[test]
fn method_dispatch_and_object_array_roundtrip() {
    with_fake_vm(|vm| {
        let res = vm.attach_current_thread(|env| {
            let cls = env.find_class(c"java/lang/Object")?;
            let gref = env.new_global_ref(vm, cls.as_raw())?;
            assert_eq!(gref.as_raw(), cls.as_raw());
            assert!(env.is_instance_of(gref.as_raw(), c"java/lang/Object")?);

            let obj = env.call_static_object_method(
                gref.as_raw(),
                c"open",
                c"(I)Ljava/lang/Object;",
                &[jval_int(42)],
            )?;
            let sub = env.call_object_method(
                obj.as_raw(),
                c"child",
                c"(Ljava/lang/Object;)Ljava/lang/Object;",
                &[jval_obj(gref.as_raw())],
            )?;
            let code = env.call_int_method(sub.as_raw(), c"code", c"(I)I", &[jval_int(200)])?;
            env.call_void_method(sub.as_raw(), c"close", c"()V", &[])?;

            let arr = env.new_object_array(1, cls.as_raw(), ptr::null_mut())?;
            env.set_object_array_element(arr.as_raw(), 0, sub.as_raw())?;
            let elem = env.get_object_array_element(arr.as_raw(), 0)?;
            assert_eq!(elem.as_raw(), sub.as_raw());
            // SAFETY: `arr` was allocated by `fake_new_object_array`.
            drop(unsafe { Box::from_raw(arr.as_raw().cast::<Vec<jobject>>()) });

            assert!(env.exception_occurred().is_none());
            STATE.pending_exc.store(true, Ordering::SeqCst);
            assert!(env.exception_occurred().is_some());
            env.exception_clear();

            Ok(code)
        });
        assert_eq!(res, Ok(200));
    });
}

#[test]
fn null_pointers_and_negative_indices_fail_closed() {
    with_fake_vm(|vm| {
        let res = vm.attach_current_thread(|env| {
            assert_eq!(
                env.new_global_ref(vm, ptr::null_mut()).err(),
                Some(JniError::NullResult("new_global_ref"))
            );
            assert_eq!(
                env.get_object_class(ptr::null_mut()).err(),
                Some(JniError::NullResult("get_object_class"))
            );
            assert_eq!(
                env.is_instance_of(ptr::null_mut(), c"java/lang/Object"),
                Ok(false)
            );
            assert_eq!(
                env.call_static_object_method(ptr::null_mut(), c"m", c"()V", &[])
                    .err(),
                Some(JniError::NullResult("call_static_object_method"))
            );
            assert_eq!(
                env.new_object_array(-1, ptr::dangling_mut(), ptr::null_mut())
                    .err(),
                Some(JniError::LengthOverflow)
            );
            assert_eq!(
                env.new_object_array(1, ptr::null_mut(), ptr::null_mut())
                    .err(),
                Some(JniError::NullResult("new_object_array"))
            );
            assert_eq!(
                env.set_object_array_element(ptr::null_mut(), 0, ptr::null_mut())
                    .err(),
                Some(JniError::NullResult("set_object_array_element"))
            );
            assert_eq!(
                env.set_object_array_element(ptr::dangling_mut(), -1, ptr::null_mut())
                    .err(),
                Some(JniError::LengthOverflow)
            );
            assert_eq!(
                env.get_object_array_element(ptr::null_mut(), 0).err(),
                Some(JniError::NullResult("get_object_array_element"))
            );
            assert_eq!(
                env.get_object_array_element(ptr::dangling_mut(), -1).err(),
                Some(JniError::LengthOverflow)
            );
            Ok(())
        });
        assert_eq!(res, Ok(()));
    });
}

#[test]
fn checked_jni_len_rejects_negative_and_oversized_counts() {
    use super::super::jni_raw_types::{
        MAX_JNI_BYTE_ARRAY_LEN, MAX_JNI_STRING_UNITS, checked_jni_len,
    };

    assert_eq!(checked_jni_len(0, MAX_JNI_STRING_UNITS), Ok(0));
    assert_eq!(
        checked_jni_len(-1, MAX_JNI_STRING_UNITS),
        Err(JniError::LengthOverflow)
    );
    assert_eq!(
        checked_jni_len(i32::MAX, MAX_JNI_STRING_UNITS),
        Err(JniError::LengthOverflow)
    );
    assert_eq!(
        checked_jni_len(i32::MAX, MAX_JNI_BYTE_ARRAY_LEN),
        Err(JniError::LengthOverflow)
    );
}
