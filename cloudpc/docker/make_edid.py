#!/usr/bin/env python3
"""make_edid.py OUT: the EDID of the cloud PC's virtual monitor (NVIDIA X driver, headless: it
"connects" this monitor with ConnectedMonitor + CustomEDID). EDID 1.4, 128 bytes: preferred mode
1920x1200 at 60 Hz, also 1920x1080 at 60 Hz, a range limit wide enough for every mode Xorg's config
lists (up to 2560x1600 at 60 Hz, reduced blanking), name "Lamina cloud"."""
import struct, sys


def dtd(clock_khz, ha, hb, hfp, hsw, va, vb, vfp, vsw, wmm=520, hmm=325):
    """an 18-byte detailed timing descriptor (digital separate sync, +h -v)"""
    c = clock_khz // 10
    b = bytearray(18)
    b[0:2] = struct.pack("<H", c)
    b[2], b[3], b[4] = ha & 255, hb & 255, ((ha >> 8) << 4) | (hb >> 8)
    b[5], b[6], b[7] = va & 255, vb & 255, ((va >> 8) << 4) | (vb >> 8)
    b[8], b[9] = hfp & 255, hsw & 255
    b[10] = ((vfp & 15) << 4) | (vsw & 15)
    b[11] = ((hfp >> 8) << 6) | ((hsw >> 8) << 4) | ((vfp >> 4) << 2) | (vsw >> 4)
    b[12], b[13], b[14] = wmm & 255, hmm & 255, ((wmm >> 8) << 4) | (hmm >> 8)
    b[17] = 0x1A          # digital separate, +hsync, -vsync
    return bytes(b)


def text(tag, s):
    return bytes([0, 0, 0, tag, 0]) + (s.encode()[:13] + b"\n").ljust(13, b" ")


e = bytearray(b"\x00\xff\xff\xff\xff\xff\xff\x00")
e += struct.pack(">H", ((ord("L") - 64) << 10) | ((ord("M") - 64) << 5) | (ord("N") - 64))   # maker "LMN"
e += struct.pack("<HI", 0x0001, 1)            # product, serial
e += bytes([1, 36])                           # week 1, 2026
e += bytes([1, 4])                            # EDID 1.4
e += bytes([0xA5, 52, 32, 120, 0x06])         # digital 8 bit DP, 52x32 cm, gamma 2.2, RGB, preferred timing native
e += bytes([0xEE, 0x91, 0xA3, 0x54, 0x4C, 0x99, 0x26, 0x0F, 0x50, 0x54])   # sRGB-ish chromaticity
e += bytes([0, 0, 0])                         # no established timings
e += b"\x01\x01" * 8                          # no standard timings
e += dtd(154000, 1920, 160, 48, 32, 1200, 35, 3, 6)        # 1920x1200 60 Hz (CVT-RB)
e += dtd(148500, 1920, 280, 88, 44, 1080, 45, 4, 5)        # 1920x1080 60 Hz (CEA)
e += bytes([0, 0, 0, 0xFD, 0, 24, 240, 15, 255, 60, 0x01, 0x0A]) + b"\x20" * 6   # 24-240 Hz, 15-255 kHz, 600 MHz, limits only
e += text(0xFC, "Lamina cloud")
e += bytes([0])                               # no extensions
e += bytes([(-sum(e)) & 255])
assert len(e) == 128 and sum(e) % 256 == 0
open(sys.argv[1], "wb").write(e)
