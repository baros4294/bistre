//! Platform target detection and release asset naming for OTA v2 manifests.

use std::path::Path;

#[cfg(test)]
use serde::Serialize;

/// Where the Linux `.deb` and `.rpm` install the app.
pub(crate) const LINUX_PACKAGE_DIR: &str = "/opt/bistre";
/// Directory where Debian/Ubuntu dpkg stores installed package file lists.
const DPKG_INFO_DIR: &str = "/var/lib/dpkg/info";
/// Inno Setup uninstaller written alongside `bistre_app.exe` in per-user installs.
const WINDOWS_UNINSTALLER_NAME: &str = "unins000.exe";

/// A platform build that can update itself.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum OtaTarget {
    WindowsX64,
    /// The `AppImage`.
    LinuxX64,
    LinuxX64Deb,
    LinuxX64Rpm,
    AndroidArm64,
}

impl OtaTarget {
    pub(crate) const ALL: [Self; 5] = [
        Self::WindowsX64,
        Self::LinuxX64,
        Self::LinuxX64Deb,
        Self::LinuxX64Rpm,
        Self::AndroidArm64,
    ];

    /// The target of the running build; `None` where updates are not offered (another OS, a
    /// Flatpak or Snap, or a portable archive). On Windows an Inno Setup installation is
    /// detected by a regular `unins000.exe` alongside the running executable. On Linux the
    /// install decides: `$APPIMAGE` is the `AppImage`, and a build in [`LINUX_PACKAGE_DIR`]
    /// is the `.deb` when dpkg lists it, else the `.rpm`.
    pub fn current() -> Option<Self> {
        if cfg!(all(target_os = "windows", target_arch = "x86_64")) {
            Self::windows_install()
        } else if cfg!(all(target_os = "android", target_arch = "aarch64")) {
            Some(Self::AndroidArm64)
        } else if cfg!(all(target_os = "linux", target_arch = "x86_64")) {
            Self::linux_install()
        } else {
            None
        }
    }

    fn windows_install() -> Option<Self> {
        // An unreadable executable path means the install cannot be verified: fail closed.
        let Ok(exe) = std::env::current_exe() else {
            return None;
        };
        Self::windows_install_in(exe.parent()?, crate::detect_ownership_mode())
    }

    /// Detects an Inno Setup Windows installation from the running executable's directory
    /// and ownership mode. Returns `Some(Self::WindowsX64)` only when `ownership_mode` is
    /// `"self_managed"` and `unins000.exe` is a regular non-symlink file.
    pub(crate) fn windows_install_in(exe_dir: &Path, ownership_mode: &str) -> Option<Self> {
        if ownership_mode != "self_managed" {
            return None;
        }
        std::fs::symlink_metadata(exe_dir.join(WINDOWS_UNINSTALLER_NAME))
            .is_ok_and(|meta| meta.is_file())
            .then_some(Self::WindowsX64)
    }

    fn linux_install() -> Option<Self> {
        if crate::detect_ownership_mode() != "self_managed" {
            return None;
        }
        if std::env::var_os("APPIMAGE").is_some_and(|p| !p.is_empty()) {
            return Some(Self::LinuxX64);
        }
        // An unreadable path means the install cannot be told apart: no update is offered.
        let in_package_dir =
            std::env::current_exe().is_ok_and(|exe| exe.starts_with(LINUX_PACKAGE_DIR));
        if !in_package_dir {
            return None;
        }
        Some(
            if crate::linux_pkg::detect_dpkg_installed_in(Path::new(DPKG_INFO_DIR)) {
                Self::LinuxX64Deb
            } else {
                Self::LinuxX64Rpm
            },
        )
    }

    /// The target a manifest names (`linux-x64-deb`); `None` for a name this build does not know.
    pub(crate) fn from_name(name: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|t| t.name() == name)
    }

    /// The manifest's name for this target.
    pub(crate) const fn name(self) -> &'static str {
        match self {
            Self::WindowsX64 => "windows-x64",
            Self::LinuxX64 => "linux-x64",
            Self::LinuxX64Deb => "linux-x64-deb",
            Self::LinuxX64Rpm => "linux-x64-rpm",
            Self::AndroidArm64 => "android-arm64",
        }
    }

    /// The release file this target installs: the Windows installer, the `AppImage`, the
    /// `.deb`, the `.rpm`, and the APK.
    #[cfg(any(feature = "release-cli", test))]
    pub(crate) fn asset_file_name(self, tag: &str) -> String {
        match self {
            Self::WindowsX64 => format!("bistre-{tag}-windows-x64-setup.exe"),
            Self::LinuxX64 => format!("bistre-{tag}-linux-x64.AppImage"),
            Self::LinuxX64Deb => format!("bistre-{tag}-linux-x64.deb"),
            Self::LinuxX64Rpm => format!("bistre-{tag}-linux-x64.rpm"),
            Self::AndroidArm64 => format!("bistre-{tag}-android-arm64.apk"),
        }
    }
}

#[cfg(test)]
impl Serialize for OtaTarget {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(self.name())
    }
}
