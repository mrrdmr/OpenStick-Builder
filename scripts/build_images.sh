#!/bin/sh -e

CHROOT=${CHROOT=$(pwd)/rootfs}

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

# install gt
cp -a dist/* mnt

umount mnt

# create sparse android images 
img2simg rootfs.raw files/rootfs.bin
img2simg boot.raw files/boot.bin

# create full_emmc.bin from gpt_both0.bin without Python
if [ -f "firmware/gpt_both0.bin" ]; then
    GPT_FILE="firmware/gpt_both0.bin"
    FULL_IMG="files/full_emmc.bin"

    # Проверяем подпись "EFI PART" (hex: 45 46 49 20 50 41 52 54) на смещении 512 байт
    SIG=$(dd if="$GPT_FILE" bs=1 skip=512 count=8 2>/dev/null | od -An -tx1 | tr -d ' \n')
    if [ "$SIG" != "4546492050415254" ]; then
        echo "Invalid GPT signature in $GPT_FILE" >&2
        exit 1
    fi

    # Читаем little-endian uint64 backup_lba со смещения 544 (512 + 32)
    BACKUP_LBA=$(dd if="$GPT_FILE" bs=1 skip=544 count=8 2>/dev/null | od -An -tu8 | tr -d ' \n')
    TOTAL_SECTORS=$((BACKUP_LBA + 1))
    TOTAL_BYTES=$((TOTAL_SECTORS * 512))

    rm -f "$FULL_IMG"
    truncate -s "$TOTAL_BYTES" "$FULL_IMG"

    # Primary GPT (34 сектора) и Backup GPT (33 сектора в конце образа)
    dd if="$GPT_FILE" of="$FULL_IMG" bs=512 count=34 conv=notrunc status=none
    if [ "$(wc -c < "$GPT_FILE")" -ge $((67 * 512)) ]; then
        BACKUP_START=$((TOTAL_SECTORS - 33))
        dd if="$GPT_FILE" of="$FULL_IMG" bs=512 skip=34 seek="$BACKUP_START" count=33 conv=notrunc status=none
    fi

    # Вспомогательная функция: читает start_lba и end_lba (по 8 байт little-endian)
    # из записи GPT на смещении ENTRY_OFFSET и пишет файл в этот слот
    write_gpt_slot() {
        PART_NAME="$1"
        SRC_FILE="$2"
        ENTRY_OFFSET="$3"

        [ -f "$SRC_FILE" ] || return 0

        START_LBA=$(dd if="$GPT_FILE" bs=1 skip="$((ENTRY_OFFSET + 32))" count=8 2>/dev/null | od -An -tu8 | tr -d ' \n')
        END_LBA=$(dd if="$GPT_FILE" bs=1 skip="$((ENTRY_OFFSET + 40))" count=8 2>/dev/null | od -An -tu8 | tr -d ' \n')

        SLOT_SECTORS=$((END_LBA - START_LBA + 1))
        SLOT_BYTES=$((SLOT_SECTORS * 512))
        SRC_BYTES=$(wc -c < "$SRC_FILE")

        if [ "$SRC_BYTES" -gt "$SLOT_BYTES" ]; then
            echo "$PART_NAME: size $SRC_BYTES exceeds slot $SLOT_BYTES" >&2
            exit 1
        fi

        dd if="$SRC_FILE" of="$FULL_IMG" bs=512 seek="$START_LBA" conv=notrunc status=none
        echo "[+] Wrote $PART_NAME -> LBA $START_LBA ($SRC_BYTES / $SLOT_BYTES bytes)"
    }

    # Парсим массив записей GPT (обычно со смещения 1024 = LBA 2, 128 записей по 128 байт)
    PART_LBA=$(dd if="$GPT_FILE" bs=1 skip=584 count=8 2>/dev/null | od -An -tu8 | tr -d ' \n')
    NUM_ENTRIES=$(dd if="$GPT_FILE" bs=1 skip=592 count=4 2>/dev/null | od -An -tu4 | tr -d ' \n')
    ENTRY_SIZE=$(dd if="$GPT_FILE" bs=1 skip=596 count=4 2>/dev/null | od -An -tu4 | tr -d ' \n')
    TABLE_OFFSET=$((PART_LBA * 512))

    idx=0
    while [ "$idx" -lt "$NUM_ENTRIES" ]; do
        OFF=$((TABLE_OFFSET + idx * ENTRY_SIZE))
        # Имя раздела в UTF-16LE лежит по смещению +56 (72 байта)
        NAME=$(dd if="$GPT_FILE" bs=1 skip="$((OFF + 56))" count=72 2>/dev/null | iconv -f UTF-16LE -t UTF-8 2>/dev/null | tr -d '\0' | xargs)
        case "$NAME" in
            sbl1)   write_gpt_slot "sbl1"   "firmware/sbl1.mbn" "$OFF" ;;
            rpm)    write_gpt_slot "rpm"    "firmware/rpm.mbn"  "$OFF" ;;
            tz)     write_gpt_slot "tz"     "firmware/tz.mbn"   "$OFF" ;;
            hyp)    write_gpt_slot "hyp"    "files/hyp.mbn"     "$OFF" ;;
            aboot)  write_gpt_slot "aboot"  "files/aboot.mbn"   "$OFF" ;;
            boot)   write_gpt_slot "boot"   "boot.raw"          "$OFF" ;;
            rootfs) write_gpt_slot "rootfs" "rootfs.raw"        "$OFF" ;;
        esac
        idx=$((idx + 1))
    done

    echo "[+] Created $FULL_IMG ($TOTAL_BYTES bytes)"
fi
