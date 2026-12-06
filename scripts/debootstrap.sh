#!/bin/sh -e

CHROOT=${CHROOT=$(pwd)/rootfs}
RELEASE=${RELEASE=stable}
HOST_NAME=${HOST_NAME=openstick-debian}

# Kernel: latest release of https://github.com/mrrdmr/linux-MSM8916
# Set KERNEL_VERSION (e.g. 7.3.8-r0) to pin a specific release instead of using the latest one
KERNEL_REPO=${KERNEL_REPO:-mrrdmr/linux-MSM8916}
KERNEL_URL_BASE=${KERNEL_URL_BASE:-https://github.com/${KERNEL_REPO}/releases/download}
KERNEL_VERSION=${KERNEL_VERSION:-}
KERNEL_FALLBACK_VERSION=${KERNEL_FALLBACK_VERSION:-7.3.8-r0}

rm -rf ${CHROOT}

debootstrap --foreign --arch arm64 \
    --keyring /usr/share/keyrings/debian-archive-keyring.gpg ${RELEASE} ${CHROOT}

# QEMU user mode for the foreign arm64 chroot: copy the static emulator when the
# distribution provides it, otherwise (e.g. Ubuntu >= 25.10 ships only a static-PIE
# qemu-user registered through binfmt_misc) rely on the kernel binfmt_misc handler
QEMU=
if QEMU_STATIC=$(command -v qemu-aarch64-static); then
    cp ${QEMU_STATIC} ${CHROOT}/usr/bin
    QEMU=qemu-aarch64-static
else
    systemd-binfmt 2>/dev/null || true
    if [ ! -e /proc/sys/fs/binfmt_misc/qemu-aarch64 ]; then
        echo "qemu-aarch64-static not found and no binfmt_misc handler for arm64 - install qemu-user-static or qemu-user-binfmt"
        exit 1
    fi
fi

chroot ${CHROOT} ${QEMU} /bin/bash /debootstrap/debootstrap --second-stage

cat << EOF > ${CHROOT}/etc/apt/sources.list
deb http://deb.debian.org/debian ${RELEASE} main contrib non-free-firmware
deb http://deb.debian.org/debian-security/ ${RELEASE}-security main contrib non-free-firmware
deb http://deb.debian.org/debian ${RELEASE}-updates main contrib non-free-firmware
EOF

mount -t proc proc ${CHROOT}/proc/
mount -t sysfs sys ${CHROOT}/sys/
mount -o bind /dev/ ${CHROOT}/dev/
mount -o bind /dev/pts/ ${CHROOT}/dev/pts/
mount -o bind /run ${CHROOT}/run/

cp scripts/setup.sh ${CHROOT}
chroot ${CHROOT} ${QEMU} /bin/sh -c /setup.sh

# cleanup
for a in proc sys dev/pts dev run; do
    umount ${CHROOT}/${a}
done;

rm -f ${CHROOT}/setup.sh
echo -n > ${CHROOT}/root/.bash_history

echo ${HOST_NAME} > ${CHROOT}/etc/hostname
sed -i "/localhost/ s/$/ ${HOST_NAME}/" ${CHROOT}/etc/hosts

# setup systemd services
cp -a configs/system/* ${CHROOT}/etc/systemd/system

cp -a scripts/msm-firmware-loader.sh ${CHROOT}/usr/sbin

# setup NetworkManager
cp configs/*.nmconnection ${CHROOT}/etc/NetworkManager/system-connections
chmod 0600 ${CHROOT}/etc/NetworkManager/system-connections/*
sed -i '/\[main\]/a dns=dnsmasq' ${CHROOT}/etc/NetworkManager/NetworkManager.conf

# enable autoconnect for usb0
cat << EOF > ${CHROOT}/etc/udev/rules.d/99-nm-usb0.rules
SUBSYSTEM=="net", ACTION=="add|change|move", ENV{DEVTYPE}=="gadget", ENV{NM_UNMANAGED}="0"
EOF

# install kernel
if [ -z "${KERNEL_VERSION}" ]; then
    KERNEL_VERSION=$(wget -qO - "https://api.github.com/repos/${KERNEL_REPO}/releases/latest" \
        | grep -o '"tag_name": *"[^"]*"' | head -n 1 | cut -d '"' -f 4 | sed 's/^v//')
fi
if [ -z "${KERNEL_VERSION}" ]; then
    echo "Could not determine the latest kernel release, falling back to ${KERNEL_FALLBACK_VERSION}"
    KERNEL_VERSION=${KERNEL_FALLBACK_VERSION}
fi

echo "Installing kernel ${KERNEL_VERSION}"
wget -O - "${KERNEL_URL_BASE}/v${KERNEL_VERSION}/linux-postmarketos-qcom-msm8916-${KERNEL_VERSION}.apk" \
    | tar xkzf - -C ${CHROOT} --exclude=.PKGINFO --exclude=.SIGN* 2>/dev/null

mkdir -p ${CHROOT}/boot/extlinux
cp configs/extlinux.conf ${CHROOT}/boot/extlinux

# copy custom dtb's
cp dtbs/* ${CHROOT}/boot/dtbs/qcom

# create missing directory
mkdir -p ${CHROOT}/lib/firmware/msm-firmware-loader

# update fstab
echo "PARTUUID=80780b1d-0fe1-27d3-23e4-9244e62f8c46\t/boot\text2\tdefaults\t0 2" > ${CHROOT}/etc/fstab

# backup rootfs
tar cpzf rootfs.tgz --exclude="usr/bin/qemu-aarch64-static" -C rootfs .
