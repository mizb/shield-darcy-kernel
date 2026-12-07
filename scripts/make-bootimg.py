#!/usr/bin/env python3
"""
Pure Python Android Boot Image v1 packer for NVIDIA SHIELD TV 2017 (darcy).
Matches NVIDIA 9.1.1 recovery.img / omarchy-shield BOOTIMG_ARGS exactly,
with zero external mkbootimg/android-tools dependencies.
"""
import argparse
import hashlib
import os
import struct
import sys

BOOTIMG_MAX_SIZE = 0x1980000  # 25.5 MiB (LNX / SOS partition size)
PAGESIZE = 2048
KERNEL_ADDR = 0x00991680
RAMDISK_ADDR = 0x01989680
SECOND_ADDR = 0x00F00000
TAGS_ADDR = 0x00989780
HEADER_VERSION = 1
# os_version=11.0.0, os_patch_level=2022-04 -> ((11<<14)|(0<<7)|0)<<11 | ((2022-2000)<<4)|4
OS_VERSION = (((11 << 14) | (0 << 7) | 0) << 11) | (((2022 - 2000) << 4) | 4)
HEADER_SIZE_V1 = 1648


def pad(data, page=PAGESIZE):
    rem = len(data) % page
    return data if rem == 0 else data + b"\x00" * (page - rem)


def build_bootimg(kernel_bytes, ramdisk_bytes, cmdline=""):
    sha = hashlib.sha1()
    sha.update(kernel_bytes)
    sha.update(struct.pack("<I", len(kernel_bytes)))
    sha.update(ramdisk_bytes)
    sha.update(struct.pack("<I", len(ramdisk_bytes)))
    sha.update(b"")
    sha.update(struct.pack("<I", 0))
    sha.update(b"")
    sha.update(struct.pack("<I", 0))
    img_id = sha.digest() + b"\x00" * 12

    cmd_b = cmdline.encode("ascii")
    if len(cmd_b) >= 512:
        raise ValueError("cmdline too long")
    cmd_padded = cmd_b + b"\x00" * (512 - len(cmd_b))

    hdr = struct.pack(
        "<8s10I16s512s32s1024sIQI",
        b"ANDROID!",
        len(kernel_bytes),
        KERNEL_ADDR,
        len(ramdisk_bytes),
        RAMDISK_ADDR,
        0,
        SECOND_ADDR,
        TAGS_ADDR,
        PAGESIZE,
        HEADER_VERSION,
        OS_VERSION,
        b"\x00" * 16,
        cmd_padded,
        img_id,
        b"\x00" * 1024,
        0,  # recovery_dtbo_size
        0,  # recovery_dtbo_offset
        HEADER_SIZE_V1,
    )
    assert len(hdr) == HEADER_SIZE_V1, f"unexpected header size {len(hdr)}"
    img = pad(hdr) + pad(kernel_bytes) + (pad(ramdisk_bytes) if ramdisk_bytes else b"")
    if len(img) > BOOTIMG_MAX_SIZE:
        raise RuntimeError(f"boot image {len(img)} exceeds max {BOOTIMG_MAX_SIZE} bytes")
    return img


def main():
    ap = argparse.ArgumentParser(description="Pack NVIDIA SHIELD TV 2017 (darcy) Android boot.img v1")
    ap.add_argument("--kernel", required=True, help="Gzipped U-Boot binary (u-boot-dtb.bin.gz)")
    ap.add_argument("--ramdisk", required=True, help="FIT payload (.itb)")
    ap.add_argument("--output", required=True, help="Output boot.img path")
    ap.add_argument("--cmdline", default="", help="Optional bootimg header cmdline (usually empty)")
    args = ap.parse_args()

    k = open(args.kernel, "rb").read()
    r = open(args.ramdisk, "rb").read()
    if k[:2] != b"\x1f\x8b":
        print("ERROR: --kernel must be gzipped u-boot-dtb.bin.gz (cboot requirement)", file=sys.stderr)
        sys.exit(1)
    if r[:4] != b"\xd0\x0d\xfe\xed":
        print("ERROR: --ramdisk must be a valid FIT/FDT image (magic 0xd00dfeed)", file=sys.stderr)
        sys.exit(1)

    img = build_bootimg(k, r, args.cmdline)
    os.makedirs(os.path.dirname(os.path.abspath(args.output)), exist_ok=True)
    with open(args.output, "wb") as fh:
        fh.write(img)
    h = hashlib.sha256(img).hexdigest()
    print(f"Wrote {args.output}: {len(img)} bytes (kernel={len(k)}, ramdisk={len(r)}, sha256={h})")


if __name__ == "__main__":
    main()
