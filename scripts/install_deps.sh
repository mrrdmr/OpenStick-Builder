#!/bin/sh -e

apt update

# qemu-user-static was replaced by qemu-user-binfmt (static binaries dropped) in newer
# distributions (e.g. Ubuntu >= 25.10); the arm64 chroot then runs through binfmt_misc
if apt-cache policy qemu-user-static 2>/dev/null | grep -q 'Candidate: [0-9a-zA-Z]'; then
    QEMU_USER=qemu-user-static
else
    QEMU_USER=qemu-user-binfmt
fi

apt install -y \
    android-sdk-libsparse-utils \
    autoconf \
    automake \
    binutils \
    binfmt-support \
    cmake \
    debian-archive-keyring \
    debootstrap \
    device-tree-compiler \
    fdisk \
    g++-aarch64-linux-gnu \
    gcc-aarch64-linux-gnu \
    gcc-arm-none-eabi \
    libtool \
    make \
    patch \
    pkg-config \
    python3-cryptography \
    python3-pyasn1-modules \
    python3-pycryptodome \
    ${QEMU_USER} \
    unzip \
    wget 
