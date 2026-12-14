#!/bin/sh -e
# Build ModemManager for the arm64 rootfs and stage it in dist/.
#
# The image uses ModemManager instead of qmicli for the LTE uplink: the UFI001C
# modem only passes IP packets for a call whose WDS client was bound to the data
# port, which qmicli cannot do in one process (start-network must be its only WDS
# action). See the LTE section of the README.
#
# The build is cross-compiled on the host against the libraries of the arm64
# chroot created by scripts/debootstrap.sh (--sysroot, so the binary links the
# glibc of the image and not the newer one of the build runner), the same way
# scripts/build_gt.sh builds gt. The result replaces /usr/sbin/ModemManager of the distro package
# when scripts/build_images.sh copies dist/ into the image; the udev rules, D-Bus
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

# QEMU user mode: the static emulator is copied into the chroot when the
# distribution provides it, otherwise the arm64 binaries run through the
# binfmt_misc handler (see debootstrap.sh)
QEMU=
if [ -x "${CHROOT}/usr/bin/qemu-aarch64-static" ]; then
    QEMU=qemu-aarch64-static
fi

# Development packages of the target libraries. They are removed again below so
# that the image does not carry headers or pkg-config files.
MM_DEV="libglib2.0-dev libqmi-glib-dev libmbim-glib-dev libqrtr-glib-dev \
    libgudev-1.0-dev libpolkit-gobject-1-dev libdbus-1-dev libsystemd-dev libc6-dev"

# Build tools on the host. udev.pc and systemd.pc are arch-independent and live
# on the host; Debian ships them in systemd-dev, older distributions (Ubuntu
# before 25.10) in libsystemd-dev.
apt-get install -y --no-install-recommends gettext meson ninja-build patch xsltproc docbook-xsl
if apt-cache policy systemd-dev 2>/dev/null | grep -q 'Candidate: [0-9a-zA-Z]'; then
    apt-get install -y --no-install-recommends systemd-dev
else
    apt-get install -y --no-install-recommends libsystemd-dev
fi

# chroot mount points are set up by scripts/debootstrap.sh and taken down when
# it exits, so they have to be provided here as well.
cleanup_mounts() {
    for a in proc sys dev/pts dev run; do
        mountpoint -q "${CHROOT}/${a}" && umount "${CHROOT}/${a}" || true
    done
}
trap cleanup_mounts EXIT
mountpoint -q "${CHROOT}/proc" || mount -t proc proc "${CHROOT}/proc/"
mountpoint -q "${CHROOT}/sys" || mount -t sysfs sys "${CHROOT}/sys/"
mountpoint -q "${CHROOT}/dev" || mount -o bind /dev/ "${CHROOT}/dev/"
mountpoint -q "${CHROOT}/dev/pts" || mount -o bind /dev/pts/ "${CHROOT}/dev/pts/"
mountpoint -q "${CHROOT}/run" || mount -t tmpfs tmpfs "${CHROOT}/run/"
mkdir -p "${CHROOT}/run/lock"

rm -rf "${BUILD}"
mkdir -p "${BUILD}/src" "${DIST}/usr/sbin"

wget -O "${BUILD}/ModemManager.tar.xz" "${MM_URL}"
echo "${MM_SHA256}  ${BUILD}/ModemManager.tar.xz" | sha256sum -c -
# Both tarballs unpack to a single top-level directory, whatever its name is
tar -xJf "${BUILD}/ModemManager.tar.xz" -C "${BUILD}/src" --strip-components=1

# The UFI001C firmware stops answering QMI while a preferred-networks request is
# outstanding (see the patch for details)
patch -d "${BUILD}/src" -p1 < "${HERE}/patches/modemmanager-${MM_VERSION}-skip-preferred-networks.patch"

chroot "${CHROOT}" ${QEMU} /bin/sh -c \
    "apt-get update -qqy && apt-get install -qqy --no-install-recommends ${MM_DEV}"

cat > "${BUILD}/cross.txt" << EOF
[binaries]
c = ['aarch64-linux-gnu-gcc', '--sysroot=${CHROOT}']
strip = 'aarch64-linux-gnu-strip'
# without an explicit pkg-config meson reports "Pkg-config for machine host
# machine not found" and fails the very first dependency lookup
pkg-config = 'pkg-config'
[host_machine]
system = 'linux'
cpu_family = 'aarch64'
cpu = 'aarch64'
endian = 'little'
EOF

export PKG_CONFIG_LIBDIR="${CHROOT}/usr/lib/aarch64-linux-gnu/pkgconfig:${CHROOT}/usr/lib/pkgconfig:${CHROOT}/usr/share/pkgconfig"
export PKG_CONFIG_PATH="/usr/share/pkgconfig"
export PKG_CONFIG_SYSROOT_DIR="${CHROOT}"

# systemd is linked for journald logging only, which this image does not need
# (ModemManager then logs to stdout, where the journal collects it as well);
# there is no polkit daemon in the image, mmcli is run as root.
meson setup "${BUILD}/build" "${BUILD}/src" --cross-file "${BUILD}/cross.txt" \
    -Dintrospection=false -Dman=false -Dgtk_doc=false -Dbash_completion=false \
    -Dtests=false -Dexamples=false -Dbuiltin_plugins=true \
    -Dudevdir=/lib/udev -Dsystemd_suspend_resume=false -Dsystemd_journal=false
ninja -C "${BUILD}/build" src/ModemManager

install -m 0755 "${BUILD}/build/src/ModemManager" "${DIST}/usr/sbin/ModemManager"
aarch64-linux-gnu-strip "${DIST}/usr/sbin/ModemManager"
echo "ModemManager ${MM_VERSION}: $(wc -c < "${DIST}/usr/sbin/ModemManager") bytes -> dist/usr/sbin/ModemManager"

# Drop the development packages again: the runtime libraries stay, the distro's
# modemmanager package depends on them.
chroot "${CHROOT}" ${QEMU} /bin/sh -c \
    "apt-get purge -qqy ${MM_DEV} && apt-get autoremove --purge -qqy && apt-get clean && rm -rf /var/lib/apt/lists/*"

rm -rf "${BUILD}"
