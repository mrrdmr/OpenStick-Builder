#!/bin/sh -e
# Install the OpenStick firmware package into the rootfs chroot:
#   firmware-msm8916-openstick — Venus video codec firmware
#   (https://github.com/mrrdmr/linux-MSM8916 releases).  The WCNSS WLAN NV
#   calibration is not part of the package: msm-firmware-loader links the
#   board's own copy from the persist partition.
#
# The package is installed with dpkg inside the chroot, so dpkg's database
# records it and a later firmware update on the device is a plain
# 'dpkg -i'. Nothing here touches the kernel firmware partitions: modem and
# WCNSS boot firmware are loaded from the device by msm-firmware-loader.
#
# Environment:
#   FIRMWARE_TAG   release tag of mrrdmr/linux-MSM8916 (default: 0.01)
#   FIRMWARE_DEB   package file name inside that release
#                  (default: firmware-msm8916-openstick_1.0_all.deb)
#   FIRMWARE_URL   full URL override (skips tag resolution)
#   CHROOT         rootfs chroot (default: ./rootfs, from debootstrap.sh)

CHROOT=${CHROOT:-$(pwd)/rootfs}
FIRMWARE_REPO=${FIRMWARE_REPO:-mrrdmr/linux-MSM8916}
FIRMWARE_TAG=${FIRMWARE_TAG:-0.01}
FIRMWARE_DEB=${FIRMWARE_DEB:-firmware-msm8916-openstick_1.0_all.deb}

if [ ! -x "${CHROOT}/usr/bin/dpkg" ]; then
    echo "install_firmware: no chroot at ${CHROOT} (run scripts/debootstrap.sh first)" >&2
    exit 1
fi

if QEMU_STATIC=$(command -v qemu-aarch64-static); then
    QEMU=qemu-aarch64-static
elif [ -x "${CHROOT}/usr/bin/qemu-aarch64-static" ]; then
    QEMU=qemu-aarch64-static
elif [ ! -e /proc/sys/fs/binfmt_misc/qemu-aarch64 ]; then
    echo "install_firmware: no qemu-aarch64-static and no binfmt_misc handler for arm64" >&2
    exit 1
else
    QEMU=
fi

FIRMWARE_URL=${FIRMWARE_URL:-https://github.com/${FIRMWARE_REPO}/releases/download/${FIRMWARE_TAG}/${FIRMWARE_DEB}}
echo "install_firmware: ${FIRMWARE_URL}"
wget -q -O "/tmp/${FIRMWARE_DEB}" "${FIRMWARE_URL}"

# Unpack the control information to check what we got before installing
echo "install_firmware: $(dpkg-deb -f "/tmp/${FIRMWARE_DEB}" Package) $(dpkg-deb -f "/tmp/${FIRMWARE_DEB}" Version)"
case "$(dpkg-deb -f "/tmp/${FIRMWARE_DEB}" Package)" in
    firmware-msm8916-openstick) ;;
    *) echo "install_firmware: unexpected package in ${FIRMWARE_DEB}" >&2; exit 1 ;;
esac

# dpkg -i inside the chroot: Architecture: all, no scripts that need a
# running system, so this is safe under qemu.
cp "/tmp/${FIRMWARE_DEB}" "${CHROOT}/tmp/"
chroot "${CHROOT}" ${QEMU} /usr/bin/dpkg -i "/tmp/${FIRMWARE_DEB}"
rm -f "${CHROOT}/tmp/${FIRMWARE_DEB}" "/tmp/${FIRMWARE_DEB}"

chroot "${CHROOT}" ${QEMU} /usr/bin/dpkg-query -W -f='${Package} ${Version} ${Status}\n' firmware-msm8916-openstick
for f in usr/lib/firmware/qcom/venus-1.8/venus.mbn \
         usr/lib/firmware/qcom/venus-1.8/venus.mdt; do
    [ -s "${CHROOT}/${f}" ] || { echo "install_firmware: ${f} missing after install" >&2; exit 1; }
done
echo "install_firmware: Venus firmware installed (WLAN NV comes from persist via msm-firmware-loader)"
