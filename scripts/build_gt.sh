#!/bin/sh -e

CHROOT=${CHROOT=$(pwd)/rootfs}
SRCDIR=$(pwd)/src

# QEMU user mode: the static emulator is copied into the chroot when the distribution
# provides it, otherwise the arm64 binaries run through the binfmt_misc handler (see debootstrap.sh)
QEMU=
if [ -x ${CHROOT}/usr/bin/qemu-aarch64-static ]; then
    QEMU=qemu-aarch64-static
fi

# install gt dependencies
chroot ${CHROOT} ${QEMU} /bin/sh \
    -c " apt update; apt install libconfig-dev -y"

# build and install gt
(
cd src/libusbgx/
autoreconf -i
)

mkdir -p build
(
cd build
PKG_CONFIG_PATH=${CHROOT}/usr/lib/aarch64-linux-gnu/pkgconfig \
    ${SRCDIR}/libusbgx/configure \
        --host aarch64-linux-gnu \
        --prefix=/usr \
        --with-sysroot=${CHROOT}
)
make -C build DESTDIR=$(pwd)/dist CFLAGS="--sysroot=${CHROOT}" install
make -C build CFLAGS="--sysroot=${CHROOT}" install

rm -rf build/*
# gt declares cmake_minimum_required(VERSION 2.8); CMake >= 4 refuses such projects unless the
# policy version minimum is set explicitly (older CMake versions simply ignore this variable)
PKG_CONFIG_PATH=${CHROOT}/usr/lib/pkgconfig:${CHROOT}/usr/lib/aarch64-linux-gnu/pkgconfig \
    cmake -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
        -DCMAKE_INSTALL_PREFIX=/usr \
        -DCMAKE_CXX_COMPILER=aarch64-linux-gnu-g++ \
        -DCMAKE_C_COMPILER=aarch64-linux-gnu-gcc \
        -DCMAKE_C_FLAGS=-I$(pwd)/dist/usr/include \
        -DCMAKE_C_FLAGS=-L$(pwd)/dist/usr/lib \
        -DCMAKE_FIND_ROOT_PATH_MODE_PROGRAM=NEVER \
        -DCMAKE_SYSROOT=${CHROOT} \
        -DCMAKE_SYSTEM_PROCESSOR=aarch64 \
        -S ${SRCDIR}/gt/source \
        -B build

make -C build DESTDIR=$(pwd)/dist install

rm -rf dist/usr/share dist/usr/lib/cmake dist/usr/lib/pkgconfig \
    dist/usr/lib/*a dist/usr/bin/ga* dist/usr/bin/s* dist/usr/include

cp -a configs/templates dist/etc/gt

# Same guard as for ModemManager: gt is cross-compiled too, so nothing on the
# runner can execute it.  Fail the build if it needs a newer glibc than the image
# has, instead of shipping a binary that cannot start.
sh "$(cd "$(dirname "$0")" && pwd)/check-glibc.sh" "${CHROOT}" dist/usr/bin/gt
