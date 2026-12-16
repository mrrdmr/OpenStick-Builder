#!/bin/sh -e

CHROOT=${CHROOT:-$(pwd)/rootfs}

# Build rootfs.tgz from the chroot here, right before it is turned into images:
# the ModemManager and AmneziaWG build steps install modemmanager-openstick and
# amneziawg-tools into ${CHROOT} after debootstrap.sh has finished, so a
# tarball created by debootstrap.sh would be missing those packages.
for f in usr/sbin/ModemManager usr/bin/awg usr/bin/awg-quick; do
    if [ ! -e "${CHROOT}/${f}" ]; then
        echo "build_images: ${f} is missing from ${CHROOT}; the ModemManager/AmneziaWG build steps did not install into the rootfs" >&2
        exit 1
    fi
done

# The build steps clean their toolchains and the apt caches out of the chroot;
# fail loudly if any of that is back, it adds hundreds of MiB to the image.
if [ -n "$(ls -A "${CHROOT}/var/lib/apt/lists" 2>/dev/null)" ] || [ -e "${CHROOT}/usr/bin/gcc" ]; then
    echo "build_images: build leftovers in ${CHROOT} (apt lists or gcc present)" >&2
    exit 1
fi

rm -f rootfs.tgz
tar -czpf rootfs.tgz -C "${CHROOT}" .

#package rootfs
rm -f rootfs.raw boot.raw
mkdir -p files mnt

# create boot
truncate -s 67108864 boot.raw
mkfs.ext2 boot.raw
mount boot.raw mnt
tar xf rootfs.tgz -C mnt ./boot --exclude='./boot/linux.efi' --strip-components=2
umount mnt

# create root img
truncate -s 1610612736 rootfs.raw
mkfs.ext4 rootfs.raw
mount rootfs.raw mnt
tar xpf rootfs.tgz -C mnt --exclude='./boot/*' --exclude='./root/*' --exclude='./dev/*'

# install gt (the ModemManager and AmneziaWG tools are already in the rootfs as
# packages, installed into the chroot by their build scripts)
cp -a dist/* mnt

umount mnt

# create sparse android images 
img2simg rootfs.raw files/rootfs.bin
img2simg boot.raw files/boot.bin

# create the full emmc image used by edl and openstick-installer
# (not files/gpt_both0.bin, that one is only for 'fastboot flash partition')
sh -e scripts/build_full_emmc.sh
