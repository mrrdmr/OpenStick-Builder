#!/bin/sh -e
# Build ModemManager for the arm64 rootfs, package it as modemmanager-openstick
# and install that package into the rootfs; the .deb is also left in debs/ for
# the workflow artifact.
#
# The image uses ModemManager instead of qmicli for the LTE uplink: the UFI001C
# modem only passes IP packets for a call whose WDS client was bound to the data
# port, which qmicli cannot do in one process (start-network must be its only WDS
# action). See the LTE section of the README.
#
# The build runs *inside* the arm64 chroot created by scripts/debootstrap.sh,
# through qemu-user, so the compiler, the headers and the libc are the ones of
# the image itself. It used to be cross-compiled on the build runner with
# --sysroot; the linker then took the runner's libc (GLIBC_2.42), while the
# image ships Debian stable's glibc (2.41 on Debian 13), and ModemManager could
# not start at all ("version `GLIBC_2.42' not found") - the image shipped with
# no working ModemManager. A cross build also cannot be executed on the runner,
# so nothing caught it. Both problems are gone with a native build: the binary is
# linked against the chroot's libc - Debian stable's, since debootstrap builds
# the rootfs from the "stable" suite - checked against it by
# scripts/check-glibc.sh and executed there before it is staged.
#
# The result is installed into the chroot as the modemmanager-openstick package,
# so the image (whose rootfs.tgz is built from the chroot by build_images.sh)
# carries it; the udev rules, D-Bus policies and the systemd unit keep coming
# from the distro modemmanager package.
#
# CHROOT   arm64 rootfs directory (default: ./rootfs)
# MM_VERSION  ModemManager release to build (default: the newest upstream
#             release with an even minor number found in the Debian source
#             pool, e.g. 1.24.2; odd minors such as 1.25.x are development
#             snapshots/RCs and are skipped).  The 1.24.x branch is the one
#             Debian stable packages, so the binary matches the package's data
#             files in the image.
# MM_URL / MM_SHA256  override the tarball URL / pin its checksum.  Without
#             MM_SHA256 the tarball is checked against the sha256 recorded in
#             the matching Debian .dsc file.

CHROOT=${CHROOT:-$(pwd)/rootfs}
# Debian source pool for modemmanager (the freedesktop.org archive does not
# keep every release tarball).
MM_POOL=${MM_POOL:-https://ftp.debian.org/debian/pool/main/m/modemmanager/}

mm_index=$(wget -qO- "${MM_POOL}" || true)
if [ -z "${mm_index}" ]; then
    echo "build_modemmanager: cannot list ${MM_POOL}" >&2
    exit 1
fi

if [ -z "${MM_VERSION:-}" ]; then
    # Upstream versions carried by orig tarballs in the pool (xgz or gz),
    # newest first; keep the even minor numbers only.
    MM_VERSION=$(printf '%s\n' "${mm_index}" \
        | grep -oE 'modemmanager_[0-9]+\.[0-9]+\.[0-9]+\.orig\.tar\.(xz|gz)' \
        | sed -E 's/^modemmanager_//; s/\.orig\.tar\.(xz|gz)$//' \
        | sort -u -V \
        | awk -F. '$2 % 2 == 0' \
        | tail -n 1)
    if [ -z "${MM_VERSION}" ]; then
        echo "build_modemmanager: no stable (even minor) modemmanager tarball in ${MM_POOL}" >&2
        exit 1
    fi
fi

# Pick the orig tarball the pool actually has for that release (xz first).
MM_TARBALL=""
for ext in xz gz; do
    case "${mm_index}" in
        *"modemmanager_${MM_VERSION}.orig.tar.${ext}"*)
            MM_TARBALL="modemmanager_${MM_VERSION}.orig.tar.${ext}"
            break ;;
    esac
done
if [ -z "${MM_TARBALL}" ]; then
    echo "build_modemmanager: no orig tarball for ${MM_VERSION} in ${MM_POOL}" >&2
    exit 1
fi
MM_URL=${MM_URL:-"${MM_POOL}${MM_TARBALL}"}

HERE=$(cd "$(dirname "$0")" && pwd)
BUILD=$(pwd)/build-modemmanager
DEBS=$(pwd)/debs
# The source lives inside the chroot so the chroot can see it; it is removed at
# the end together with the build.
SRC_IN_CHROOT=/tmp/mm-build

if [ ! -d "${CHROOT}" ]; then
    echo "build_modemmanager: no chroot at ${CHROOT} (run scripts/debootstrap.sh first)" >&2
    exit 1
fi

# QEMU user mode: prefer the static emulator copied into the chroot, otherwise
# rely on the kernel's binfmt_misc handler (see debootstrap.sh).
QEMU=
if [ -x "${CHROOT}/usr/bin/qemu-aarch64-static" ]; then
    QEMU=qemu-aarch64-static
elif command -v qemu-aarch64-static >/dev/null 2>&1; then
    cp "$(command -v qemu-aarch64-static)" "${CHROOT}/usr/bin/qemu-aarch64-static"
    QEMU=qemu-aarch64-static
    QEMU_COPIED=1
elif [ ! -e /proc/sys/fs/binfmt_misc/qemu-aarch64 ]; then
    echo "build_modemmanager: no qemu-aarch64-static and no binfmt_misc handler for arm64" >&2
    echo "                    install qemu-user-static" >&2
    exit 1
fi

# Commands inside the chroot run with a clean environment: chroot inherits the
# caller's HOME and PATH, and on a build runner HOME points at a directory that
# does not exist inside the chroot.
chroot_run() {
    chroot "${CHROOT}" ${QEMU} /usr/bin/env -i \
        HOME=/root TERM=dumb DEBIAN_FRONTEND=noninteractive \
        PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
        /bin/sh -c "$1"
}

# Packages the build needs inside the chroot. They are purged again below so the
# image does not carry compilers, headers or pkg-config files.
#
# xsltproc generates include/ModemManager-names.h from build-aux/header-generator.xsl
# and introspection/all.xml. The stylesheet is self-contained and the D-Bus XML only
# uses local XInclude (no DOCTYPE/SYSTEM), so the --nonet flag in the meson rule is
# satisfied offline. Without the binary meson stops with
#   src/include/meson.build:24:12: ERROR: Program 'xsltproc' not found
MM_BUILD_DEPS="build-essential meson ninja-build pkg-config gettext xsltproc"
MM_DEV="libglib2.0-dev libqmi-glib-dev libmbim-glib-dev libqrtr-glib-dev \
    libgudev-1.0-dev libpolkit-gobject-1-dev libdbus-1-dev libsystemd-dev libc6-dev"

# chroot mount points are set up by scripts/debootstrap.sh and taken down when
# it exits, so they have to be provided here as well.
MOUNTED=
cleanup_mounts() {
    for a in proc sys dev/pts dev run; do
        if mountpoint -q "${CHROOT}/${a}"; then
            umount "${CHROOT}/${a}" || true
        fi
    done
    if [ -n "${QEMU_COPIED:-}" ]; then
        rm -f "${CHROOT}/usr/bin/qemu-aarch64-static" || true
    fi
}
trap cleanup_mounts EXIT

mountpoint -q "${CHROOT}/proc" || { mount -t proc proc "${CHROOT}/proc/"; MOUNTED=1; }
mountpoint -q "${CHROOT}/sys" || { mount -t sysfs sys "${CHROOT}/sys/"; MOUNTED=1; }
mountpoint -q "${CHROOT}/dev" || { mount -o bind /dev/ "${CHROOT}/dev/"; MOUNTED=1; }
mountpoint -q "${CHROOT}/dev/pts" || { mount -o bind /dev/pts/ "${CHROOT}/dev/pts/"; MOUNTED=1; }
mountpoint -q "${CHROOT}/run" || { mount -t tmpfs tmpfs "${CHROOT}/run/"; MOUNTED=1; }
mkdir -p "${CHROOT}/run/lock"

MM_SRC="${CHROOT}${SRC_IN_CHROOT}"
rm -rf "${BUILD}" "${MM_SRC}"
mkdir -p "${BUILD}" "${MM_SRC}/src"

# Fetch and verify the source on the host: the chroot needs no network tools,
# and wget on the runner is already a dependency of debootstrap.sh.
wget -O "${BUILD}/ModemManager.tar" "${MM_URL}"
if [ -n "${MM_SHA256:-}" ]; then
    echo "${MM_SHA256}  ${BUILD}/ModemManager.tar" | sha256sum -c -
else
    # Verify against the checksum the Debian source package records for the
    # orig tarball (the .dsc is the signed entry point of the source package).
    mm_re=$(printf '%s' "${MM_VERSION}" | sed 's/\./\\./g')
    mm_dsc_name=$(printf '%s\n' "${mm_index}" \
        | grep -oE "modemmanager_${mm_re}-[A-Za-z0-9.+~]+\.dsc" | sort -u -V | tail -n 1)
    if [ -z "${mm_dsc_name}" ]; then
        echo "build_modemmanager: no .dsc for modemmanager ${MM_VERSION} in ${MM_POOL}" >&2
        exit 1
    fi
    wget -q -O "${BUILD}/modemmanager.dsc" "${MM_POOL}${mm_dsc_name}"
    mm_dsc_sha=$(awk -v f="${MM_TARBALL}" 'length($1) == 64 && $3 == f { print $1; exit }' "${BUILD}/modemmanager.dsc")
    if [ -z "${mm_dsc_sha}" ]; then
        echo "build_modemmanager: ${mm_dsc_name} has no sha256 for ${MM_TARBALL}" >&2
        exit 1
    fi
    echo "${mm_dsc_sha}  ${BUILD}/ModemManager.tar" | sha256sum -c -
fi
tar -xf "${BUILD}/ModemManager.tar" -C "${MM_SRC}/src" --strip-components=1

# The UFI001C firmware never answers the NAS "Get Preferred Networks" request
# that ModemManager sends while loading the SIM, and while that request is
# outstanding it stops answering every other QMI request as well (even CTL
# "Allocate CID" from other clients), so an unpatched ModemManager marks the
# modem invalid a few seconds after start.  The list is informational: leave
# the two load_preferred_networks() vfuncs unset on the QMI SIM class and the
# feature is reported as unsupported, the way the option and iridium plugins
# do.
#
# Edited with sed instead of a context diff, so the change does not depend on
# the line numbers or the surrounding code of one release (checked on 1.24.0
# and 1.24.2, where it produces the same file as the old patch).  The build
# stops if the two assignments are not found exactly as expected - a future
# ModemManager that renamed or restructured them must be looked at, not
# silently built unpatched.
# The tarball is unpacked with --strip-components=1 into ${MM_SRC}/src, so the
# source root is ${MM_SRC}/src and the file is ${MM_SRC}/src/src/mm-sim-qmi.c.
MM_SIM_QMI="${MM_SRC}/src/src/mm-sim-qmi.c"
if [ ! -f "${MM_SIM_QMI}" ]; then
    echo "build_modemmanager: ${MM_SIM_QMI} not found after extraction" >&2
    exit 1
fi
mm_assign_re='^[[:space:]]*base_sim_class->load_preferred_networks(_finish)?[[:space:]]*=[[:space:]]*load_preferred_networks(_finish)?[[:space:]]*;'
mm_n=$(grep -cE "${mm_assign_re}" "${MM_SIM_QMI}" || true)
mm_n=${mm_n:-0}
if [ "${mm_n}" -ne 2 ]; then
    echo "build_modemmanager: ${MM_SIM_QMI}: expected 2 load_preferred_networks vfunc assignments, found ${mm_n}" >&2
    exit 1
fi
sed -i -E "/${mm_assign_re}/d" "${MM_SIM_QMI}"
if grep -qE 'base_sim_class->load_preferred_networks' "${MM_SIM_QMI}"; then
    echo "build_modemmanager: ${MM_SIM_QMI}: load_preferred_networks assignments still present after sed" >&2
    exit 1
fi

chroot_run "set -e
    dpkg-query -W -f='\${Package}\n' | sort > ${SRC_IN_CHROOT}/pkgs.before
    apt-get update -qqy
    pkgs='${MM_BUILD_DEPS} ${MM_DEV}'
    apt-get install -qqy --no-install-recommends \$pkgs
    printf '%s\n' \$pkgs > ${SRC_IN_CHROOT}/deps.txt"


# Native build, so no cross file: meson and the compiler are the chroot's own.
# Only enable the generic and qcom_soc plugins needed for MSM8916;
# disable all other vendor plugins discovered in meson_options.txt to speed up
# the QEMU build and keep the binary small.
chroot_run "
    set -e
    cd ${SRC_IN_CHROOT}
    plugin_flags=\$(grep -oE \"'plugin_[a-z0-9_]+'\" src/meson_options.txt | tr -d \"'\" | sort -u | while read -r opt; do
        case \"\$opt\" in
            plugin_generic|plugin_qcom_soc) printf -- '-D%s=enabled ' \"\$opt\" ;;
            *) printf -- '-D%s=disabled ' \"\$opt\" ;;
        esac
    done)

    # systemdsystemunitdir=no: this build only contributes the daemon binary (it is
    # copied below; meson install is never run) and the unit files in the image come
    # from the distribution's modemmanager package. Otherwise meson insists on
    # systemd.pc for the unit directory, and Debian 13 moved that file out of
    # libsystemd-dev into a separate systemd-dev package:
    #   systemd required but not found, please provide a valid systemd user unit dir
    meson setup build src \
        -Dsystemdsystemunitdir=no \
        -Dintrospection=false -Dman=false -Dgtk_doc=false -Dbash_completion=false \
        -Dtests=false -Dexamples=false -Dbuiltin_plugins=true \
        -Dudevdir=/lib/udev -Dsystemd_suspend_resume=false -Dsystemd_journal=false \
        \$plugin_flags
    ninja -C build src/ModemManager
    strip build/src/ModemManager
"

# Guard: the binary has to be runnable on the image, and it has to actually run.
# A cross build could not be checked this way, which is how a binary linked
# against the runner's newer glibc ended up in an image that ships the older
# glibc of Debian stable.
sh "${HERE}/check-glibc.sh" "${CHROOT}" "${MM_SRC}/build/src/ModemManager"
version_out=$(chroot_run "${SRC_IN_CHROOT}/build/src/ModemManager --version" 2>&1 | head -1)
case "${version_out}" in
    *"ModemManager ${MM_VERSION}"*)
        echo "ModemManager ${MM_VERSION}: runs in the chroot (${version_out})" ;;
    *)
        echo "build_modemmanager: the built binary does not run in the chroot:" >&2
        echo "  ${version_out}" >&2
        exit 1 ;;
esac


# ---- package as a real .deb -------------------------------------------------
# A separate package, modemmanager-openstick, that owns only /usr/sbin/ModemManager
# and depends on the distro modemmanager package for everything else (udev
# rules, D-Bus policy, mmcli, libraries, unit). Replaces: modemmanager lets
# dpkg hand the daemon file over to this package instead of leaving it
# "replaced behind dpkg's back" as the old copy in build_images.sh did.
# The image's database then records what is really installed, and
# `apt upgrade` of the distro package can no longer put the stock daemon
# back: dpkg would hit the file conflict, and the hold/pin in setup.sh
# keeps the distro package out of candidate selection anyway.
#
# It is built inside the chroot with the chroot's own dpkg-deb, so the
# control tarball is native arm64.
MM_DEB_REV=${MM_DEB_REV:-1}
MM_PKG_VER="${MM_VERSION}+openstick${MM_DEB_REV}"
MM_DEB_NAME="modemmanager-openstick_${MM_PKG_VER}_arm64.deb"
MM_DEBDIR="${MM_SRC}/deb"
rm -rf "${MM_DEBDIR}"
mkdir -p "${MM_DEBDIR}/DEBIAN" "${MM_DEBDIR}/usr/sbin"
install -m 0755 "${MM_SRC}/build/src/ModemManager" "${MM_DEBDIR}/usr/sbin/ModemManager"
# size of the payload in KiB for Installed-Size
MM_SIZE=$(du -sk --exclude=DEBIAN "${MM_DEBDIR}" | cut -f1)
# The distro package version this daemon was built against; it stays installed
# and provides the data files, and it must not be newer than what the daemon
# was built from, so Replaces is bounded by the upstream version.
MM_DISTRO_VER=$(chroot_run "dpkg-query -W -f='\${Version}' modemmanager" 2>/dev/null || true)
cat > "${MM_DEBDIR}/DEBIAN/control" <<EOF
Package: modemmanager-openstick
Version: ${MM_PKG_VER}
Architecture: arm64
Maintainer: OpenStick-Builder <root@openstick>
Section: net
Priority: optional
Depends: modemmanager (<= ${MM_VERSION})
Replaces: modemmanager (<< ${MM_VERSION})
Installed-Size: ${MM_SIZE}
Description: ModemManager daemon patched for the UFI001C modem
 Build of upstream ModemManager ${MM_VERSION} for the OpenStick image.
 The daemon does not send the NAS "Get Preferred Networks" request that
 makes the UFI001C modem firmware stop answering QMI. All plugins are
 built into the daemon (-Dbuiltin_plugins=true), so only the single
 /usr/sbin/ModemManager binary is shipped and no plugin directory is
 needed. udev rules, D-Bus policy, mmcli and the unit file come from the
 distro modemmanager package, which must stay installed.
 .
 Built against distro modemmanager ${MM_DISTRO_VER:-unknown}.
EOF
chmod 0644 "${MM_DEBDIR}/DEBIAN/control"
chroot_run "cd ${SRC_IN_CHROOT}/deb && dpkg-deb --root-owner-group -Zzstd --build . ../${MM_DEB_NAME}"
mkdir -p "${DEBS}"
install -m 0644 "${MM_SRC}/${MM_DEB_NAME}" "${DEBS}/${MM_DEB_NAME}"
echo "ModemManager ${MM_VERSION}: packaged -> debs/${MM_DEB_NAME}"

# Install into the rootfs now, so dpkg owns /usr/sbin/ModemManager. The distro
# package stays installed underneath and keeps providing the data files.
chroot_run "dpkg -i ${SRC_IN_CHROOT}/${MM_DEB_NAME}"
chroot_run "dpkg-query -W -f='\${Package} \${Version} \${Status}\n' modemmanager modemmanager-openstick"
chroot_run "ls -l /usr/sbin/ModemManager && dpkg -S /usr/sbin/ModemManager"

# Drop the build dependencies and the source again: the runtime libraries stay,
# and the distro's modemmanager package depends on them.
# Purge everything the step installed (difference against the snapshot taken
# before apt-get), keeping the distro modemmanager and our own package. The
# explicit list in deps.txt was not enough: autoremove kept the compiler and
# its runtime because an earlier step had marked them manual, and the apt lists
# and cache stayed in the rootfs.
chroot_run "set -e
    dpkg-query -W -f='\${Package}\n' | sort > ${SRC_IN_CHROOT}/pkgs.after
    comm -13 ${SRC_IN_CHROOT}/pkgs.before ${SRC_IN_CHROOT}/pkgs.after | grep -vxE 'modemmanager|modemmanager-openstick' > ${SRC_IN_CHROOT}/pkgs.purge || true
    if [ -s ${SRC_IN_CHROOT}/pkgs.purge ]; then apt-get purge -qqy \$(cat ${SRC_IN_CHROOT}/pkgs.purge); fi
    apt-get autoremove --purge -qqy
    apt-get clean
    rm -rf /var/lib/apt/lists/* ${SRC_IN_CHROOT}/pkgs.* ${SRC_IN_CHROOT}/deps.txt
"
rm -rf "${MM_SRC}"

# keep the source download out of the tree; the .deb stays in debs/
rm -rf "${BUILD}"
