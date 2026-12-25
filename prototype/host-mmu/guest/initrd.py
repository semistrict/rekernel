#!/usr/bin/env python3
"""Split a kernel that `rekernel seal --target web` linked: initrd.py KERNEL.wasm OUT.wasm INITRD"""
import pathlib
import sys

from gen import uleb

wasm = pathlib.Path(sys.argv[1]).read_bytes()
code, at = bytearray(wasm[:8]), 8
while at < len(wasm):
    size, start = uleb(wasm, at + 1)
    end = start + size
    name = b""
    if wasm[at] == 0:
        length, data = uleb(wasm, start)
        name = wasm[data:data + length]
    if name == b"unkernel.initrd":
        pathlib.Path(sys.argv[3]).write_bytes(wasm[data + length:end])
    else:
        code += wasm[at:end]
    at = end
pathlib.Path(sys.argv[2]).write_bytes(code)
