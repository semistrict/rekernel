#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
"""Generate the static compressed XFS v5 sparse template embedded by src/xfs.zig.

Creates a minimal 64 MiB XFS v5 (crc=1, reflink=0, 4 KiB blocks, 2 x 32 MiB AGs)
filesystem image via `mkfs.xfs`, verifies it with `xfs_repair -n` if available,
extracts all non-zero 4 KiB blocks into an `RKXFS001` sparse container, and
zlib-compresses it to `src/xfs_template.bin` (~1.8 KiB).

The resulting template is materialized on macOS and Linux in pure Zig with zero
runtime `xfsprogs` dependency; the Linux 7.3 guest kernel grows it online to
the target block device size via `XFS_IOC_FSGROWFSDATA`.
"""

import argparse
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import zlib
from pathlib import Path

MAGIC = b"RKXFS001"
VERSION = 1
BLOCK_SIZE = 4096
DEFAULT_TEMPLATE_UUID = "52454b45-524e-454c-8000-584653355450"
XFS_SB_MAGIC = 0x58465342
XLOG_HEADER_MAGIC = 0xFEEDBABE


def _make_crc32c_table():
    tbl = []
    for i in range(256):
        c = i
        for _ in range(8):
            c = (c >> 1) ^ 0x82F63B78 if (c & 1) else (c >> 1)
        tbl.append(c)
    return tbl


_CRC32C_TBL = _make_crc32c_table()


def crc32c(data: bytes) -> int:
    c = 0xFFFFFFFF
    for b in data:
        c = _CRC32C_TBL[(c ^ b) & 0xFF] ^ (c >> 8)
    return c ^ 0xFFFFFFFF


def xfs_verify_crc(buf: bytes, crc_off: int) -> None:
    stored = struct.unpack_from("<I", buf, crc_off)[0]
    tmp = bytearray(buf)
    tmp[crc_off : crc_off + 4] = b"\x00\x00\x00\x00"
    calc = crc32c(tmp)
    if stored != calc:
        raise RuntimeError(
            f"CRC32C mismatch at offset {crc_off}: stored=0x{stored:08x} calc=0x{calc:08x}"
        )


def find_tool(name: str) -> str | None:
    p = shutil.which(name)
    if p:
        return p
    for d in ("/sbin", "/usr/sbin", "/opt/homebrew/sbin", "/usr/local/sbin"):
        cand = os.path.join(d, name)
        if os.path.isfile(cand) and os.access(cand, os.X_OK):
            return cand
    return None


def main() -> int:
    repo_root = Path(__file__).resolve().parent.parent
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument(
        "-o",
        "--output",
        type=Path,
        default=repo_root / "src" / "xfs_template.bin",
        help="Output compressed RKXFS001 template path (default: src/xfs_template.bin)",
    )
    ap.add_argument(
        "--size-mib",
        type=int,
        default=64,
        help="Template filesystem size in MiB (default: 64)",
    )
    ap.add_argument(
        "--agcount",
        type=int,
        default=2,
        help="Allocation group count (default: 2 -> 32 MiB AGs for 64 MiB)",
    )
    args = ap.parse_args()

    if args.size_mib < 32:
        raise SystemExit("--size-mib must be >= 32")
    if args.agcount < 2:
        raise SystemExit("--agcount must be >= 2")

    mkfs_xfs = find_tool("mkfs.xfs")
    if not mkfs_xfs:
        raise SystemExit("mkfs.xfs not found (install xfsprogs to regenerate the template)")

    with tempfile.TemporaryDirectory(prefix="rekernel-xfs-tpl-") as tmpdir:
        raw_img = Path(tmpdir) / "template.xfs"
        d_opt = f"file,name={raw_img},size={args.size_mib}m,agcount={args.agcount}"
        cmd = [
            mkfs_xfs,
            "-q",
            "-f",
            "-m",
            f"crc=1,reflink=0,uuid={DEFAULT_TEMPLATE_UUID}",
            "-b",
            f"size={BLOCK_SIZE}",
            "-d",
            d_opt,
        ]
        # xfsprogs >= 5.19 requires --unsupported for filesystems < 300 MiB.
        if args.size_mib < 300:
            cmd.insert(1, "--unsupported")
        res = subprocess.run(cmd, capture_output=True, text=True)
        if res.returncode != 0:
            # Fallback without --unsupported for older xfsprogs (< 5.19).
            if "--unsupported" in cmd:
                cmd.remove("--unsupported")
                res = subprocess.run(cmd, capture_output=True, text=True)
        if res.returncode != 0:
            sys.stderr.write(f"mkfs.xfs failed:\n{res.stdout}\n{res.stderr}\n")
            return 1

        xfs_repair = find_tool("xfs_repair")
        if xfs_repair:
            chk = subprocess.run([xfs_repair, "-n", str(raw_img)], capture_output=True, text=True)
            if chk.returncode != 0:
                sys.stderr.write(f"xfs_repair -n failed:\n{chk.stdout}\n{chk.stderr}\n")
                return 1

        data = raw_img.read_bytes()
        expected_bytes = args.size_mib * 1024 * 1024
        if len(data) != expected_bytes:
            raise RuntimeError(f"unexpected image size {len(data)} != {expected_bytes}")

        # Validate primary & backup superblocks and initial unmount log record.
        magic, bsize = struct.unpack_from(">II", data, 0)
        if magic != XFS_SB_MAGIC or bsize != BLOCK_SIZE:
            raise RuntimeError(f"unexpected superblock header magic=0x{magic:08x} bsize={bsize}")
        versionnum = struct.unpack_from(">H", data, 100)[0]
        if (versionnum & 0xF) != 5:
            raise RuntimeError(f"expected XFS v5 superblock, got versionnum=0x{versionnum:04x}")
        agblocks, agcount = struct.unpack_from(">II", data, 84)
        if agcount != args.agcount:
            raise RuntimeError(f"unexpected agcount {agcount} != {args.agcount}")
        for ag in range(agcount):
            sb_off = ag * agblocks * bsize
            sb = data[sb_off : sb_off + 512]
            if struct.unpack_from(">I", sb, 0)[0] != XFS_SB_MAGIC:
                raise RuntimeError(f"AG {ag} missing XFSB magic")
            xfs_verify_crc(sb, 224)

        logstart = struct.unpack_from(">Q", data, 48)[0]
        agblklog = data[124]
        log_blk = (logstart >> agblklog) * agblocks + (logstart & ((1 << agblklog) - 1))
        log_off = log_blk * bsize
        if struct.unpack_from(">I", data, log_off)[0] != XLOG_HEADER_MAGIC:
            raise RuntimeError(f"expected XFS log header magic at block {log_blk}")

        # Collect all non-zero 4 KiB blocks.
        blocks = []
        for off in range(0, len(data), BLOCK_SIZE):
            blk = data[off : off + BLOCK_SIZE]
            if any(blk):
                blocks.append((off // BLOCK_SIZE, blk))

        out_raw = bytearray()
        out_raw += struct.pack(
            "<8sIIQII",
            MAGIC,
            VERSION,
            BLOCK_SIZE,
            len(data),
            len(blocks),
            0,
        )
        for blk_idx, blk in blocks:
            out_raw += struct.pack("<Q", blk_idx)
            out_raw += blk

        compressed = zlib.compress(bytes(out_raw), level=9)
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_bytes(compressed)

        # Round-trip sanity check.
        assert zlib.decompress(args.output.read_bytes()) == bytes(out_raw)
        print(
            f"Generated {args.output}: {args.size_mib} MiB XFS v5 "
            f"({agcount} x {agblocks * bsize // (1024 * 1024)} MiB AGs, "
            f"{len(blocks)} non-zero 4 KiB blocks, "
            f"{len(out_raw)} B raw -> {len(compressed)} B zlib)"
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
