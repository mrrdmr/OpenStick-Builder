#!/bin/sh -e
# Build a complete raw eMMC image (out/openstick-full_emmc.bin) of the stick.
#
# This is what `edl wf` and Basistiy/openstick-installer expect: one file with a
# full GPT, the bootloaders, the boot partition and the rootfs. The installer
# additionally injects the calibration of the stick (fsc, fsg, modem, modemst1,
# modemst2, persist, sec) into the matching slots before flashing.
#
# files/gpt_both0.bin must NOT be used for this. It is a 67 sector fragment
# (34 primary + 32 partition entries + 1 backup header) of a 171 MiB template
# and is only valid for `fastboot flash partition`, where lk2nd rewrites the
# table for the real eMMC. Written as a raw image it leaves a GPT that points
# past the end of the data it describes.
#
# Run after build_images.sh, it reuses boot.raw and rootfs.raw from there.

OUT_DIR=${OUT_DIR:-out}
IMG=${IMG:-${OUT_DIR}/openstick-full_emmc.bin}

# Size of the image in 512 byte sectors. 7340032 = 3.5 GiB, which fits the 4 GB
# eMMC of the UFI001C (7434173 sectors) with ~46 MiB to spare. The image has to
# be smaller than the eMMC of the target: openstick-installer refuses an image
# whose last partition does not end before the device's own backup GPT.
SECTORS=${FULL_EMMC_SECTORS:-7340032}

# Fixed layout: starts, names and uuids are the same as in files/gpt_both0.bin,
# so the rootfs PARTUUID in configs/extlinux.conf stays valid and a stick
# flashed with the image keeps the partition names lk2nd and Linux expect.
FSC_LBA=4096
FSG_LBA=4098
MODEM_LBA=7170
MODEMST1_LBA=138242
MODEMST2_LBA=141314
PERSIST_LBA=144386
SEC_LBA=209922
HYP_LBA=209954
RPM_LBA=210978
SBL1_LBA=212002
TZ_LBA=213026
ABOOT_LBA=215074
BOOT_LBA=217122
BOOT_SECTORS=131072
ROOTFS_LBA=348194

LAST_LBA=$((SECTORS - 34))                  # 33 backup GPT sectors + header
ROOTFS_SECTORS=$((LAST_LBA - ROOTFS_LBA + 1))

for f in boot.raw rootfs.raw files/hyp.mbn files/aboot.mbn \
         files/rpm.mbn files/sbl1.mbn files/tz.mbn; do
    if [ ! -f "$f" ]; then
        echo "Missing $f, run scripts/build_hyp_aboot.sh, scripts/extract_fw.sh" >&2
        echo "and scripts/build_images.sh first." >&2
        exit 1
    fi
done

ROOTFS_BYTES=$(wc -c < rootfs.raw)
if [ "$((ROOTFS_SECTORS * 512))" -lt "$ROOTFS_BYTES" ]; then
    echo "SECTORS=$SECTORS is too small: the rootfs needs $(($ROOTFS_BYTES / 1024 / 1024)) MiB" >&2
    echo "at LBA $ROOTFS_LBA, which leaves room for $((ROOTFS_SECTORS * 512 / 1024 / 1024)) MiB." >&2
    exit 1
fi

mkdir -p "$OUT_DIR"
rm -f "$IMG"
truncate -s $((SECTORS * 512)) "$IMG"

echo "Creating $IMG: $SECTORS sectors ($((SECTORS * 512 / 1024 / 1024)) MiB), rootfs $((ROOTFS_SECTORS * 512 / 1024 / 1024)) MiB"

# partition table; rootfs gets everything up to the backup GPT
cat << EOF | sfdisk --quiet "$IMG"
label: gpt
label-id: DB708ACF-2E04-8DE2-BAFE-30C9B26444C5
unit: sectors
first-lba: 34
last-lba: ${LAST_LBA}
sector-size: 512

img1  : start=${FSC_LBA}, size=2, type=57B90A16-22C9-E33B-8F5D-0E81686A68CB, uuid=89BEF928-6B3F-432E-970E-46926F6BD579, name="fsc"
img2  : start=${FSG_LBA}, size=3072, type=638FF8E2-22C9-E33B-8F5D-0E81686A68CB, uuid=2B772340-E0F0-4A95-B652-27ADE619EF14, name="fsg"
img3  : start=${MODEM_LBA}, size=131072, type=EBD0A0A2-B9E5-4433-87C0-68B6B72699C7, uuid=709AEC75-FFB4-4218-9A2E-A38C9D689D6D, name="modem"
img4  : start=${MODEMST1_LBA}, size=3072, type=EBBEADAF-22C9-E33B-8F5D-0E81686A68CB, uuid=D747B414-92EA-4098-AA56-0ED0AAB1F6DC, name="modemst1"
img5  : start=${MODEMST2_LBA}, size=3072, type=0A288B1F-22C9-E33B-8F5D-0E81686A68CB, uuid=057F46B4-9F89-4AA4-9A60-1735B4E2DB4B, name="modemst2"
img6  : start=${PERSIST_LBA}, size=65536, type=6C95E238-E343-4BA8-B489-8681ED22AD0B, uuid=ACD4F30F-6A99-42B2-9262-A3FECEB2B46B, name="persist"
img7  : start=${SEC_LBA}, size=32, type=303E6AC3-AF15-4C54-9E9B-D9A8FBECF401, uuid=DD07C606-826C-4B5E-BE75-F5FCAA91E623, name="sec"
img8  : start=${HYP_LBA}, size=1024, type=E1A6A689-0C8D-4CC6-B4E8-55A4320FBD8A, uuid=CB49D0D3-C49B-4586-986C-BDADBF545FEF, name="hyp"
img9  : start=${RPM_LBA}, size=1024, type=098DF793-D712-413D-9D4E-89D711772228, uuid=B5154BA2-C18D-4A17-A8CD-97EEDC0BEF31, name="rpm"
img10 : start=${SBL1_LBA}, size=1024, type=DEA0BA2C-CBDD-4805-B4F9-F428251C3E98, uuid=B166535F-4B99-48F6-AA77-16F27669FD2F, name="sbl1"
img11 : start=${TZ_LBA}, size=2048, type=A053AA7F-40B8-4B1C-BA08-2F68AC71A4F4, uuid=A983B7C4-FC3A-4F88-823E-91D5DB06337F, name="tz"
img12 : start=${ABOOT_LBA}, size=2048, type=400FFDCD-22E0-47E7-9A23-F16ED9382388, uuid=22675009-60A3-401F-8D3F-44CD32ED394C, name="aboot"
img13 : start=${BOOT_LBA}, size=${BOOT_SECTORS}, type=20117F86-E985-4357-B9EE-374BC1D8487D, uuid=80780B1D-0FE1-27D3-23E4-9244E62F8C46, name="boot"
img14 : start=${ROOTFS_LBA}, size=${ROOTFS_SECTORS}, type=1B81E7E6-F50D-419B-A739-2AEEF8DA3335, uuid=A7AB80E8-E9D1-E8CD-F157-93F69B1D141E, name="rootfs"
EOF

# bootloaders, written straight into their slots
for part in hyp:files/hyp.mbn rpm:files/rpm.mbn sbl1:files/sbl1.mbn \
            tz:files/tz.mbn aboot:files/aboot.mbn; do
    name=${part%%:*}
    src=${part#*:}
    eval lba=\$$(echo "$name" | tr 'a-z' 'A-Z')_LBA
    dd if="$src" of="$IMG" bs=512 seek="$lba" conv=notrunc,sparse status=none
    echo "[+] $name: $(wc -c < "$src") bytes at LBA $lba"
done

# boot and rootfs through a loop device, so mkfs/resize2fs can address the slot
LOOP=""
cleanup_loop() {
    [ -n "$LOOP" ] && losetup -d "$LOOP" 2>/dev/null || true
}
trap cleanup_loop EXIT

attach() {
    dev=$(losetup -f --show -o "$1" --sizelimit "$2" "$IMG") || {
        echo "losetup failed, kernel loop devices are required" >&2
        exit 1
    }
    echo "$dev"
}

LOOP=$(attach $((BOOT_LBA * 512)) $((BOOT_SECTORS * 512)))
dd if=boot.raw of="$LOOP" bs=1M conv=fsync status=none
e2fsck -fn "$LOOP" > /dev/null
losetup -d "$LOOP"
LOOP=""
echo "[+] boot: $(wc -c < boot.raw) bytes at LBA $BOOT_LBA"

LOOP=$(attach $((ROOTFS_LBA * 512)) $((ROOTFS_SECTORS * 512)))
dd if=rootfs.raw of="$LOOP" bs=4M conv=fsync status=none
# grow the filesystem to the whole slot, so no resize is needed on the device
e2fsck -f -y "$LOOP" > /dev/null
resize2fs "$LOOP" > /dev/null
e2fsck -fn "$LOOP" > /dev/null
losetup -d "$LOOP"
LOOP=""
trap - EXIT
echo "[+] rootfs: $(wc -c < rootfs.raw) bytes at LBA $ROOTFS_LBA, filesystem grown to $((ROOTFS_SECTORS * 512 / 1024 / 1024)) MiB"

# verify the result the way a flasher reads it
if [ "$(dd if="$IMG" bs=1 skip=512 count=8 2> /dev/null)" != "EFI PART" ]; then
    echo "primary GPT signature is missing" >&2
    exit 1
fi
if [ "$(dd if="$IMG" bs=1 skip=$(((SECTORS - 1) * 512)) count=8 2> /dev/null)" != "EFI PART" ]; then
    echo "backup GPT signature is missing" >&2
    exit 1
fi
sfdisk --verify "$IMG" > /dev/null
sfdisk -d "$IMG" | sed 's/^/    /'

sha256sum "$IMG" > "${IMG}.sha256"
echo "[+] $(ls -lh "$IMG" | awk '{print $9, $5}'), sha256 $(cut -d' ' -f1 "${IMG}.sha256")"
echo "[+] Flash with: edl wf $IMG (or openstick-installer -> custom image)"
