#!/usr/bin/env python3
"""Print the SHA256 Electron's ASAR integrity check expects for an archive.

Electron (EnableEmbeddedAsarIntegrityValidation fuse, enforced on macOS) hashes
the archive's JSON header string, not the whole file. Layout: a 4-byte pickle
size, a 4-byte header-pickle size, then the header pickle (4-byte payload size,
4-byte string length, the string).

Usage: asar_header_hash.py <archive.asar>
"""
import hashlib
import struct
import sys

with open(sys.argv[1], "rb") as f:
    head = f.read(16)
    if len(head) < 16:
        sys.exit(f"{sys.argv[1]}: too short to be an asar archive")
    (str_len,) = struct.unpack("<I", head[12:16])
    header = f.read(str_len)
    if len(header) != str_len:
        sys.exit(f"{sys.argv[1]}: truncated asar header")
print(hashlib.sha256(header).hexdigest())
