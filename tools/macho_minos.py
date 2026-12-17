#!/usr/bin/env python3
"""Check the minimum macOS a Mach-O binary declares (labelle-assembler#967).

usage: macho_minos.py <binary> <expected, e.g. 13.0>

Reads LC_BUILD_VERSION (or the older LC_VERSION_MIN_MACOSX) the way
`otool -l` reports it as `minos`, without needing Apple's tools, so the
check also runs on the Linux release runners.
"""
import struct
import sys

LC_VERSION_MIN_MACOSX = 0x24
LC_BUILD_VERSION = 0x32


def decode(v):
    major, minor, patch = v >> 16, (v >> 8) & 0xFF, v & 0xFF
    return f'{major}.{minor}' + (f'.{patch}' if patch else '')


def minos(path):
    data = open(path, 'rb').read()
    magic, = struct.unpack_from('<I', data, 0)
    if magic != 0xFEEDFACF:
        sys.exit(f'{path}: not a 64-bit little-endian Mach-O (magic {magic:#x})')
    ncmds, = struct.unpack_from('<I', data, 16)
    off = 32
    for _ in range(ncmds):
        cmd, size = struct.unpack_from('<II', data, off)
        if cmd == LC_BUILD_VERSION:
            return decode(struct.unpack_from('<I', data, off + 12)[0])
        if cmd == LC_VERSION_MIN_MACOSX:
            return decode(struct.unpack_from('<I', data, off + 8)[0])
        off += size
    sys.exit(f'{path}: no LC_BUILD_VERSION / LC_VERSION_MIN_MACOSX load command')


if __name__ == '__main__':
    path, want = sys.argv[1], sys.argv[2]
    got = minos(path)
    print(f'{path}: minos {got}')
    if got != want:
        sys.exit(f'{path}: minos {got}, expected {want}')
