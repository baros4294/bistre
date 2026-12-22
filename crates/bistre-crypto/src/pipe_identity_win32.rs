//! Audited Win32 handle-based owner-only DACL hardening (`A-049`, `R2-E2`).

use bistre_protocol::BistreResult;

#[cfg(windows)]
use super::OwnerOnlyPipeSecurity;
use super::denied;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct PathHandleAttrs {
    is_reparse: bool,
    is_dir: bool,
}

trait Win32AclOps {
    type Handle: Copy;

    fn open_reparse_safe(&self, path: &std::path::Path) -> BistreResult<Self::Handle>;
    fn query_attrs(&self, handle: Self::Handle) -> BistreResult<PathHandleAttrs>;
    fn apply_owner_only(&self, handle: Self::Handle, is_dir: bool) -> BistreResult<()>;
    fn close_handle(&self, handle: Self::Handle);
}

const fn ace_flags_for_entry(is_dir: bool) -> &'static str {
    if is_dir { "OICI" } else { "" }
}

fn restrict_path_with_ops<O: Win32AclOps>(ops: &O, path: &std::path::Path) -> BistreResult<()> {
    let handle = ops.open_reparse_safe(path)?;
    let res = match ops.query_attrs(handle) {
        Err(err) => Err(err),
        Ok(attrs) if attrs.is_reparse => Err(denied("acl_reparse_rejected")),
        Ok(attrs) => ops.apply_owner_only(handle, attrs.is_dir),
    };
    ops.close_handle(handle);
    res
}

/// Applies an owner-only protected DACL to an already-open Windows file or directory handle (`R2-E2`).
#[cfg(windows)]
pub(crate) fn restrict_handle_owner_only(
    handle: *mut core::ffi::c_void,
    is_dir: bool,
) -> BistreResult<()> {
    use windows_sys::Win32::Security::Authorization::{SE_FILE_OBJECT, SetSecurityInfo};
    use windows_sys::Win32::Security::{
        ACL, DACL_SECURITY_INFORMATION, GetSecurityDescriptorDacl,
        PROTECTED_DACL_SECURITY_INFORMATION,
    };

    let security = OwnerOnlyPipeSecurity::from_sddl_flags(ace_flags_for_entry(is_dir))?;
    let mut dacl_present = 0_i32;
    let mut dacl_defaulted = 0_i32;
    let mut dacl: *mut ACL = core::ptr::null_mut();
    let sd = security.descriptor as *mut core::ffi::c_void;
    // SAFETY: `sd` is a valid security descriptor owned by `security` for the duration of this call.
    if unsafe {
        GetSecurityDescriptorDacl(
            sd,
            &raw mut dacl_present,
            &raw mut dacl,
            &raw mut dacl_defaulted,
        )
    } == 0
        || dacl_present == 0
        || dacl.is_null()
    {
        return Err(denied("acl_extract"));
    }
    // SAFETY: `handle` is an open handle with `READ_CONTROL | WRITE_DAC` and `dacl` remains valid
    // while `security` lives.
    let status = unsafe {
        SetSecurityInfo(
            handle,
            SE_FILE_OBJECT,
            DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION,
            core::ptr::null_mut(),
            core::ptr::null_mut(),
            dacl,
            core::ptr::null_mut(),
        )
    };
    if status != 0 {
        return Err(denied("acl_apply"));
    }
    Ok(())
}

#[cfg(windows)]
struct SystemWin32AclOps;

#[cfg(windows)]
impl Win32AclOps for SystemWin32AclOps {
    type Handle = *mut core::ffi::c_void;

    fn open_reparse_safe(&self, path: &std::path::Path) -> BistreResult<Self::Handle> {
        use std::os::windows::ffi::OsStrExt as _;
        use windows_sys::Win32::Foundation::INVALID_HANDLE_VALUE;
        use windows_sys::Win32::Storage::FileSystem::{
            CreateFileW, FILE_FLAG_BACKUP_SEMANTICS, FILE_FLAG_OPEN_REPARSE_POINT,
            FILE_READ_ATTRIBUTES, FILE_SHARE_DELETE, FILE_SHARE_READ, FILE_SHARE_WRITE,
            OPEN_EXISTING, READ_CONTROL, WRITE_DAC,
        };

        let wide_path: Vec<u16> = path
            .as_os_str()
            .encode_wide()
            .chain(core::iter::once(0))
            .collect();
        // SAFETY: `wide_path` is NUL-terminated UTF-16; `FILE_FLAG_OPEN_REPARSE_POINT` prevents following
        // symlinks/junctions while `FILE_FLAG_BACKUP_SEMANTICS` allows opening directories.
        let handle = unsafe {
            CreateFileW(
                wide_path.as_ptr(),
                READ_CONTROL | WRITE_DAC | FILE_READ_ATTRIBUTES,
                FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                core::ptr::null(),
                OPEN_EXISTING,
                FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_BACKUP_SEMANTICS,
                core::ptr::null_mut(),
            )
        };
        if handle == INVALID_HANDLE_VALUE || handle.is_null() {
            return Err(denied("acl_open"));
        }
        Ok(handle)
    }

    fn query_attrs(&self, handle: Self::Handle) -> BistreResult<PathHandleAttrs> {
        use windows_sys::Win32::Storage::FileSystem::{
            BY_HANDLE_FILE_INFORMATION, FILE_ATTRIBUTE_DIRECTORY, FILE_ATTRIBUTE_REPARSE_POINT,
            GetFileInformationByHandle,
        };

        // SAFETY: `BY_HANDLE_FILE_INFORMATION` is POD initialized by Win32.
        let mut info: BY_HANDLE_FILE_INFORMATION = unsafe { core::mem::zeroed() };
        // SAFETY: `handle` is live and `info` is a valid out-pointer.
        if unsafe { GetFileInformationByHandle(handle, &raw mut info) } == 0 {
            return Err(denied("acl_stat"));
        }
        Ok(PathHandleAttrs {
            is_reparse: (info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0,
            is_dir: (info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0,
        })
    }

    fn apply_owner_only(&self, handle: Self::Handle, is_dir: bool) -> BistreResult<()> {
        restrict_handle_owner_only(handle, is_dir)
    }

    fn close_handle(&self, handle: Self::Handle) {
        use windows_sys::Win32::Foundation::CloseHandle;
        // SAFETY: `handle` was opened by `open_reparse_safe` and is closed exactly once.
        unsafe { CloseHandle(handle) };
    }
}

/// Applies an owner-only protected DACL (rejecting symlinks/reparse points) on Windows (`A-049`, `R2-E2`).
#[cfg(windows)]
pub fn restrict_path_owner_only(path: &std::path::Path) -> BistreResult<()> {
    restrict_path_with_ops(&SystemWin32AclOps, path)
}

#[cfg(test)]
mod tests {
    use std::cell::RefCell;
    use std::path::Path;

    use super::*;

    struct MockAclOps {
        open_result: BistreResult<usize>,
        attrs_result: BistreResult<PathHandleAttrs>,
        apply_result: BistreResult<()>,
        applied_flags: RefCell<Vec<(usize, bool)>>,
        closed: RefCell<Vec<usize>>,
    }

    impl MockAclOps {
        fn ok(attrs: PathHandleAttrs) -> Self {
            Self {
                open_result: Ok(42),
                attrs_result: Ok(attrs),
                apply_result: Ok(()),
                applied_flags: RefCell::new(Vec::new()),
                closed: RefCell::new(Vec::new()),
            }
        }
    }

    impl Win32AclOps for MockAclOps {
        type Handle = usize;

        fn open_reparse_safe(&self, _path: &Path) -> BistreResult<Self::Handle> {
            self.open_result.clone()
        }

        fn query_attrs(&self, _handle: Self::Handle) -> BistreResult<PathHandleAttrs> {
            self.attrs_result.clone()
        }

        fn apply_owner_only(&self, handle: Self::Handle, is_dir: bool) -> BistreResult<()> {
            self.applied_flags.borrow_mut().push((handle, is_dir));
            self.apply_result.clone()
        }

        fn close_handle(&self, handle: Self::Handle) {
            self.closed.borrow_mut().push(handle);
        }
    }

    #[test]
    fn ace_flags_distinguish_files_and_directories() {
        assert_eq!(ace_flags_for_entry(false), "");
        assert_eq!(ace_flags_for_entry(true), "OICI");
    }

    #[test]
    fn restrict_path_rejects_reparse_points_and_closes_handle() {
        let ops = MockAclOps::ok(PathHandleAttrs {
            is_reparse: true,
            is_dir: false,
        });
        assert!(matches!(
            restrict_path_with_ops(&ops, Path::new("link.dat")),
            Err(err) if err.detail_code.as_deref() == Some("acl_reparse_rejected")
        ));
        assert!(ops.applied_flags.borrow().is_empty());
        assert_eq!(*ops.closed.borrow(), vec![42]);
    }

    #[test]
    fn restrict_path_applies_file_and_dir_flags_and_closes_handle() -> BistreResult<()> {
        let file_ops = MockAclOps::ok(PathHandleAttrs {
            is_reparse: false,
            is_dir: false,
        });
        restrict_path_with_ops(&file_ops, Path::new("vault.db"))?;
        assert_eq!(*file_ops.applied_flags.borrow(), vec![(42, false)]);
        assert_eq!(*file_ops.closed.borrow(), vec![42]);

        let dir_ops = MockAclOps::ok(PathHandleAttrs {
            is_reparse: false,
            is_dir: true,
        });
        restrict_path_with_ops(&dir_ops, Path::new("data"))?;
        assert_eq!(*dir_ops.applied_flags.borrow(), vec![(42, true)]);
        assert_eq!(*dir_ops.closed.borrow(), vec![42]);
        Ok(())
    }

    #[test]
    fn restrict_path_propagates_errors_and_closes_opened_handles() {
        let open_fail = MockAclOps {
            open_result: Err(denied("acl_open")),
            ..MockAclOps::ok(PathHandleAttrs {
                is_reparse: false,
                is_dir: false,
            })
        };
        assert!(matches!(
            restrict_path_with_ops(&open_fail, Path::new("missing")),
            Err(err) if err.detail_code.as_deref() == Some("acl_open")
        ));
        assert!(open_fail.closed.borrow().is_empty());

        let stat_fail = MockAclOps {
            attrs_result: Err(denied("acl_stat")),
            ..MockAclOps::ok(PathHandleAttrs {
                is_reparse: false,
                is_dir: false,
            })
        };
        assert!(matches!(
            restrict_path_with_ops(&stat_fail, Path::new("bad_stat")),
            Err(err) if err.detail_code.as_deref() == Some("acl_stat")
        ));
        assert_eq!(*stat_fail.closed.borrow(), vec![42]);

        let apply_fail = MockAclOps {
            apply_result: Err(denied("acl_apply")),
            ..MockAclOps::ok(PathHandleAttrs {
                is_reparse: false,
                is_dir: false,
            })
        };
        assert!(matches!(
            restrict_path_with_ops(&apply_fail, Path::new("bad_apply")),
            Err(err) if err.detail_code.as_deref() == Some("acl_apply")
        ));
        assert_eq!(*apply_fail.closed.borrow(), vec![42]);
    }

    #[cfg(windows)]
    #[test]
    fn restrict_path_owner_only_succeeds_on_real_file_and_dir()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let file = dir.path().join("secret.bin");
        let _created = std::fs::File::create(&file)?;
        restrict_path_owner_only(dir.path())?;
        restrict_path_owner_only(&file)?;
        assert!(std::fs::symlink_metadata(dir.path())?.is_dir());
        assert!(std::fs::symlink_metadata(&file)?.is_file());
        Ok(())
    }
}
