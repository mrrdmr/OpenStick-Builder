#!/bin/bash
# Build ssreqd (QMI SSREQ / subsystem_request server) for the arm64 rootfs.
#
# The stock modem firmware (MPSS) asks the APSS side for a graceful modem
# restart through the SSREQ QMI service (service id 0x35, instance 0x10,
# version 1) that on Android is provided by the vendor peripheral-manager
# ("pm-service").  Mainline Linux has no such server, so after a 5 s discovery
# timeout the firmware falls back to
#   ERR_FATAL("THIS IS INTENTIONAL RESET, NO RAMDUMP EXPECTED")
# and the modem only comes back through remoteproc crash recovery.  On this
# stick the request actually happens on most boots (MCFG asks for a restart
# during modem init), so the image ships ssreqd: it answers the request and
# restarts the modem itself, cleanly.
#
# ssreqd is a single self-contained C file using raw AF_QIPCRTR sockets (no
# libqrtr/python dependency), source in src/ssreqd/ssreqd.c, systemd unit is
# installed by scripts/setup.sh.
#
# Environment:
#   CHROOT     rootfs chroot (default: ./rootfs, from debootstrap.sh)
set -euo pipefail

CHROOT=${CHROOT:-$(pwd)/rootfs}
HERE=$(cd "$(dirname "$0")/.." && pwd)
SRC="${HERE}/src/ssreqd/ssreqd.c"

if [ ! -x "${CHROOT}/usr/bin/dpkg" ]; then
    echo "build_ssreqd: no chroot at ${CHROOT} (run scripts/debootstrap.sh first)" >&2
    exit 1
fi
[ -f "${SRC}" ] || { echo "build_ssreqd: missing ${SRC}" >&2; exit 1; }

# qemu handling, same as scripts/build_awg_tools.sh
if QEMU_STATIC=$(command -v qemu-aarch64-static); then
    QEMU=qemu-aarch64-static
elif [ -x "${CHROOT}/usr/bin/qemu-aarch64-static" ]; then
    QEMU=qemu-aarch64-static
elif [ ! -e /proc/sys/fs/binfmt_misc/qemu-aarch64 ]; then
    echo "build_ssreqd: no qemu-aarch64-static and no binfmt_misc handler for arm64" >&2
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

SRC_IN=/tmp/ssreqd-build
rm -rf "${CHROOT}${SRC_IN}"
mkdir -p "${CHROOT}${SRC_IN}"
cp "${SRC}" "${CHROOT}${SRC_IN}/ssreqd.c"

# gcc is installed inside the chroot only for this step; the package snapshot
# taken first keeps the purge below exact (same approach as build_gt.sh /
# build_awg_tools.sh).
chroot_run "set -e
    dpkg-query -W -f='\${Package}\n' | sort > /tmp/ssreqd.pkgs.before
    apt-get update -qqy
    apt-get install -qqy --no-install-recommends gcc libc6-dev > /dev/null
    cc -O2 -Wall -Wextra -Werror -static -o ${SRC_IN}/ssreqd ${SRC_IN}/ssreqd.c
    ${SRC_IN}/ssreqd -h
"

sh "${HERE}/scripts/check-glibc.sh" "${CHROOT}" "${CHROOT}${SRC_IN}/ssreqd" || true

install -m 0755 "${CHROOT}${SRC_IN}/ssreqd" "${CHROOT}/usr/sbin/ssreqd"

# purge everything this step pulled in (static build: no runtime deps left)
chroot_run "set -e
    dpkg-query -W -f='\${Package}\n' | sort > /tmp/ssreqd.pkgs.after
    comm -13 /tmp/ssreqd.pkgs.before /tmp/ssreqd.pkgs.after > /tmp/ssreqd.pkgs.purge || true
    if [ -s /tmp/ssreqd.pkgs.purge ]; then apt-get purge -qqy \$(cat /tmp/ssreqd.pkgs.purge); fi
    apt-get autoremove --purge -qqy
    apt-get clean
    rm -rf /var/lib/apt/lists/* /tmp/ssreqd.pkgs.* ${SRC_IN}
"

echo "build_ssreqd: installed /usr/sbin/ssreqd into the rootfs"
