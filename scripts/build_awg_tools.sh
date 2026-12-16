#!/bin/bash
# Build the AmneziaWG userspace tools (awg, awg-quick) for the arm64 rootfs,
# package them as a .deb, install it into the rootfs and leave the .deb in
# debs/ for the workflow artifact. The image takes the tools from the rootfs
# (build_images.sh builds rootfs.tgz from the chroot), so nothing is staged
# into dist/ here.
#
# Source: https://github.com/amnezia-vpn/amneziawg-tools — the GitHub
# Releases there only carry alpine/ubuntu/windows x86 zips, so the release
# tag source tarball is used instead. The default is the newest release.
#
# Environment:
#   AWGT_VERSION  release tag to build (default: latest release)
#   AWGT_URL      tarball override
#   AWGT_SHA256   expected sha256 of the tarball (optional)
#   CHROOT        rootfs chroot (default: ./rootfs, from debootstrap.sh)
#
# The kernel side (amneziawg.ko) is built by the linux-MSM8916 kernel deb
# workflow; this package only provides the userspace. awg-quick additionally
# needs bash and iproute2, both already in the image.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
CHROOT=${CHROOT:-$(pwd)/rootfs}
BUILD=$(pwd)/build-awg-tools
DEBS=$(pwd)/debs

if [ ! -x "${CHROOT}/usr/bin/dpkg" ]; then
    echo "build_awg_tools: no chroot at ${CHROOT} (run scripts/debootstrap.sh first)" >&2
    exit 1
fi

# qemu handling, same as scripts/debootstrap.sh / build_modemmanager.sh
if QEMU_STATIC=$(command -v qemu-aarch64-static); then
    QEMU=qemu-aarch64-static
elif [ -x "${CHROOT}/usr/bin/qemu-aarch64-static" ]; then
    QEMU=qemu-aarch64-static
elif [ ! -e /proc/sys/fs/binfmt_misc/qemu-aarch64 ]; then
    echo "build_awg_tools: no qemu-aarch64-static and no binfmt_misc handler for arm64" >&2
    echo "                 install qemu-user-static (or qemu-user-binfmt)" >&2
    exit 1
else
    QEMU=
fi

chroot_run() {
    chroot "${CHROOT}" ${QEMU} /usr/bin/env -i \
        HOME=/root TERM=dumb DEBIAN_FRONTEND=noninteractive \
        PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
        /bin/sh -c "$1"
}

MOUNTED=
cleanup_mounts() {
    for a in proc sys dev/pts dev run; do
        if mountpoint -q "${CHROOT}/${a}"; then
            umount "${CHROOT}/${a}" || true
        fi
    done
}
trap cleanup_mounts EXIT

mountpoint -q "${CHROOT}/proc" || { mount -t proc proc "${CHROOT}/proc/"; MOUNTED=1; }
mountpoint -q "${CHROOT}/sys"  || { mount -t sysfs sysfs "${CHROOT}/sys/"; MOUNTED=1; }
mountpoint -q "${CHROOT}/dev"  || { mount -o bind /dev/ "${CHROOT}/dev/"; MOUNTED=1; }
mountpoint -q "${CHROOT}/dev/pts" || { mount -o bind /dev/pts "${CHROOT}/dev/pts/"; MOUNTED=1; }
mountpoint -q "${CHROOT}/run" || { mount -t tmpfs tmpfs "${CHROOT}/run/"; MOUNTED=1; }
mkdir -p "${CHROOT}/run/lock"

SRC_IN_CHROOT=/tmp/awgt-build
AWGT_SRC="${CHROOT}${SRC_IN_CHROOT}"
rm -rf "${BUILD}" "${AWGT_SRC}" "${AWGT_SRC}-pkg"
mkdir -p "${BUILD}" "${AWGT_SRC}" "${DEBS}"

# ---- fetch the source on the host (wget is already a build dependency) ------
if [ -z "${AWGT_VERSION:-}" ] || [ "${AWGT_VERSION}" = "latest" ]; then
    AWGT_VERSION=$(wget -qO- https://api.github.com/repos/amnezia-vpn/amneziawg-tools/releases/latest | grep '"tag_name"' | head -n 1 | sed -E 's/.*"tag_name": *"([^"]+)".*/\1/')
    [ -n "$AWGT_VERSION" ] || { echo "build_awg_tools: cannot resolve the latest release" >&2; exit 1; }
    echo "build_awg_tools: latest release is ${AWGT_VERSION}"
fi
AWGT_URL=${AWGT_URL:-https://github.com/amnezia-vpn/amneziawg-tools/archive/refs/tags/${AWGT_VERSION}.tar.gz}
wget -q -O "${BUILD}/awg-tools.tar.gz" "${AWGT_URL}"
if [ -n "${AWGT_SHA256:-}" ]; then
    echo "${AWGT_SHA256}  ${BUILD}/awg-tools.tar.gz" | sha256sum -c - || { echo "build_awg_tools: sha256 mismatch" >&2; exit 1; }
fi
tar -xzf "${BUILD}/awg-tools.tar.gz" -C "${AWGT_SRC}" --strip-components=1
[ -d "${AWGT_SRC}/src" ] || { echo "build_awg_tools: unexpected tarball layout (no src/)" >&2; exit 1; }
# the tag without the leading v is the package version
AWGT_VER=$(printf '%s' "${AWGT_VERSION}" | sed 's/^v//')

# ---- build and stage the files inside the chroot -----------------------------
# No external library is needed on Linux (the tools are self-contained like
# wireguard-tools >= 1.0). WITH_WGQUICK=yes installs awg-quick; bash and
# completion detection are forced off so the image's nodoc policy is respected
# (no man pages shipped).
chroot_run "set -e
    dpkg-query -W -f='\${Package}\n' | sort > /tmp/awgt.pkgs.before
    apt-get update -qqy
    apt-get install -qqy --no-install-recommends build-essential > /dev/null
    cd ${SRC_IN_CHROOT}/src
    make -j\$(nproc) wg
    make install DESTDIR=${SRC_IN_CHROOT}-pkg WITH_WGQUICK=yes WITH_BASHCOMPLETION= WITH_SYSTEMDUNITS= BINDIR=/usr/bin
    strip ${SRC_IN_CHROOT}-pkg/usr/bin/awg || true
"

sh "${HERE}/check-glibc.sh" "${CHROOT}" "${AWGT_SRC}-pkg/usr/bin/awg"

# ---- package as a .deb -------------------------------------------------------
# Name matches the upstream project's own binary package (amneziawg-tools);
# nothing of that name exists in Debian, so there is no conflict. bash and
# iproute2 are already image packages. The kernel module comes from the
# kernel deb (updates/amneziawg.ko), not from here.
AWGT_DEBDIR="${AWGT_SRC}-deb"
rm -rf "${AWGT_DEBDIR}"
mkdir -p "${AWGT_DEBDIR}/DEBIAN"
cp -a "${AWGT_SRC}-pkg/." "${AWGT_DEBDIR}/"
rm -rf "${AWGT_DEBDIR}/usr/share/man"
AWGT_SIZE=$(du -sk --exclude=DEBIAN "${AWGT_DEBDIR}" | cut -f1)
cat > "${AWGT_DEBDIR}/DEBIAN/control" <<EOF
Package: amneziawg-tools
Version: ${AWGT_VER}
Architecture: arm64
Maintainer: OpenStick-Builder <root@openstick>
Section: net
Priority: optional
Depends: bash, iproute2
Installed-Size: ${AWGT_SIZE}
Description: AmneziaWG userspace tools (awg, awg-quick)
 Build of amnezia-vpn/amneziawg-tools ${AWGT_VERSION} for the OpenStick
 image. awg configures AmneziaWG tunnels (netlink to the amneziawg kernel
 module, which comes with the linux-image deb), awg-quick wraps it for
 interface management. Configs are expected in /etc/amnezia/amneziawg/.
EOF
chmod 0644 "${AWGT_DEBDIR}/DEBIAN/control"
AWGT_DEB_NAME="amneziawg-tools_${AWGT_VER}_arm64.deb"
chroot_run "dpkg-deb --root-owner-group -Zzstd --build ${SRC_IN_CHROOT}-deb ${SRC_IN_CHROOT}/${AWGT_DEB_NAME}"
install -m 0644 "${AWGT_SRC}/${AWGT_DEB_NAME}" "${DEBS}/${AWGT_DEB_NAME}"
echo "amneziawg-tools ${AWGT_VER}: packaged -> debs/${AWGT_DEB_NAME}"

# ---- install into the rootfs -------------------------------------------------
chroot_run "dpkg -i ${SRC_IN_CHROOT}/${AWGT_DEB_NAME}"
chroot_run "dpkg-query -W -f='\${Package} \${Version} \${Status}\n' amneziawg-tools"
version_out=$(chroot_run "/usr/bin/awg --version" 2>&1 | head -1)
echo "awg --version: ${version_out}"
case "${version_out}" in
    *"${AWGT_VER}"*|*"wg"*) : ;;
    *) echo "build_awg_tools: awg does not run in the chroot: ${version_out}" >&2; exit 1 ;;
esac

# ---- clean up ----------------------------------------------------------------
# Purge everything this step installed (the package list difference against the
# snapshot taken before apt-get), except amneziawg-tools itself: a plain
# "purge build-essential && autoremove" left gcc, cpp, make, dpkg-dev and the
# compiler runtime behind (they had been marked manual by an earlier step), and
# the apt lists and package cache stayed in the image too - together ~350 MiB
# of build-only files that then went into rootfs.tgz.
chroot_run "set -e
    dpkg-query -W -f='\${Package}\n' | sort > /tmp/awgt.pkgs.after
    comm -13 /tmp/awgt.pkgs.before /tmp/awgt.pkgs.after | grep -vx amneziawg-tools > /tmp/awgt.pkgs.purge || true
    if [ -s /tmp/awgt.pkgs.purge ]; then apt-get purge -qqy \$(cat /tmp/awgt.pkgs.purge); fi
    apt-get autoremove --purge -qqy
    apt-get clean
    rm -rf /var/lib/apt/lists/* /tmp/awgt.pkgs.*
"
rm -rf "${AWGT_SRC}" "${AWGT_SRC}-pkg" "${AWGT_DEBDIR}"
rm -f "${BUILD}/awg-tools.tar.gz"
