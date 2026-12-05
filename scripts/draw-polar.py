"""Polar picture of the disk read map.

Only reads the state files of image-hdd.ps1 (<name>.map.bin, <name>.used.bin,
<name>.log) from the state directory and writes <name>.polar.png there.

Model: LBA 0 is at the outer edge, recording density is constant per unit of
area, all surfaces are folded into one disk. The angle is nominal: a 4 MB block
spans several revolutions, so the real angular position cannot be recovered
from the LBA.

Requirements: Python 3, numpy, Pillow.

Usage:
  python draw-polar.py --state-dir D:\\state --name disk
"""
import argparse, os, re, sys, datetime
import numpy as np
from PIL import Image, ImageDraw, ImageFont

ap = argparse.ArgumentParser(description='Polar picture of the disk read map (from the state files of image-hdd.ps1).')
ap.add_argument('--state-dir', default=os.path.dirname(os.path.abspath(__file__)),
                help='directory with the state files; the picture is written here too (default: script directory)')
ap.add_argument('--name', default='disk', help='base name of the state files (default: disk)')
args = ap.parse_args()

d = args.state_dir; name = args.name
CH = 4 * 1024 * 1024
R_OUT, R_IN = 46.0, 21.0          # mm, typical data zone of a 3.5" platter (not the datasheet values of a particular model)
# Log lines of image-hdd.ps1 that mark postponed zones. The wording must match the messages the imager writes.
RE_SKIP = r'at offset (\d+) .*postponing the next ([\d\s,.]+) MiB'
RE_HANG = r'hung on the block at offset (\d+)\. Postponing the zone'
m = np.frombuffer(open(os.path.join(d, f'{name}.map.bin'), 'rb').read(), dtype=np.uint8).copy()
u = np.frombuffer(open(os.path.join(d, f'{name}.used.bin'), 'rb').read(), dtype=np.uint8)
N = len(m)
post = np.zeros(N, bool)
for line in open(os.path.join(d, f'{name}.log'), encoding='utf-8', errors='replace'):
    mm = re.search(RE_SKIP, line)
    if mm:
        i = int(mm.group(1)) // CH; k = int(re.sub(r'\D', '', mm.group(2))) // 4
        post[i + 1:i + 1 + k] = True
    mm = re.search(RE_HANG, line)
    if mm:
        i = int(mm.group(1)) // CH; post[i + 1:i + 513] = True
st = m.astype(np.int32)
st[(m == 2) & post & (u == 1)] = 9
pal = np.zeros((10, 3), np.uint8)
pal[0] = (52, 54, 62); pal[1] = (90, 110, 160); pal[2] = (38, 120, 54); pal[3] = (230, 190, 40); pal[4] = (255, 40, 40)
pal[5] = (240, 130, 30); pal[6] = (150, 220, 120); pal[7] = (255, 60, 255); pal[9] = (60, 200, 255)

S = 1500; cx = S // 2; cy = S // 2 + 40; PXO = 690.0; PXI = PXO * R_IN / R_OUT
H = S + 90
yy, xx = np.mgrid[0:H, 0:S]
dx = xx - cx; dy = yy - cy
r = np.hypot(dx, dy); th = (np.arctan2(dx, -dy) % (2 * np.pi)) / (2 * np.pi)   # 0 at the top, clockwise
RINGS = 185
ring = np.floor((PXO - r) / (PXO - PXI) * RINGS).astype(np.int32)
inside = (ring >= 0) & (ring < RINGS)
# ring boundaries as fractions of the capacity: f = (Ro^2 - r^2) / (Ro^2 - Ri^2)
rb = PXO - np.arange(RINGS + 1) * (PXO - PXI) / RINGS
fb = (PXO ** 2 - rb ** 2) / (PXO ** 2 - PXI ** 2)
cb = np.round(fb * N).astype(np.int64)
rg = np.clip(ring, 0, RINGS - 1)
idx = cb[rg] + np.floor(th * (cb[rg + 1] - cb[rg])).astype(np.int64)
idx = np.clip(idx, 0, N - 1)
img = np.full((H, S, 3), (24, 24, 28), np.uint8)
img[inside] = pal[st[idx[inside]]]
img[r < PXI - 2] = (34, 34, 40)
img[r < PXO * 12.5 / R_OUT] = (24, 24, 28)

# failed and hung blocks are drawn as separate dots on top, otherwise they are invisible
im = Image.fromarray(img); g = ImageDraw.Draw(im)
def font(sz):
    for f in ('segoeui.ttf', 'arial.ttf'):
        try: return ImageFont.truetype(f, sz)
        except Exception: pass
    return ImageFont.load_default()
f1, f2 = font(22), font(17)
for i in np.nonzero(((m == 4) | (m == 7)) & (u == 1))[0]:
    f = (i + 0.5) / N
    k = min(int(np.searchsorted(cb, i, side='right')) - 1, RINGS - 1)
    rr = PXO - (k + 0.5) * (PXO - PXI) / RINGS
    a = (i - cb[k]) / max(cb[k + 1] - cb[k], 1) * 2 * np.pi
    x = cx + rr * np.sin(a); y = cy - rr * np.cos(a)
    c = (255, 60, 255) if m[i] == 7 else (255, 40, 40)
    g.ellipse((x - 2.5, y - 2.5, x + 2.5, y + 2.5), fill=c)

g.text((14, 8), f"{name} - polar read map as of {datetime.datetime.now():%d.%m %H:%M}", font=f1, fill=(225, 225, 225))
g.text((14, 38), "Radius: position on the platter (start of the disk outside, end at the spindle). The angle is nominal. All surfaces are folded into one.", font=f2, fill=(170, 170, 170))
leg = [(2, 'read on the first attempt'), (9, 'read on a retry'), (3, 'postponed'), (5, 'hole'), (4, 'failed'), (7, 'hang'), (0, 'free space')]
x = 14
for k, t in leg:
    if k != 0: t += f" {((st == k) & (u == 1)).sum() * 4 / 1024:.1f} GB"
    g.rectangle((x, 68, x + 14, 82), fill=tuple(int(v) for v in pal[k])); g.text((x + 20, 64), t, font=f2, fill=(210, 210, 210))
    x += 36 + int(g.textlength(t, font=f2))
for gb in (0, 250, 500, 750, 1000, 1250, 1500, 1750):
    f = gb * 256 / N
    if f > 1: break   # tick beyond the end of this disk
    rr = np.sqrt(PXO ** 2 - f * (PXO ** 2 - PXI ** 2))
    g.line((cx, cy - rr, cx + 10, cy - rr), fill=(255, 255, 255), width=1)
    g.text((cx + 14, cy - rr - 2), f"{gb} GB", font=f2, fill=(255, 255, 255), stroke_width=2, stroke_fill=(0, 0, 0))
out = os.path.join(d, f'{name}.polar.png')
try:
    im.save(out)
except OSError:
    # the previous picture is open in a viewer and locked - save next to it with a timestamp
    out = os.path.join(d, f'{name}.polar.{datetime.datetime.now():%H%M%S}.png')
    im.save(out)
print('saved', out)
