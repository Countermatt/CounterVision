# Clean the edges of face cutouts: keep the main piece, crisp anti-aliased alpha, 1 px defringe, trim margins.
# Usage: python3 -I Scripts/photo-tools/clean-edges.py <inDir> <outDir>   (needs numpy + Pillow)
import os
import sys
from collections import deque

import numpy as np
from PIL import Image, ImageFilter

src, dst = sys.argv[1], sys.argv[2]
os.makedirs(dst, exist_ok=True)


def largest_component(mask):
    """Boolean mask -> mask of its largest 4-connected component (BFS, run at reduced size by the caller)."""
    h, w = mask.shape
    lab = np.zeros((h, w), np.int32)
    best, best_n, cur = 0, 0, 0
    for y0 in range(h):
        row = mask[y0]
        for x0 in np.nonzero(row & (lab[y0] == 0))[0]:
            if lab[y0, x0]:
                continue
            cur += 1
            n = 0
            q = deque([(y0, x0)])
            lab[y0, x0] = cur
            while q:
                y, x = q.popleft()
                n += 1
                for yy, xx in ((y - 1, x), (y + 1, x), (y, x - 1), (y, x + 1)):
                    if 0 <= yy < h and 0 <= xx < w and mask[yy, xx] and not lab[yy, xx]:
                        lab[yy, xx] = cur
                        q.append((yy, xx))
            if n > best_n:
                best, best_n = cur, n
    return lab == best if best else mask


for name in sorted(os.listdir(src)):
    if not name.lower().endswith(".png"):
        continue
    im = Image.open(os.path.join(src, name)).convert("RGBA")
    W, H = im.size
    a = np.asarray(im.getchannel("A"), np.float32) / 255

    # 1) Main piece only: label at ~1/4 size, keep the largest blob, grow it a little back at full size.
    s = max(1, max(W, H) // 400)
    small = Image.fromarray((a * 255).astype(np.uint8)).resize((W // s, H // s), Image.BILINEAR)
    solid = np.asarray(small) > 60
    # Close gaps up to ~2 % of the size (grow then shrink) so holes reaching the edge through thin cracks count too.
    k = 2 * max(3, round(max(solid.shape) * 0.015)) + 1
    sm = Image.fromarray(solid.astype(np.uint8) * 255)
    closed = np.asarray(sm.filter(ImageFilter.MaxFilter(k)).filter(ImageFilter.MinFilter(k))) > 127
    keep = largest_component(closed)
    # Holes: transparent areas inside the piece that don't reach the image border (mask dropouts on a bald head,
    # a cheek next to a hand...). Flood the background from the border; whatever it can't reach is a hole.
    bg = ~keep
    h2, w2 = bg.shape
    seen = np.zeros_like(bg)
    q = deque()
    for y in range(h2):
        for x in (0, w2 - 1):
            if bg[y, x] and not seen[y, x]: seen[y, x] = True; q.append((y, x))
    for x in range(w2):
        for y in (0, h2 - 1):
            if bg[y, x] and not seen[y, x]: seen[y, x] = True; q.append((y, x))
    while q:
        y, x = q.popleft()
        for yy, xx in ((y - 1, x), (y + 1, x), (y, x - 1), (y, x + 1)):
            if 0 <= yy < h2 and 0 <= xx < w2 and bg[yy, xx] and not seen[yy, xx]:
                seen[yy, xx] = True; q.append((yy, xx))
    # Holes = unreachable background + whatever the closing sealed, shrunk a little so the outer outline stays the
    # refined one.
    holes = (bg & ~seen) | (keep & ~solid)
    holes = np.asarray(Image.fromarray(holes.astype(np.uint8) * 255).filter(ImageFilter.MinFilter(3))) > 127
    fill = Image.fromarray(holes.astype(np.uint8) * 255).resize((W, H), Image.BILINEAR)
    fill = fill.filter(ImageFilter.MaxFilter(2 * s + 1)).filter(ImageFilter.GaussianBlur(s))
    keep = Image.fromarray(keep.astype(np.uint8) * 255).resize((W, H), Image.NEAREST)
    keep = keep.filter(ImageFilter.MaxFilter(2 * s + 1)).filter(ImageFilter.GaussianBlur(s))
    a = a * (np.asarray(keep, np.float32) / 255)
    a = np.maximum(a, np.asarray(fill, np.float32) / 255)
    nh = int(holes.sum())
    if nh: print(f"filled   {name}: {nh * s * s} px of holes")

    # 2) Crisp edge: smoothstep(0.35, 0.65) removes the semi-transparent fringe but keeps anti-aliasing.
    t = np.clip((a - 0.35) / 0.30, 0, 1)
    a = t * t * (3 - 2 * t)

    # 3) Defringe: pull the edge in by 1 px (drops background-coloured halo), then a tiny blur for smooth AA.
    A = Image.fromarray((a * 255).astype(np.uint8)).filter(ImageFilter.MinFilter(3)).filter(ImageFilter.GaussianBlur(0.6))

    out = im.copy()
    out.putalpha(A)
    # 4) Trim the empty margin (keep 8 px of padding).
    bbox = A.point(lambda v: 255 if v > 8 else 0).getbbox()
    if bbox is None:
        print(f"empty    {name}, skipped")
        continue
    l, t_, r, b = bbox
    out = out.crop((max(0, l - 8), max(0, t_ - 8), min(W, r + 8), min(H, b + 8)))
    out.save(os.path.join(dst, name), optimize=True)
    print(f"ok       {name}  {W}x{H} -> {out.width}x{out.height}")
