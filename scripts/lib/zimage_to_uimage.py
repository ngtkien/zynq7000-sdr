#!/usr/bin/env python3
"""Wrap an ARM zImage in the legacy U-Boot uImage format.

This implements the small non-compressed kernel image case needed by the
Zynq boot flow, avoiding a host dependency on uboot-tools/mkimage.
"""

import argparse
import os
import struct
import sys
import time
import zlib
from pathlib import Path

IH_MAGIC = 0x27051956
IH_ARCH_ARM = 2
IH_COMP_NONE = 0
IH_OS_LINUX = 5
IH_TYPE_KERNEL = 2
HEADER = struct.Struct(">7I4B32s")


def crc32(data: bytes) -> int:
    return zlib.crc32(data) & 0xFFFFFFFF


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("zimage", type=Path)
    parser.add_argument("uimage", type=Path)
    parser.add_argument("--load", type=lambda s: int(s, 0), default=0x8000)
    parser.add_argument("--entry", type=lambda s: int(s, 0), default=0x8000)
    parser.add_argument("--name", default="Linux")
    args = parser.parse_args()

    data = args.zimage.read_bytes()
    epoch = os.environ.get("SOURCE_DATE_EPOCH")
    timestamp = int(epoch) if epoch else int(time.time())
    name = args.name.encode("ascii", "replace")[:31]

    header = HEADER.pack(
        IH_MAGIC,
        0,
        timestamp,
        len(data),
        args.load,
        args.entry,
        crc32(data),
        IH_OS_LINUX,
        IH_ARCH_ARM,
        IH_TYPE_KERNEL,
        IH_COMP_NONE,
        name,
    )
    header = HEADER.pack(
        IH_MAGIC,
        crc32(header),
        timestamp,
        len(data),
        args.load,
        args.entry,
        crc32(data),
        IH_OS_LINUX,
        IH_ARCH_ARM,
        IH_TYPE_KERNEL,
        IH_COMP_NONE,
        name,
    )

    args.uimage.parent.mkdir(parents=True, exist_ok=True)
    args.uimage.write_bytes(header + data)
    return 0


if __name__ == "__main__":
    sys.exit(main())
