#!/usr/bin/env python3
"""pack_icon.py — quantize vector icon renders and pack a tiny AppIcon.icns.

Pure-code pipeline companion to icongen.m:

  1. Reads truecolor RGBA renders (render_<px>.png) produced by icongen.
  2. Quantizes opaque pixels to a small palette (Pillow median-cut) and
     anti-aliased edge pixels to a handful of RGBA palette entries (k-means in
     premultiplied space) so transparency stays smooth via PNG tRNS.
  3. Encodes indexed PNGs with a hand-rolled PNG writer (bit depth 8 or 4,
     per-row filter selection, max zlib) to keep every frame as small as
     possible.
  4. Writes AppIcon.icns directly (no iconutil re-encode / no duplicate data)
     using the modern PNG-based chunk types, plus optional iconset PNGs.

Usage:
  pack_icon.py --src <dir> --out <AppIcon.icns> [--png-dir <dir>]
               [--palette 512:96,256:64,128:48,64:40,32:28,16:20]
               [--edge 16] [--dither none|fs]
"""
import argparse
import math
import os
import struct
import sys
import zlib

try:
    from PIL import Image
except ImportError:
    Image = None

# Standard icon sizes we ship (points 16/32/128/256 -> pixel sizes cover the
# HIG set; no 1024px frame since it is unused in practice and heavy).
SIZES = [16, 32, 64, 128, 256, 512]

DEFAULT_PALETTE = {
    16: 20,
    32: 24,
    64: 32,
    128: 40,
    256: 48,
    512: 64,
}


# ---------------------------------------------------------------- PNG writer

def _paeth(a, b, c):
    p = a + b - c
    pa = abs(p - a)
    pb = abs(p - b)
    pc = abs(p - c)
    if pa <= pb and pa <= pc:
        return a
    if pb <= pc:
        return b
    return c


def _filter_row(ftype, row, prev, bpp):
    n = len(row)
    out = bytearray(n + 1)
    out[0] = ftype
    if ftype == 0:
        out[1:] = row
        return out
    if ftype == 1:  # Sub
        for i in range(n):
            a = row[i - bpp] if i >= bpp else 0
            out[1 + i] = (row[i] - a) & 0xFF
        return out
    if ftype == 2:  # Up
        for i in range(n):
            out[1 + i] = (row[i] - prev[i]) & 0xFF
        return out
    if ftype == 3:  # Average
        for i in range(n):
            a = row[i - bpp] if i >= bpp else 0
            b = prev[i]
            out[1 + i] = (row[i] - ((a + b) >> 1)) & 0xFF
        return out
    if ftype == 4:  # Paeth
        for i in range(n):
            a = row[i - bpp] if i >= bpp else 0
            b = prev[i]
            c = prev[i - bpp] if i >= bpp else 0
            out[1 + i] = (row[i] - _paeth(a, b, c)) & 0xFF
        return out
    raise ValueError(ftype)


def _filter_score(row):
    # Heuristic from the PNG spec: sum of absolute signed residuals.
    s = 0
    for v in row:
        s += v if v < 128 else 256 - v
    return s


def _compress(data, strategy):
    c = zlib.compressobj(9, zlib.DEFLATED, 15, 9, strategy)
    return c.compress(data) + c.flush()


def _chunk(typ, data):
    return (struct.pack(">I", len(data)) + typ + data +
            struct.pack(">I", zlib.crc32(typ + data) & 0xFFFFFFFF))


def encode_indexed_png(w, h, indices, palette_rgb, palette_alpha):
    """indices: bytes/bytearray length w*h (row-major). palette_* lists."""
    ncol = len(palette_rgb)
    bit_depth = 8
    if ncol <= 16:
        bit_depth = 4
    # Pack scanlines.
    raw_rows = []
    if bit_depth == 8:
        for y in range(h):
            raw_rows.append(bytes(indices[y * w:(y + 1) * w]))
    else:
        for y in range(h):
            row = indices[y * w:(y + 1) * w]
            packed = bytearray((w + 1) // 2)
            for x in range(0, w, 2):
                hi = row[x] & 0xF
                lo = row[x + 1] & 0xF if x + 1 < w else 0
                packed[x // 2] = (hi << 4) | lo
            raw_rows.append(bytes(packed))

    # Candidate filtered streams: fixed filter types + adaptive heuristic.
    bpp = 1
    zero_prev = bytes(len(raw_rows[0]))
    candidates = []
    for ftype in (0, 1, 2, 4):
        stream = bytearray()
        prev = zero_prev
        for row in raw_rows:
            stream += _filter_row(ftype, row, prev, bpp)
            prev = row
        candidates.append(bytes(stream))
    # Adaptive: choose whichever filter minimizes residual sum per row.
    stream = bytearray()
    prev = zero_prev
    for row in raw_rows:
        best = None
        for ftype in (0, 1, 2, 3, 4):
            cand = _filter_row(ftype, row, prev, bpp)
            sc = _filter_score(cand[1:])
            if best is None or sc < best[0]:
                best = (sc, cand)
        stream += best[1]
        prev = row
    candidates.append(bytes(stream))

    best_idat = None
    for cand in candidates:
        for strategy in (zlib.Z_DEFAULT_STRATEGY, zlib.Z_FILTERED):
            z = _compress(cand, strategy)
            if best_idat is None or len(z) < len(best_idat):
                best_idat = z

    out = bytearray(b"\x89PNG\r\n\x1a\n")
    ihdr = struct.pack(">IIBBBBB", w, h, bit_depth, 3, 0, 0, 0)
    out += _chunk(b"IHDR", ihdr)
    plte = bytearray()
    for r, g, b in palette_rgb:
        plte += bytes((r & 0xFF, g & 0xFF, b & 0xFF))
    out += _chunk(b"PLTE", bytes(plte))
    # tRNS: alpha values up to the last non-opaque entry.
    last_alpha = -1
    for i, a in enumerate(palette_alpha):
        if a < 255:
            last_alpha = i
    if last_alpha >= 0:
        out += _chunk(b"tRNS", bytes(palette_alpha[:last_alpha + 1]))
    out += _chunk(b"IDAT", best_idat)
    out += _chunk(b"IEND", b"")
    return bytes(out)


# ------------------------------------------------------- palette quantization

def kmeans_edge(edge_pixels, k):
    """Quantize RGBA edge pixels in premultiplied space; deterministic."""
    if not edge_pixels:
        return []
    pts = []
    for r, g, b, a in edge_pixels:
        f = a / 255.0
        pts.append((r * f, g * f, b * f, float(a)))
    n = len(pts)
    k = min(k, n)
    # Deterministic initialization: spread seeds across sorted alpha values.
    order = sorted(range(n), key=lambda i: (pts[i][3], pts[i][0], pts[i][1]))
    centers = [list(pts[order[(j * n) // k]]) for j in range(k)]
    for _ in range(12):
        sums = [[0.0, 0.0, 0.0, 0.0, 0] for _ in range(k)]
        for p in pts:
            best_j, best_d = 0, 1e30
            for j, c in enumerate(centers):
                d = ((p[0] - c[0]) ** 2 + (p[1] - c[1]) ** 2 +
                     (p[2] - c[2]) ** 2 + 0.35 * (p[3] - c[3]) ** 2)
                if d < best_d:
                    best_d, best_j = d, j
            s = sums[best_j]
            s[0] += p[0]; s[1] += p[1]; s[2] += p[2]; s[3] += p[3]; s[4] += 1
        changed = False
        for j, s in enumerate(sums):
            if s[4] > 0:
                newc = [s[0] / s[4], s[1] / s[4], s[2] / s[4], s[3] / s[4]]
                if max(abs(newc[i] - centers[j][i]) for i in range(4)) > 0.3:
                    changed = True
                centers[j] = newc
        if not changed:
            break
    # Convert premultiplied centroids back to straight RGBA palette entries.
    entries = []
    for c in centers:
        a = c[3]
        if a < 1.0:
            continue
        af = a / 255.0
        r = max(0, min(255, int(round(c[0] / af))))
        g = max(0, min(255, int(round(c[1] / af))))
        b = max(0, min(255, int(round(c[2] / af))))
        ai = max(1, min(254, int(round(a))))
        entries.append((r, g, b, ai))
    return entries


def quantize_icon(im, k_opaque, k_edge=16, dither="none"):
    """Return (indices bytes, palette_rgb list, palette_alpha list, stats)."""
    rgba = im.convert("RGBA")
    w, h = rgba.size
    px = rgba.tobytes()

    # Opaque pixels -> Pillow median-cut.  Fill non-opaque pixels with the base
    # midnight navy first so they don't steal palette slots.
    base = Image.new("RGBA", (w, h), (10, 18, 44, 255))
    comp = Image.alpha_composite(base, rgba).convert("RGB")
    d = Image.Dither.FLOYDSTEINBERG if dither == "fs" else Image.Dither.NONE
    # FASTOCTREE yields compact, spatially coherent palettes (much smaller
    # indexed PNGs than median-cut at the same visual error).
    q = comp.quantize(colors=k_opaque, method=Image.Quantize.FASTOCTREE, dither=d)
    qpal = q.getpalette()[:k_opaque * 3]
    qidx = q.tobytes()
    opaque_palette = [(qpal[i], qpal[i + 1], qpal[i + 2]) for i in range(0, len(qpal), 3)]
    kk = len(opaque_palette)

    # Collect edge pixels and quantize them to RGBA entries.
    edge_pixels = []
    for i in range(w * h):
        a = px[i * 4 + 3]
        if 0 < a < 255:
            edge_pixels.append((px[i * 4], px[i * 4 + 1], px[i * 4 + 2], a))
    edge_entries = kmeans_edge(edge_pixels, k_edge)

    # Palette layout: [0] transparent, [1..E] edge RGBA, [1+E..] opaque RGB.
    palette_rgb = [(0, 0, 0)] + [(r, g, b) for (r, g, b, a) in edge_entries]
    palette_alpha = [0] + [a for (r, g, b, a) in edge_entries]
    for rgb in opaque_palette:
        palette_rgb.append(rgb)
        palette_alpha.append(255)
    opaque_base = 1 + len(edge_entries)

    # Map every pixel to a palette index.
    indices = bytearray(w * h)
    for i in range(w * h):
        a = px[i * 4 + 3]
        if a == 0:
            indices[i] = 0
        elif a < 255:
            r, g, b = px[i * 4], px[i * 4 + 1], px[i * 4 + 2]
            f = a / 255.0
            p = (r * f, g * f, b * f, float(a))
            best_j, best_d = 0, 1e30
            for j, (er, eg, eb, ea) in enumerate(edge_entries):
                ef = ea / 255.0
                d0 = (p[0] - er * ef) ** 2 + (p[1] - eg * ef) ** 2 + \
                     (p[2] - eb * ef) ** 2 + 0.35 * (p[3] - ea) ** 2
                if d0 < best_d:
                    best_d, best_j = d0, j
            indices[i] = 1 + best_j
        else:
            indices[i] = opaque_base + (qidx[i] % kk)

    stats = {"opaque_colors": kk, "edge_entries": len(edge_entries),
             "edge_pixels": len(edge_pixels)}
    return bytes(indices), palette_rgb, palette_alpha, stats


def optimize_direct(im, k_opaque, k_edge=16, dither="none"):
    indices, prgb, palpha, stats = quantize_icon(im, k_opaque, k_edge, dither)
    w, h = im.size
    png = encode_indexed_png(w, h, indices, prgb, palpha)
    return png, stats


# --------------------------------------------------------------- ICNS packer

# Chunk types: modern PNG-based (16, 32, 64, 128, 256, 512 px) with Apple's
# standard representation mapping.  We keep one payload per pixel size except
# for the 32/64 px sizes where both 1x and 2x point slots share the same pixels
# (cheap, only a few hundred bytes) -- the large 256/512 px frames are stored
# once and served to both 1x and 2x slots via the modern chunks below.
ICNS_ENTRIES = [
    ("icp4", 16),   # 16x16 @1x (8 KB? no: 16px)
    ("ic11", 32),   # 16x16 @2x
    ("icp5", 32),   # 32x32 @1x
    ("ic12", 64),   # 32x32 @2x
    ("ic07", 128),  # 128x128 @1x
    ("ic13", 256),  # 128x128 @2x
    ("ic14", 512),  # 256x256 @2x
]


def build_icns(png_by_size, entries):
    chunks = bytearray()
    for typ, sz in entries:
        payload = png_by_size[sz]
        chunks += typ.encode("latin1")
        chunks += struct.pack(">I", 8 + len(payload))
        chunks += payload
    return b"icns" + struct.pack(">I", 8 + len(chunks)) + bytes(chunks)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--src", required=True, help="dir with render_<px>.png")
    ap.add_argument("--out", required=True, help="output AppIcon.icns")
    ap.add_argument("--png-dir", default=None, help="optional dir to save optimized icon_<px>.png")
    ap.add_argument("--palette", default=None,
                    help="comma list px:colors overriding defaults")
    ap.add_argument("--edge", type=int, default=16, help="max RGBA edge palette entries")
    ap.add_argument("--dither", choices=["none", "fs"], default="none")
    ap.add_argument("--entries", default=None,
                    help="comma list type:px overriding ICNS_ENTRIES")
    ap.add_argument("--verbose", action="store_true")
    args = ap.parse_args()

    if Image is None:
        sys.stderr.write("pack_icon.py requires Pillow (PIL) for quantization\n")
        return 2

    palette = dict(DEFAULT_PALETTE)
    if args.palette:
        palette = {}
        for item in args.palette.split(","):
            k, v = item.split(":")
            palette[int(k)] = int(v)

    entries = ICNS_ENTRIES
    if args.entries:
        entries = []
        for item in args.entries.split(","):
            t, s = item.split(":")
            entries.append((t, int(s)))

    sizes_needed = sorted(set(sz for _, sz in entries))
    png_by_size = {}
    for sz in sizes_needed:
        path = os.path.join(args.src, "render_%d.png" % sz)
        if not os.path.exists(path):
            sys.stderr.write("missing render: %s\n" % path)
            return 1
        im = Image.open(path)
        k = palette.get(sz, 64)
        png, stats = optimize_direct(im, k, args.edge, args.dither)
        png_by_size[sz] = png
        if args.verbose:
            print("  %3dpx: %6d bytes (palette %d opaque + %d edge, %d edge px)" %
                  (sz, len(png), stats["opaque_colors"], stats["edge_entries"],
                   stats["edge_pixels"]))
        if args.png_dir:
            os.makedirs(args.png_dir, exist_ok=True)
            with open(os.path.join(args.png_dir, "icon_%d.png" % sz), "wb") as f:
                f.write(png)

    icns = build_icns(png_by_size, entries)
    os.makedirs(os.path.dirname(os.path.abspath(args.out)), exist_ok=True)
    with open(args.out, "wb") as f:
        f.write(icns)
    if args.verbose:
        print("AppIcon.icns: %d bytes, %d chunks" % (len(icns), len(entries)))
        for typ, sz in entries:
            print("   %s <- %dpx (%d bytes)" % (typ, sz, len(png_by_size[sz])))
    return 0


if __name__ == "__main__":
    sys.exit(main())
