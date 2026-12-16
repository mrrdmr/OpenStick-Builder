#!/bin/sh -e
# Refuse to ship a binary that needs a newer glibc than the target rootfs has.
#
# Why this exists: scripts/build_modemmanager.sh used to cross-compile on the
# build runner, and the linker quietly took the runner's libc instead of the
# one in the arm64 chroot. The result linked against the runner's newer glibc
# while the image shipped Debian stable's older one, so /usr/sbin/ModemManager
# died on start with
#   version `GLIBC_2.42' not found (required by /usr/sbin/ModemManager)
# and the image had no working ModemManager at all. Nothing in the build caught
# it, because a cross-compiled binary cannot be run on the runner.
#
# usage: scripts/check-glibc.sh <chroot> <binary> [binary...]
#
# The chroot is the arm64 rootfs the image is built from (Debian stable, see
# scripts/debootstrap.sh); its libc version is the ceiling, whatever glibc the
# stable release currently ships. Nothing is hardcoded, so the check keeps
# matching stable when stable moves to a new Debian release. Exits non-zero,
# listing what is too new, if any binary needs more.

if [ $# -lt 2 ]; then
    echo "usage: $0 <chroot> <binary> [binary...]" >&2
    exit 2
fi

CHROOT=${1%/}
shift

libc=
for p in lib/aarch64-linux-gnu/libc.so.6 usr/lib/aarch64-linux-gnu/libc.so.6 \
         lib64/libc.so.6 usr/lib/libc.so.6 lib/libc.so.6; do
    if [ -f "${CHROOT}/${p}" ]; then
        libc="${CHROOT}/${p}"
        break
    fi
done
if [ -z "$libc" ]; then
    echo "check-glibc: cannot find libc.so.6 under ${CHROOT}" >&2
    exit 2
fi

have=$(strings "$libc" | sed -n 's/.*release version \([0-9][0-9.]*\).*/\1/p' | head -1)
if [ -z "$have" ]; then
    echo "check-glibc: cannot read the glibc version from ${libc}" >&2
    exit 2
fi

echo "check-glibc: ${CHROOT} provides glibc ${have}"

fail=0
for bin in "$@"; do
    if [ ! -f "$bin" ]; then
        echo "check-glibc: no such file: ${bin}" >&2
        fail=1
        continue
    fi
    need=$(readelf -V "$bin" 2>/dev/null | grep -oE 'GLIBC_[0-9]+\.[0-9]+' |
           sed 's/^GLIBC_//' | sort -V | tail -1)
    if [ -z "$need" ]; then
        echo "check-glibc: ${bin}: no GLIBC symbols found, skipping"
        continue
    fi
    # the newest of (what we have, what is needed) must be what we have
    newest=$(printf '%s\n%s\n' "$have" "$need" | sort -V | tail -1)
    if [ "$newest" = "$have" ]; then
        echo "check-glibc: OK    ${bin} needs ${need} <= ${have}"
    else
        echo "check-glibc: FAIL  ${bin} needs ${need} > ${have} (image libc)" >&2
        fail=1
    fi
done

if [ "$fail" -ne 0 ]; then
    echo "check-glibc: refusing to ship binaries that cannot run on the target" >&2
    exit 1
fi
