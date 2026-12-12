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

# create full_emmc.bin from gpt_both0.bin and firmware/boot/rootfs images
if [ -f "firmware/gpt_both0.bin" ]; then
    python3 -c '
import struct
from pathlib import Path

gpt_both = Path("firmware/gpt_both0.bin").read_bytes()
assert len(gpt_both) >= 34 * 512, "gpt_both0.bin is smaller than primary GPT (34 sectors)"
assert gpt_both[512:520] == b"EFI PART", "Invalid GPT signature in gpt_both0.bin"

backup_lba = struct.unpack_from("<Q", gpt_both, 512 + 32)[0]
total_sectors = backup_lba + 1
total_bytes = total_sectors * 512
part_lba, num_entries, entry_size = struct.unpack_from("<QII", gpt_both, 512 + 72)

sources = {
    "sbl1": Path("firmware/sbl1.mbn"),
    "rpm": Path("firmware/rpm.mbn"),
    "tz": Path("firmware/tz.mbn"),
    "hyp": Path("files/hyp.mbn"),
    "aboot": Path("files/aboot.mbn"),
    "boot": Path("boot.raw"),
    "rootfs": Path("rootfs.raw"),
}

out_path = Path("files/full_emmc.bin")
with open(out_path, "wb") as f:
    f.seek(total_bytes - 1)
    f.write(b"\x00")

    # Primary GPT (LBA 0..33)
    f.seek(0)
    f.write(gpt_both[:34 * 512])

    # Backup GPT (last 33 sectors)
    if len(gpt_both) >= 67 * 512:
        f.seek((total_sectors - 33) * 512)
        f.write(gpt_both[34 * 512 : 67 * 512])

    entries = gpt_both[part_lba * 512 : part_lba * 512 + num_entries * entry_size]
    for i in range(num_entries):
        e = entries[i * entry_size : (i + 1) * entry_size]
        if e[:16] == b"\x00" * 16:
            continue
        start_lba, end_lba = struct.unpack_from("<QQ", e, 32)
        name = e[56:128].decode("utf-16le", errors="ignore").split("\x00")[0].strip()

        src_file = sources.get(name)
        if src_file and src_file.exists():
            data = src_file.read_bytes()
            slot_bytes = (end_lba - start_lba + 1) * 512
            assert len(data) <= slot_bytes, f"{name}: size {len(data)} exceeds slot {slot_bytes}"
            f.seek(start_lba * 512)
            f.write(data)
            print(f"[+] Wrote {name} -> LBA {start_lba} ({len(data)} / {slot_bytes} bytes)")

print(f"[+] Created {out_path} ({total_bytes} bytes)")
'
fi
