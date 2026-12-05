"""Extract one file from a raw disk image by file name.

Parses NTFS directly, so the image does not have to be mounted. The image is
only read. The file is looked up by its name alone (case-insensitive, without
the directory path); its unnamed non-resident data stream is copied to the
destination. Sparse runs are written as zeros.

Requirements: Python 3, standard library only.

Usage:
  python extract-file.py --image \\\\nas\\share\\images\\disk.img --partition-offset 1048576 "report.docx" D:\\out\\report.docx
"""
import argparse, struct, sys, os

ap = argparse.ArgumentParser(description='Extract one file from a raw disk image by file name (NTFS, no mounting).')
ap.add_argument('name', help='file name to look for (case-insensitive, without the directory path)')
ap.add_argument('dst', help='where to save the extracted file')
ap.add_argument('--image', default=os.path.join(os.path.dirname(os.path.abspath(__file__)), 'disk.img'),
                help='path to the raw disk image (default: disk.img in the script directory)')
ap.add_argument('--partition-offset', type=int, default=1048576,
                help='byte offset of the NTFS partition inside the image (default: 1048576)')
args = ap.parse_args()

IMG = args.image
if not os.path.exists(IMG): sys.exit('image not found')
want = args.name.lower(); dst = args.dst
f = open(IMG, 'rb'); PSTART = args.partition_offset
f.seek(PSTART); bs = f.read(512); bps, = struct.unpack_from('<H', bs, 11); cl = bps * bs[13]
mft_lcn, = struct.unpack_from('<Q', bs, 48); rs = 1 << -struct.unpack_from('<b', bs, 64)[0]

def runs_of(rec, off):
    """List of (lcn|None, length in clusters) from the non-resident attribute at offset off."""
    p = off + struct.unpack_from('<H', rec, off + 32)[0]; lcn = 0; out = []
    while p < len(rec) and rec[p]:
        h = rec[p]; ls = h & 15; os_ = h >> 4; p += 1
        ln = int.from_bytes(rec[p:p + ls], 'little'); p += ls
        if os_: lcn += int.from_bytes(rec[p:p + os_], 'little', signed=True); p += os_; out.append((lcn, ln))
        else: out.append((None, ln))
    return out
def fix(rec):
    """Apply the update sequence array (fixups) to an MFT record."""
    uo, uc = struct.unpack_from('<HH', rec, 4); rec = bytearray(rec)
    for i in range(1, uc): rec[i * bps - 2:i * bps] = rec[uo + 2 * i:uo + 2 * i + 2]
    return rec
def attrs(rec):
    """Yield (type, offset, non-resident flag, attribute name length) for every attribute of an MFT record."""
    p = struct.unpack_from('<H', rec, 20)[0]
    while p + 16 <= len(rec):
        t, ln = struct.unpack_from('<II', rec, p)
        if t == 0xFFFFFFFF or ln == 0 or p + ln > len(rec): break
        yield t, p, rec[p + 8], rec[p + 9]
        p += ln

f.seek(PSTART + mft_lcn * cl); r0 = fix(f.read(rs))
for t, p, nonres, nl in attrs(r0):
    if t == 0x80 and not nl: mruns = runs_of(r0, p); msize, = struct.unpack_from('<Q', r0, p + 48)
mft = bytearray()
for lcn, ln in mruns: f.seek(PSTART + lcn * cl); mft += f.read(ln * cl)
mft = mft[:msize]
target = None; ext = {}; size = {}
for n in range(len(mft) // rs):
    raw = mft[n * rs:(n + 1) * rs]
    if raw[:4] != b'FILE': continue
    rec = fix(raw)
    if not struct.unpack_from('<H', rec, 22)[0] & 1: continue
    base = struct.unpack_from('<Q', rec, 32)[0] & 0xFFFFFFFFFFFF or n
    for t, p, nonres, nl in attrs(rec):
        if t == 0x30:
            o = p + struct.unpack_from('<H', rec, p + 20)[0]; k = rec[o + 64]
            if bytes(rec[o + 66:o + 66 + 2 * k]).decode('utf-16le', 'replace').lower() == want: target = base
        elif t == 0x80 and nonres and not nl:
            vcn, = struct.unpack_from('<Q', rec, p + 16)
            if vcn == 0: size[base] = struct.unpack_from('<Q', rec, p + 48)[0]
            ext.setdefault(base, []).append((vcn, runs_of(rec, p)))
if target is None: sys.exit('file not found')
left = size[target]
with open(dst, 'wb') as o:
    for vcn, rr in sorted(ext[target]):
        for lcn, ln in rr:
            n = min(ln * cl, left)
            if n <= 0: break
            if lcn is None: o.write(b'\0' * n)
            else: f.seek(PSTART + lcn * cl); o.write(f.read(n))
            left -= n
print('saved', dst, size[target], 'bytes')
