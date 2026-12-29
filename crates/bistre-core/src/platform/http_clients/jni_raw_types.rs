//! Safe JNI error types, value constructors, and bounded length/index validators.

use std::fmt;

use jni_sys::{jint, jobject, jsize, jvalue};

/// Maximum UTF-16 code units copied from a single JNI `jstring` (16 Mi units / 32 MiB).
pub(super) const MAX_JNI_STRING_UNITS: usize = 16 * 1024 * 1024;
/// Maximum byte length copied from a single JNI `jbyteArray` (32 MiB).
pub(super) const MAX_JNI_BYTE_ARRAY_LEN: usize = 32 * 1024 * 1024;

/// Errors returned by raw JNI bridge operations.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum JniError {
    NullVm,
    AttachFailed(jint),
    JavaException,
    NullResult(&'static str),
    LengthOverflow,
}

impl fmt::Display for JniError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::NullVm => f.write_str("null_vm"),
            Self::AttachFailed(code) => write!(f, "attach_failed:{code}"),
            Self::JavaException => f.write_str("java_exception"),
            Self::NullResult(op) => write!(f, "null_result:{op}"),
            Self::LengthOverflow => f.write_str("length_overflow"),
        }
    }
}

/// Converts a JNI length (`jsize`) to `usize`, rejecting negative values and values above `max`.
pub(super) fn checked_jni_len(len: jsize, max: usize) -> Result<usize, JniError> {
    let n = usize::try_from(len).map_err(|_| JniError::LengthOverflow)?;
    if n > max {
        return Err(JniError::LengthOverflow);
    }
    Ok(n)
}

/// Validates a non-negative JNI array length or index (`i32`).
pub(super) const fn checked_non_negative_i32(val: i32) -> Result<i32, JniError> {
    if val < 0 {
        return Err(JniError::LengthOverflow);
    }
    Ok(val)
}

#[must_use]
pub(super) const fn jval_obj(obj: jobject) -> jvalue {
    jvalue { l: obj }
}

#[must_use]
pub(super) const fn jval_int(v: i32) -> jvalue {
    jvalue { i: v }
}
