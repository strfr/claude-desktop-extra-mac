#!/usr/bin/env python3
"""Read or rewrite the ElectronAsarIntegrity digest slot in Electron Framework.

Since Electron 38 (shell/common/asar/integrity_digest.mm) the framework binary
carries, in __DATA_CONST,__asar_integrity, a SHA256 over the Info.plist
ElectronAsarIntegrity dictionary: for every key in NSLiteralSearch order,
key + algorithm + hash, UTF-8, concatenated. A plist hash changed without this
slot makes every asar lookup fail ("Failed to get integrity for validatable
asar archive"). The slot is: 32-byte sentinel, used (u8), version (u8),
32-byte digest; a universal binary holds one slot per architecture.

Usage:
  asar_integrity_digest.py check <Electron Framework> <Info.plist>
  asar_integrity_digest.py write <Electron Framework> <Info.plist>
"""
from __future__ import annotations

import hashlib
import plistlib
import sys

SENTINEL = b"AGbevlPCksUGKNL8TSn7wGmJEuJsXb2A"


def plist_digest(info_plist: str) -> bytes:
    with open(info_plist, "rb") as f:
        integrity = plistlib.load(f).get("ElectronAsarIntegrity")
    if not isinstance(integrity, dict) or not integrity:
        sys.exit(f"{info_plist}: no ElectronAsarIntegrity dictionary")
    h = hashlib.sha256()
    # NSLiteralSearch compares UTF-16 code units; the keys are ASCII paths.
    for key in sorted(integrity, key=lambda k: k.encode("utf-16-be")):
        entry = integrity[key]
        h.update(key.encode())
        h.update(str(entry["algorithm"]).encode())
        h.update(str(entry["hash"]).encode())
    return h.digest()


def slots(blob: bytes) -> list[int]:
    out, i = [], blob.find(SENTINEL)
    while i >= 0:
        out.append(i)
        i = blob.find(SENTINEL, i + 1)
    return out


def main() -> None:
    if len(sys.argv) != 4 or sys.argv[1] not in ("check", "write"):
        sys.exit(__doc__)
    mode, framework, info_plist = sys.argv[1:]
    blob = bytearray(open(framework, "rb").read())
    found = slots(blob)
    if not found:
        sys.exit(f"{framework}: no asar integrity digest slot (sentinel not found)")
    want = plist_digest(info_plist)
    ok = True
    for at in found:
        used, version = blob[at + 32], blob[at + 33]
        digest = bytes(blob[at + 34 : at + 66])
        match = used == 1 and version == 1 and digest == want
        print(f"slot @{at:#x}: used={used} version={version} {'matches' if match else 'differs from'} Info.plist")
        ok &= match
        if mode == "write":
            blob[at + 32] = 1
            blob[at + 33] = 1
            blob[at + 34 : at + 66] = want
    if mode == "write":
        open(framework, "wb").write(blob)
        print(f"wrote digest {want.hex()} into {len(found)} slot(s)")
    elif not ok:
        sys.exit(1)


if __name__ == "__main__":
    main()
