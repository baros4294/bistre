#!/usr/bin/env bash
# Builds Linux x64 release packages from a staged Flutter + Rust bundle:
#   - bistre-<tag>-linux-x64.tar.gz   (portable archive)
#   - bistre-<tag>-linux-x64.deb      (Debian/Ubuntu package installing to /opt/bistre)
#   - bistre-<tag>-linux-x64.rpm      (Fedora/RHEL/openSUSE package installing to /opt/bistre)
#   - bistre-<tag>-linux-x64.AppImage (self-contained AppImage via checksum-pinned appimagetool 1.9.1)
#
# Usage: bash packaging/linux/build-packages.sh <release_tag> <version> <stage_dir> <dist_dir>
set -euo pipefail

if [ "$#" -ne 4 ]; then
  echo "Usage: $0 <release_tag> <version> <stage_dir> <dist_dir>" >&2
  exit 2
fi

RELEASE_TAG="$1"
# The X.Y.Z the build carries: package metadata needs a number, and a dry run's tag is not one.
VERSION="$2"
STAGE_DIR="$3"
DIST_DIR="$4"
APP_ID="dev.bistre.bistre_app"
APPIMAGETOOL_VERSION="1.9.1"
APPIMAGETOOL_SHA256="ed4ce84f0d9caff66f50bcca6ff6f35aae54ce8135408b3fa33abfc3cb384eb0"
APPIMAGE_RUNTIME_VERSION="20251108"
APPIMAGE_RUNTIME_SHA256="2fca8b443c92510f1483a883f60061ad09b46b978b2631c807cd873a47ec260d"

mkdir -p "$DIST_DIR"
work_dir="$(mktemp -d)"
trap 'rm -rf "$work_dir"' EXIT

if ! command -v rpmbuild >/dev/null 2>&1; then
  echo "ERROR: rpmbuild not found (install the 'rpm' package on Ubuntu/Debian)" >&2
  exit 1
fi

# Shared desktop entry consumed by both .deb and .rpm packages.
shared_desktop="${work_dir}/${APP_ID}.desktop"
cat > "$shared_desktop" <<DESKTOP
[Desktop Entry]
Type=Application
Name=Bistre
Comment=Local-first AI workspace
Exec=/usr/bin/bistre %U
Icon=bistre
Terminal=false
Categories=Utility;Office;Development;
StartupWMClass=${APP_ID}
DESKTOP

rpm_stage_abs="$(cd "$STAGE_DIR" && pwd)"
repo_root_abs="$(pwd)"

# 1. Portable tar.gz archive (parallel)
(
  set -euo pipefail
  tar_args=(--sort=name --owner=0 --group=0 --numeric-owner)
  if [ -n "${SOURCE_DATE_EPOCH:-}" ]; then
    tar_args+=(--mtime="@${SOURCE_DATE_EPOCH}")
  fi
  tar "${tar_args[@]}" -cf - -C "$STAGE_DIR" . | gzip -n > "${DIST_DIR}/bistre-${RELEASE_TAG}-linux-x64.tar.gz"
) >"${work_dir}/tar.log" 2>&1 &
pid_tar=$!

# 2. Debian/Ubuntu .deb package (parallel)
(
  set -euo pipefail
  deb_root="${work_dir}/deb"
  mkdir -p \
    "${deb_root}/DEBIAN" \
    "${deb_root}/opt/bistre" \
    "${deb_root}/usr/bin" \
    "${deb_root}/usr/share/applications" \
    "${deb_root}/usr/share/metainfo" \
    "${deb_root}/usr/share/icons/hicolor/scalable/apps" \
    "${deb_root}/usr/share/icons/hicolor/256x256/apps"

  cp -a "${STAGE_DIR}/." "${deb_root}/opt/bistre/"
  ln -s /opt/bistre/bistre_app "${deb_root}/usr/bin/bistre"
  cp apps/bistre_app/assets/icons/bistre-icon.svg "${deb_root}/usr/share/icons/hicolor/scalable/apps/bistre.svg"
  cp apps/bistre_app/linux/assets/bistre.png "${deb_root}/usr/share/icons/hicolor/256x256/apps/bistre.png"
  cp "packaging/linux/${APP_ID}.metainfo.xml" "${deb_root}/usr/share/metainfo/${APP_ID}.metainfo.xml"
  cp "$shared_desktop" "${deb_root}/usr/share/applications/${APP_ID}.desktop"

  installed_kb="$(du -sk "${deb_root}/opt/bistre" | awk '{print $1}')"
  # Translate SemVer prerelease `-rc.1` to Debian `~rc.1` so `2.6.0~rc.1 < 2.6.0` (A-065).
  deb_base="${VERSION%%-*}"
  if [ "$VERSION" != "$deb_base" ]; then
    deb_pre="${VERSION#*-}"
    deb_version="${deb_base}~${deb_pre//-/.}"
  else
    deb_version="$VERSION"
  fi
  cat > "${deb_root}/DEBIAN/control" <<CONTROL
Package: bistre
Version: ${deb_version}
Section: utils
Priority: optional
Architecture: amd64
Installed-Size: ${installed_kb}
Depends: libc6 (>= 2.31), libgtk-3-0 | libgtk-3-0t64, liblzma5, libstdc++6, libegl1, libgles2, libgl1
Recommends: gstreamer1.0-plugins-base, gstreamer1.0-plugins-good, wl-clipboard | xclip, zenity | kdialog, libnotify-bin, gnome-keyring | kwalletmanager
Maintainer: Bistre Maintainers <noreply@users.noreply.github.com>
Homepage: https://github.com/baros4294/bistre
Description: Local-first, zero-telemetry AI workspace
 Bistre is an MIT-licensed, local-first AI client powered by a pure-Rust
 engine and a thin pure-Widgets Flutter UI.
CONTROL

  cat > "${deb_root}/DEBIAN/prerm" <<'PRERM'
#!/bin/sh
set -e
case "$1" in
  remove|deconfigure)
    if command -v pkill >/dev/null 2>&1; then
      pkill -TERM -x bistre-daemon 2>/dev/null || true
    fi
    ;;
esac
PRERM

  cat > "${deb_root}/DEBIAN/postinst" <<'POSTINST'
#!/bin/sh
set -e
if command -v update-desktop-database >/dev/null 2>&1; then
  update-desktop-database -q /usr/share/applications || true
fi
if command -v gtk-update-icon-cache >/dev/null 2>&1; then
  gtk-update-icon-cache -q -t -f /usr/share/icons/hicolor || true
fi
POSTINST

  cat > "${deb_root}/DEBIAN/postrm" <<'POSTRM'
#!/bin/sh
set -e
if command -v update-desktop-database >/dev/null 2>&1; then
  update-desktop-database -q /usr/share/applications || true
fi
if command -v gtk-update-icon-cache >/dev/null 2>&1; then
  gtk-update-icon-cache -q -t -f /usr/share/icons/hicolor || true
fi
POSTRM

  chmod 0755 "${deb_root}/DEBIAN" "${deb_root}/DEBIAN/prerm" "${deb_root}/DEBIAN/postinst" "${deb_root}/DEBIAN/postrm"
  dpkg-deb --build --root-owner-group "$deb_root" "${DIST_DIR}/bistre-${RELEASE_TAG}-linux-x64.deb"
) >"${work_dir}/deb.log" 2>&1 &
pid_deb=$!

# 3. Universal Linux x86_64 AppImage (checksum-pinned appimagetool 1.9.1, parallel)
(
  set -euo pipefail
  appdir="${work_dir}/Bistre.AppDir"
  mkdir -p \
    "${appdir}/usr/bin" \
    "${appdir}/usr/share/applications" \
    "${appdir}/usr/share/metainfo" \
    "${appdir}/usr/share/icons/hicolor/scalable/apps" \
    "${appdir}/usr/share/icons/hicolor/256x256/apps"
  cp -a "${STAGE_DIR}/." "${appdir}/usr/bin/"
  cp apps/bistre_app/linux/assets/bistre.png "${appdir}/bistre.png"
  cp apps/bistre_app/linux/assets/bistre.png "${appdir}/.DirIcon"
  cp apps/bistre_app/assets/icons/bistre-icon.svg "${appdir}/usr/share/icons/hicolor/scalable/apps/bistre.svg"
  cp apps/bistre_app/linux/assets/bistre.png "${appdir}/usr/share/icons/hicolor/256x256/apps/bistre.png"
  cp "packaging/linux/${APP_ID}.metainfo.xml" "${appdir}/usr/share/metainfo/${APP_ID}.metainfo.xml"

  cat > "${appdir}/${APP_ID}.desktop" <<DESKTOP
[Desktop Entry]
Type=Application
Name=Bistre
Comment=Local-first AI workspace
Exec=bistre_app
Icon=bistre
Terminal=false
Categories=Utility;Office;Development;
StartupWMClass=${APP_ID}
DESKTOP
  cp "${appdir}/${APP_ID}.desktop" "${appdir}/usr/share/applications/${APP_ID}.desktop"

  cat > "${appdir}/AppRun" <<'APPRUN'
#!/usr/bin/env bash
set -euo pipefail
HERE="$(dirname "$(readlink -f "$0")")"
export XDG_DATA_DIRS="${HERE}/usr/share:${XDG_DATA_DIRS:-/usr/local/share:/usr/share}"
exec "${HERE}/usr/bin/bistre_app" "$@"
APPRUN
  chmod 0755 "${appdir}/AppRun"

  tool_bin="${work_dir}/appimagetool-x86_64.AppImage"
  bash .github/scripts/with-download-retry.sh curl --proto '=https' --tlsv1.2 -fsSL \
    "https://github.com/AppImage/appimagetool/releases/download/${APPIMAGETOOL_VERSION}/appimagetool-x86_64.AppImage" \
    -o "$tool_bin"
  echo "${APPIMAGETOOL_SHA256}  ${tool_bin}" | sha256sum -c -
  chmod 0755 "$tool_bin"

  runtime_bin="${work_dir}/runtime-x86_64"
  bash .github/scripts/with-download-retry.sh curl --proto '=https' --tlsv1.2 -fsSL \
    "https://github.com/AppImage/type2-runtime/releases/download/${APPIMAGE_RUNTIME_VERSION}/runtime-x86_64" \
    -o "$runtime_bin"
  echo "${APPIMAGE_RUNTIME_SHA256}  ${runtime_bin}" | sha256sum -c -

  ARCH=x86_64 APPIMAGE_EXTRACT_AND_RUN=1 "$tool_bin" \
    --runtime-file "$runtime_bin" \
    "$appdir" "${DIST_DIR}/bistre-${RELEASE_TAG}-linux-x64.AppImage"
  chmod 0755 "${DIST_DIR}/bistre-${RELEASE_TAG}-linux-x64.AppImage"
) >"${work_dir}/appimage.log" 2>&1 &
pid_appimage=$!

# 4. Fedora/RHEL/openSUSE .rpm package (parallel)
(
  set -euo pipefail
  rpm_top="${work_dir}/rpmbuild"
  mkdir -p "${rpm_top}"/{BUILD,BUILDROOT,RPMS,SOURCES,SPECS,SRPMS}

  rpm_version="${VERSION%%-*}"
  if [ "$VERSION" != "$rpm_version" ]; then
    rpm_pre="${VERSION#*-}"
    rpm_release="0.${rpm_pre//-/\.}"
  else
    rpm_release="1"
  fi

  cat > "${rpm_top}/SPECS/bistre.spec" <<SPEC
%global debug_package %{nil}
%global _build_id_links none
%global __os_install_post %{nil}
%global _clamp_mtime_to_source_date_epoch 1
%global use_source_date_epoch_as_buildtime 1

Name:           bistre
Version:        ${rpm_version}
Release:        ${rpm_release}
Summary:        Local-first, zero-telemetry AI workspace
License:        MIT
URL:            https://github.com/baros4294/bistre
AutoReqProv:    no
Requires:       libgtk-3.so.0()(64bit), liblzma.so.5()(64bit), libstdc++.so.6()(64bit), libEGL.so.1()(64bit), libGLESv2.so.2()(64bit), libGL.so.1()(64bit)
Recommends:     gstreamer1-plugins-base, gstreamer1-plugins-good, (wl-clipboard or xclip), (zenity or kdialog), libnotify, (gnome-keyring or kwallet)

%description
Bistre is an MIT-licensed, local-first AI client powered by a pure-Rust
engine and a thin pure-Widgets Flutter UI.

%install
rm -rf "%{buildroot}"
mkdir -p \
  "%{buildroot}/opt/bistre" \
  "%{buildroot}/usr/bin" \
  "%{buildroot}/usr/share/applications" \
  "%{buildroot}/usr/share/metainfo" \
  "%{buildroot}/usr/share/icons/hicolor/scalable/apps" \
  "%{buildroot}/usr/share/icons/hicolor/256x256/apps"
cp -a "${rpm_stage_abs}/." "%{buildroot}/opt/bistre/"
ln -s /opt/bistre/bistre_app "%{buildroot}/usr/bin/bistre"
install -m 0644 "${repo_root_abs}/apps/bistre_app/assets/icons/bistre-icon.svg" \
  "%{buildroot}/usr/share/icons/hicolor/scalable/apps/bistre.svg"
install -m 0644 "${repo_root_abs}/apps/bistre_app/linux/assets/bistre.png" \
  "%{buildroot}/usr/share/icons/hicolor/256x256/apps/bistre.png"
install -m 0644 "${shared_desktop}" \
  "%{buildroot}/usr/share/applications/${APP_ID}.desktop"
install -m 0644 "${repo_root_abs}/packaging/linux/${APP_ID}.metainfo.xml" \
  "%{buildroot}/usr/share/metainfo/${APP_ID}.metainfo.xml"

%preun
if [ "\$1" -eq 0 ]; then
  if command -v pkill >/dev/null 2>&1; then
    pkill -TERM -x bistre-daemon 2>/dev/null || true
  fi
fi

%post
if command -v update-desktop-database >/dev/null 2>&1; then
  update-desktop-database -q /usr/share/applications || true
fi
if command -v gtk-update-icon-cache >/dev/null 2>&1; then
  gtk-update-icon-cache -q -t -f /usr/share/icons/hicolor || true
fi

%postun
if command -v update-desktop-database >/dev/null 2>&1; then
  update-desktop-database -q /usr/share/applications || true
fi
if command -v gtk-update-icon-cache >/dev/null 2>&1; then
  gtk-update-icon-cache -q -t -f /usr/share/icons/hicolor || true
fi

%files
%defattr(-,root,root,-)
/opt/bistre
/usr/bin/bistre
/usr/share/applications/${APP_ID}.desktop
/usr/share/metainfo/${APP_ID}.metainfo.xml
/usr/share/icons/hicolor/scalable/apps/bistre.svg
/usr/share/icons/hicolor/256x256/apps/bistre.png
SPEC

  rpmbuild -bb --target x86_64 --define "_topdir ${rpm_top}" "${rpm_top}/SPECS/bistre.spec"
  rpm_out="${rpm_top}/RPMS/x86_64/bistre-${rpm_version}-${rpm_release}.x86_64.rpm"
  test -f "$rpm_out"
  rpm -qip "$rpm_out"
  cp "$rpm_out" "${DIST_DIR}/bistre-${RELEASE_TAG}-linux-x64.rpm"
) >"${work_dir}/rpm.log" 2>&1 &
pid_rpm=$!

rc_tar=0; wait "$pid_tar" || rc_tar=$?
rc_deb=0; wait "$pid_deb" || rc_deb=$?
rc_appimage=0; wait "$pid_appimage" || rc_appimage=$?
rc_rpm=0; wait "$pid_rpm" || rc_rpm=$?

for item in tar:tar.gz deb:.deb appimage:AppImage rpm:.rpm; do
  IFS=: read -r log_key label <<<"$item"
  if [ -s "${work_dir}/${log_key}.log" ]; then
    echo "=== Linux packaging (${label}) ==="
    cat "${work_dir}/${log_key}.log"
  fi
done

if [ "$rc_tar" -ne 0 ]; then exit "$rc_tar"; fi
if [ "$rc_deb" -ne 0 ]; then exit "$rc_deb"; fi
if [ "$rc_appimage" -ne 0 ]; then exit "$rc_appimage"; fi
if [ "$rc_rpm" -ne 0 ]; then exit "$rc_rpm"; fi
