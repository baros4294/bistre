//! Android JNI bridge lifecycle, lazy `AndroidHttpBridge` class resolution, and exception mapping.

use std::sync::OnceLock;

use jni_sys::{JNIEnv, JavaVM, jobject, jstring};

use super::client::HttpError;
use super::jni_raw::{GlobalRef, JniEnv, JniError, LocalRef, RawJavaVm, jval_obj};

const MAX_EXCEPTION_CAUSE_DEPTH: usize = 8;

pub(super) struct AndroidJniBridge {
    pub(super) vm: RawJavaVm,
    pub(super) bridge_class: GlobalRef,
}

static ANDROID_JVM: OnceLock<RawJavaVm> = OnceLock::new();
static ANDROID_CLASS_LOADER: OnceLock<GlobalRef> = OnceLock::new();
static ANDROID_BRIDGE: OnceLock<AndroidJniBridge> = OnceLock::new();

/// Captures only the Android `JavaVM` during `JNI_OnLoad`; `AndroidHttpBridge` is resolved
/// lazily on the first HTTP request.
#[must_use]
pub fn register_android_jvm(vm_ptr: *mut JavaVM) -> bool {
    let Some(vm) = RawJavaVm::from_raw(vm_ptr) else {
        return false;
    };
    if ANDROID_JVM.set(vm).is_err() {
        tracing::debug!("Android JavaVM already registered");
    }
    true
}

/// Caches the application `ClassLoader` so Rust worker threads can lazily resolve app classes.
#[must_use]
pub fn register_android_class_loader(env_ptr: *mut JNIEnv, class_loader: jobject) -> bool {
    let (Some(&vm), Some(env)) = (ANDROID_JVM.get(), JniEnv::from_raw(env_ptr)) else {
        return false;
    };
    if class_loader.is_null() {
        return false;
    }
    match env.new_global_ref(vm, class_loader) {
        Ok(global_ref) => {
            if ANDROID_CLASS_LOADER.set(global_ref).is_err() {
                tracing::debug!("Android ClassLoader already registered");
            }
            true
        }
        Err(err) => {
            clear_pending_exception(&env);
            tracing::warn!(%err, "failed to pin Android ClassLoader global ref");
            false
        }
    }
}

/// Converts a JNI `jstring` from an active native callback into a Rust `String`, clearing any exception.
#[must_use]
pub fn android_jstring_to_string(env_ptr: *mut JNIEnv, raw: jstring) -> Option<String> {
    let env = JniEnv::from_raw(env_ptr)?;
    if let Ok(s) = env.jstring_to_string(raw) {
        Some(s)
    } else {
        clear_pending_exception(&env);
        None
    }
}

pub(super) fn android_bridge() -> Result<&'static AndroidJniBridge, HttpError> {
    if let Some(bridge) = ANDROID_BRIDGE.get() {
        return Ok(bridge);
    }
    let vm = *ANDROID_JVM
        .get()
        .ok_or_else(|| HttpError::msg("android_jni_bridge_not_initialized"))?;
    let bridge = resolve_android_bridge(vm)?;
    if ANDROID_BRIDGE.set(bridge).is_err() {
        tracing::debug!("Android JNI HTTP bridge resolved concurrently");
    }
    ANDROID_BRIDGE
        .get()
        .ok_or_else(|| HttpError::msg("android_jni_bridge_not_initialized"))
}

fn resolve_android_bridge(vm: RawJavaVm) -> Result<AndroidJniBridge, HttpError> {
    let mut resolved: Result<GlobalRef, HttpError> =
        Err(HttpError::msg("android_jni_bridge_lookup_failed"));
    let attach_res = vm.attach_current_thread(|env| {
        let cls = find_bridge_class(env).map_err(|err| map_jni_error(env, err));
        resolved = cls.and_then(|local| {
            env.new_global_ref(vm, local.as_raw())
                .map_err(|err| map_jni_error(env, err))
        });
        Ok(())
    });
    if let Err(err) = attach_res {
        return Err(HttpError::msg(format!("android_jni_attach:{err}")));
    }
    Ok(AndroidJniBridge {
        vm,
        bridge_class: resolved?,
    })
}

fn find_bridge_class<'local>(env: &JniEnv<'local>) -> Result<LocalRef<'local>, JniError> {
    if let Some(loader) = ANDROID_CLASS_LOADER.get() {
        return load_class_with_loader(env, loader.as_raw());
    }
    if let Ok(cls) = env.find_class(c"dev/bistre/bistre_app/AndroidHttpBridge") {
        return Ok(cls);
    }
    clear_pending_exception(env);
    let thread_cls = env.find_class(c"java/lang/Thread")?;
    let thread = env.call_static_object_method(
        thread_cls.as_raw(),
        c"currentThread",
        c"()Ljava/lang/Thread;",
        &[],
    )?;
    let loader = env.call_object_method(
        thread.as_raw(),
        c"getContextClassLoader",
        c"()Ljava/lang/ClassLoader;",
        &[],
    )?;
    if loader.is_null() {
        return Err(JniError::NullResult("context_class_loader"));
    }
    load_class_with_loader(env, loader.as_raw())
}

fn load_class_with_loader<'local>(
    env: &JniEnv<'local>,
    loader: jobject,
) -> Result<LocalRef<'local>, JniError> {
    let name = env.new_string("dev.bistre.bistre_app.AndroidHttpBridge")?;
    let cls = env.call_object_method(
        loader,
        c"loadClass",
        c"(Ljava/lang/String;)Ljava/lang/Class;",
        &[jval_obj(name.as_raw())],
    )?;
    if cls.is_null() {
        return Err(JniError::NullResult("load_class"));
    }
    Ok(cls)
}

pub(super) fn close_java_handle(env: &JniEnv<'_>, handle: jobject) {
    if let Err(err) = env.call_void_method(handle, c"close", c"()V", &[]) {
        clear_pending_exception(env);
        tracing::debug!(%err, "failed to close AndroidHttpResponseHandle");
    }
}

pub(super) fn clear_pending_exception(env: &JniEnv<'_>) {
    if env.exception_check() {
        env.exception_clear();
    }
}

pub(super) fn map_jni_error(env: &JniEnv<'_>, err: JniError) -> HttpError {
    if let Some(throwable) = env.exception_occurred() {
        env.exception_clear();
        let (class_name, message, is_timeout) = inspect_throwable(env, throwable);
        clear_pending_exception(env);
        return build_exception_http_error(&class_name, &message, is_timeout);
    }
    HttpError::msg(format!("android_jni:{err}"))
}

fn build_exception_http_error(class_name: &str, message: &str, is_timeout: bool) -> HttpError {
    let summary = if message.is_empty() {
        class_name.to_owned()
    } else {
        format!("{class_name}: {message}")
    };
    if is_timeout {
        HttpError::timeout(format!("android_timeout:{summary}"))
    } else {
        HttpError::msg(format!("android_jni:{summary}"))
    }
}

fn inspect_throwable<'local>(
    env: &JniEnv<'local>,
    throwable: LocalRef<'local>,
) -> (String, String, bool) {
    let top_class = throwable_class_name(env, throwable.as_raw());
    let top_msg = throwable_message(env, throwable.as_raw());
    let mut is_timeout = is_timeout_throwable(env, throwable.as_raw(), &top_class, &top_msg);
    let mut current = throwable;
    for _ in 0..MAX_EXCEPTION_CAUSE_DEPTH {
        if is_timeout {
            break;
        }
        let Ok(next) = env.call_object_method(
            current.as_raw(),
            c"getCause",
            c"()Ljava/lang/Throwable;",
            &[],
        ) else {
            clear_pending_exception(env);
            break;
        };
        if next.is_null() {
            break;
        }
        let cls = throwable_class_name(env, next.as_raw());
        let msg = throwable_message(env, next.as_raw());
        if is_timeout_throwable(env, next.as_raw(), &cls, &msg) {
            is_timeout = true;
            break;
        }
        current = next;
    }
    (top_class, top_msg, is_timeout)
}

fn is_timeout_throwable(
    env: &JniEnv<'_>,
    throwable: jobject,
    class_name: &str,
    message: &str,
) -> bool {
    match env.is_instance_of(throwable, c"java/net/SocketTimeoutException") {
        Ok(true) => return true,
        Ok(false) => {}
        Err(_) => clear_pending_exception(env),
    }
    is_timeout_signature(class_name, message)
}

fn is_timeout_signature(class_name: &str, message: &str) -> bool {
    if class_name == "java.net.SocketTimeoutException" || class_name.ends_with("TimeoutException") {
        return true;
    }
    if class_name == "java.io.InterruptedIOException" {
        let lower = message.to_ascii_lowercase();
        return lower.contains("timeout") || lower.contains("timed out");
    }
    false
}

fn throwable_class_name(env: &JniEnv<'_>, throwable: jobject) -> String {
    let res = env
        .get_object_class(throwable)
        .and_then(|cls| {
            env.call_object_method(cls.as_raw(), c"getName", c"()Ljava/lang/String;", &[])
        })
        .and_then(|name| env.jstring_to_string(name.as_raw()));
    if let Ok(name) = res {
        name
    } else {
        clear_pending_exception(env);
        "java.lang.Throwable".to_owned()
    }
}

fn throwable_message(env: &JniEnv<'_>, throwable: jobject) -> String {
    match env.call_object_method(throwable, c"getMessage", c"()Ljava/lang/String;", &[]) {
        Ok(msg) if !msg.is_null() => env.jstring_to_string(msg.as_raw()).unwrap_or_else(|_| {
            clear_pending_exception(env);
            String::new()
        }),
        Ok(_) => String::new(),
        Err(_) => {
            clear_pending_exception(env);
            String::new()
        }
    }
}
