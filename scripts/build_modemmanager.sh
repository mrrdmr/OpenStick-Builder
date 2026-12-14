#!/bin/sh -e
# Build ModemManager for the arm64 rootfs and stage it in dist/.
#
# The image uses ModemManager instead of qmicli for the LTE uplink: the UFI001C
# modem only passes IP packets for a call whose WDS client was bound to the data
# port, which qmicli cannot do in one process (start-network must be its only WDS
# action). See the LTE section of the README.
#
# The build runs *inside* the arm64 chroot created by scripts/debootstrap.sh,
# through qemu-user, so the compiler, the headers and the libc are the ones of
# the image itself. It used to be cross-compiled on the build runner with
# --sysroot; the linker then took the runner's libc, the binary required
# GLIBC_2.42 while Debian 13 provides 2.41, and ModemManager in the image could
# not start at all ("version `GLIBC_2.42' not found") - the image shipped with
# no working ModemManager. A cross build also cannot be executed on the runner,
# so nothing caught it. Both problems are gone with a native build: the binary is
# checked against the chroot's glibc (scripts/check-glibc.sh) and executed there
# before it is staged.
#
# The result replaces /usr/sbin/ModemManager of the distro package when
# scripts/build_images.sh copies dist/ into the image; the udev rules, D-Bus
# policies and the systemd unit keep coming from that package.
#
# CHROOT   arm64 rootfs directory (default: ./rootfs)
# MM_VERSION  ModemManager release to build (default: 1.24.0, the version that
#             Debian 13 ships, so the binary matches the package's data files)

CHROOT=${CHROOT:-$(pwd)/rootfs}
MM_VERSION=${MM_VERSION:-1.24.0}
MM_SHA256=${MM_SHA256:-63ded4c0f3936bb0db5ae35ef1dfd57c5d5b4dd8a5cdaa7fb2182255218c9168}
# The freedesktop.org archive no longer carries the 1.24.0 tarball, so it is
# taken from the Debian source pool instead; the file is identical to the
# upstream release and pinned by its sha256.
MM_URL=${MM_URL:-"https://deb.debian.org/debian/pool/main/m/modemmanager/modemmanager_${MM_VERSION}.orig.tar.xz"}

HERE=$(cd "$(dirname "$0")" && pwd)
BUILD=$(pwd)/build-modemmanager
DIST=$(pwd)/dist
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
mkdir -p "${BUILD}" "${MM_SRC}/src" "${DIST}/usr/sbin"

# Fetch and verify the source on the host: the chroot needs no network tools,
# and wget on the runner is already a dependency of debootstrap.sh.
wget -O "${BUILD}/ModemManager.tar.xz" "${MM_URL}"
echo "${MM_SHA256}  ${BUILD}/ModemManager.tar.xz" | sha256sum -c -
tar -xJf "${BUILD}/ModemManager.tar.xz" -C "${MM_SRC}/src" --strip-components=1

# The UFI001C firmware stops answering QMI while a preferred-networks request is
# outstanding (see the patch for details)
patch -d "${MM_SRC}/src" -p1 < "${HERE}/patches/modemmanager-${MM_VERSION}-skip-preferred-networks.patch"

chroot_run "set -e
    apt-get update -qqy
    pkgs='${MM_BUILD_DEPS} ${MM_DEV}'
    apt-get install -qqy --no-install-recommends \$pkgs
    printf '%s\n' \$pkgs > ${SRC_IN_CHROOT}/deps.txt"


# Native build, so no cross file: meson and the compiler are the chroot's own.
chroot_run "
    set -e
    cd ${SRC_IN_CHROOT}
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
        -Dudevdir=/lib/udev -Dsystemd_suspend_resume=false -Dsystemd_journal=false
    ninja -C build src/ModemManager
    strip build/src/ModemManager
"

install -m 0755 "${MM_SRC}/build/src/ModemManager" "${DIST}/usr/sbin/ModemManager"

# Guard: the binary has to be runnable on the image, and it has to actually run.
# A cross build could not be checked this way, which is how a GLIBC_2.42 binary
# ended up in an image that ships glibc 2.41.
sh "${HERE}/check-glibc.sh" "${CHROOT}" "${DIST}/usr/sbin/ModemManager"
version_out=$(chroot_run "${SRC_IN_CHROOT}/build/src/ModemManager --version" 2>&1 | head -1)
case "${version_out}" in
    *"ModemManager ${MM_VERSION}"*)
        echo "ModemManager ${MM_VERSION}: runs in the chroot (${version_out})" ;;
    *)
        echo "build_modemmanager: the built binary does not run in the chroot:" >&2
        echo "  ${version_out}" >&2
        exit 1 ;;
esac

echo "ModemManager ${MM_VERSION}: $(wc -c < "${DIST}/usr/sbin/ModemManager") bytes -> dist/usr/sbin/ModemManager"

# Drop the build dependencies and the source again: the runtime libraries stay,
# and the distro's modemmanager package depends on them.
chroot_run "apt-get purge -qqy \$(cat ${SRC_IN_CHROOT}/deps.txt) && apt-get autoremove --purge -qqy && apt-get clean && rm -rf /var/lib/apt/lists/*"
rm -rf "${MM_SRC}"

rm -rf "${BUILD}"
