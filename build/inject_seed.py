#!/usr/bin/env python3
"""inject_seed.py IMAGE.img KEYFILE: write a Lamina Link key into a StreamOS raw disk image's
seed slot. Runs on the DELIVERY PC only (never in CI), right before an .ova or USB image is made
for someone; CI images carry no key at all.

The image has one 4 KiB block (the file /var/lib/lamina/seed.bin) that starts with
"LAMINA-SEED-SLOT-v1\\n" and is otherwise zeros. This finds that block (4 KiB aligned, exactly one)
and writes "KEY=<key>" into it in place; the file system is not touched otherwise (ext4 keeps no
checksums on file data). At the first boot lamina-layer installs the key and empties the slot.

KEYFILE holds the key, or NAME=key lines (the first hskey-auth-... value is used). The key is
never printed. --check: only report whether the slot is empty or filled.
"""
import re, sys

HEAD = b"LAMINA-SEED-SLOT-v1\n"
BLK = 4096


def find_slots(f):
    slots, off = [], 0
    while True:
        chunk = f.read(BLK * 1024)
        if not chunk:
            return slots
        for i in range(0, len(chunk) - BLK + 1, BLK):
            if chunk[i:i + len(HEAD)] == HEAD:
                body = chunk[i + len(HEAD):i + BLK]
                filled = body.startswith(b"KEY=")
                if filled or not body.strip(b"\0"):
                    slots.append((off + i, filled))
        off += len(chunk)


def main():
    img = sys.argv[1]
    if len(sys.argv) > 2 and sys.argv[2] == "--check":
        with open(img, "rb") as f:
            s = find_slots(f)
        print(f"{len(s)} seed slot(s):", ", ".join(("filled" if x else "empty") + f" at {o}" for o, x in s))
        return 0
    raw = open(sys.argv[2], encoding="utf-8").read()
    m = re.search(r"hskey-auth-[A-Za-z0-9_-]+", raw)
    key = m.group(0) if m else raw.strip().split("=")[-1].strip()
    if not re.fullmatch(r"[A-Za-z0-9_-]{16,200}", key):
        print("no usable key in the key file")
        return 1
    with open(img, "r+b") as f:
        slots = find_slots(f)
        if len(slots) != 1:
            print(f"expected exactly one seed slot, found {len(slots)}; nothing written")
            return 1
        off, filled = slots[0]
        block = HEAD + b"KEY=" + key.encode() + b"\n"
        block += bytes(BLK - len(block))
        f.seek(off)
        f.write(block)
    print(f"seed slot at byte {off}: key written ({'replaced the previous one' if filled else 'was empty'})")
    return 0


sys.exit(main())
