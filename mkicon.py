#!/usr/bin/env python3
"""Term's icon as the PNGs its Info.plist names (no asset catalog: actool is a Mac program): a prompt ">_" in light
green on near-black, as a terminal is. SpringBoard rounds the corners itself.
usage: python3 -I mkicon.py APP_DIR"""
import os
import struct
import sys
import zlib

TOP, BOTTOM = (0x1c, 0x1f, 0x24), (0x08, 0x09, 0x0b)
GREEN = (0x4c, 0xe0, 0x7a)
STROKE = 0.075
SS = 4


def dist_segment(u, v, p, q):
    (px, py), (qx, qy) = p, q
    dx, dy = qx - px, qy - py
    t = max(0.0, min(1.0, ((u - px) * dx + (v - py) * dy) / (dx * dx + dy * dy)))
    x, y = px + t * dx, py + t * dy
    return ((u - x) ** 2 + (v - y) ** 2) ** 0.5


SEGMENTS = (((0.24, 0.32), (0.44, 0.50)), ((0.44, 0.50), (0.24, 0.68)), ((0.52, 0.70), (0.76, 0.70)))


def color(u, v):
    bg = tuple(int(TOP[i] + (BOTTOM[i] - TOP[i]) * v) for i in range(3))
    if any(dist_segment(u, v, p, q) <= STROKE / 2 for p, q in SEGMENTS):
        return GREEN
    return bg


def png(size):
    rows = bytearray()
    for y in range(size):
        rows.append(0)
        for x in range(size):
            acc = [0, 0, 0]
            for sy in range(SS):
                for sx in range(SS):
                    c = color((x + (sx + 0.5) / SS) / size, (y + (sy + 0.5) / SS) / size)
                    for i in range(3):
                        acc[i] += c[i]
            rows.extend(int(a / (SS * SS)) for a in acc)

    def chunk(kind, data):
        return struct.pack('>I', len(data)) + kind + data + struct.pack('>I', zlib.crc32(kind + data) & 0xffffffff)

    return (b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', size, size, 8, 2, 0, 0, 0)) +
            chunk(b'IDAT', zlib.compress(bytes(rows), 9)) + chunk(b'IEND', b''))


def main():
    for scale in (2, 3):
        with open(os.path.join(sys.argv[1], 'AppIcon60x60@%dx.png' % scale), 'wb') as f:
            f.write(png(60 * scale))


if __name__ == '__main__':
    main()
