"""Map the unread areas of a disk image to NTFS files.

Parses the partition table and every NTFS volume inside a raw disk image and
matches the areas the imager (image-hdd.ps1) could not read against the cluster
runs of files and metadata. The image and the state files are only read.

Inputs (in the state directory):
  <name>.map.bin   one byte per 4 MB block, block state written by image-hdd.ps1
  <name>.used.bin  one byte per 4 MB block, 1 = block contains allocated clusters
  <name>.bad.txt   lines "offset<TAB>length<TAB>bad|untried" (bytes, disk offsets)

Outputs (in the state directory):
  <name>.damaged-files.tsv   one line per damaged file / metadata attribute
  <name>.scrape-chunks.txt   numbers of 4 MB blocks that touch personal files
  <name>.retry-sectors.txt   only with a PATTERN argument: "offset<TAB>length"
                             of every unread area of the matching files

Requirements: Python 3, standard library only.

Usage:
  python map-bad-files.py --image \\\\nas\\share\\images\\disk.img
  python map-bad-files.py --image \\\\nas\\share\\images\\disk.img --state-dir D:\\state --name disk "photos\\2015"
"""
import argparse, struct, sys, os, bisect, collections

ap = argparse.ArgumentParser(description='Map the unread areas of a disk image to NTFS files.')
ap.add_argument('pattern', nargs='?', help='optional path fragment (case-insensitive): write the unread areas of the '
                                           'matching files (disk offsets) to <name>.retry-sectors.txt')
ap.add_argument('--image', help='path to the raw disk image (default: <state-dir>/<name>.img)')
ap.add_argument('--state-dir', default=os.path.dirname(os.path.abspath(__file__)),
                help='directory with the state files; output files are written here too (default: script directory)')
ap.add_argument('--name', default='disk', help='base name of the state files (default: disk)')
args = ap.parse_args()

D = args.state_dir; NAME = args.name; CH = 4 << 20
IMG = args.image or os.path.join(D, NAME + '.img')
if not os.path.exists(IMG): sys.exit('image not found')
f = open(IMG, 'rb'); DISK = os.path.getsize(IMG)

# --- unread areas of the disk: (start, end, kind) ---
m = open(os.path.join(D, f'{NAME}.map.bin'), 'rb').read(); u = open(os.path.join(D, f'{NAME}.used.bin'), 'rb').read()
unread = []
for l in open(os.path.join(D, f'{NAME}.bad.txt'), encoding='utf-8-sig'):
    if l[:1].isdigit():
        a, n, k = l.rstrip('\r\n').split('\t'); unread.append((int(a), int(a) + int(n), k))
for i in range(len(m)):
    if u[i] == 1 and m[i] not in (2, 6):
        unread.append((i * CH, min((i + 1) * CH, DISK), 'zone'))
unread.sort()
print(f'unread areas: {len(unread)}, bytes: {sum(b - a for a, b, _ in unread):,}')

# --- partitions ---
head = f.read(512 * 2); parts = []
if head[512:520] == b'EFI PART':
    lba, = struct.unpack('<Q', head[512 + 72:512 + 80]); n, sz = struct.unpack('<II', head[512 + 80:512 + 88])
    f.seek(lba * 512); e = f.read(n * sz)
    for i in range(n):
        x = e[i * sz:(i + 1) * sz]
        if x[:16] != b'\0' * 16:
            a, b = struct.unpack('<QQ', x[32:48]); parts.append((a * 512, (b - a + 1) * 512))
else:
    for i in range(4):
        x = head[446 + 16 * i:462 + 16 * i]; t = x[4]; a, n = struct.unpack('<II', x[8:16])
        if t: parts.append((a * 512, n * 512))
print('partitions:', [(a, round(n / 2 ** 30, 1)) for a, n in parts])

def runs_of(rec, off):
    """List of (lcn|None, length in clusters) from the non-resident attribute at offset off."""
    p = off + struct.unpack_from('<H', rec, off + 32)[0]; lcn = 0; out = []
    while p < len(rec) and rec[p]:
        h = rec[p]; ls = h & 15; os_ = h >> 4; p += 1
        ln = int.from_bytes(rec[p:p + ls], 'little'); p += ls
        if os_:
            lcn += int.from_bytes(rec[p:p + os_], 'little', signed=True); p += os_; out.append((lcn, ln))
        else: out.append((None, ln))
    return out

def fix(rec, bps):
    """Apply the update sequence array (fixups) to an MFT record."""
    uo, uc = struct.unpack_from('<HH', rec, 4); rec = bytearray(rec)
    for i in range(1, uc):
        e = i * bps
        if e <= len(rec) and uo + 2 * i + 2 <= len(rec): rec[e - 2:e] = rec[uo + 2 * i:uo + 2 * i + 2]
    return rec

def attrs(rec):
    """Yield (type, offset, non-resident flag, attribute name) for every attribute of an MFT record."""
    p = struct.unpack_from('<H', rec, 20)[0]
    while p + 16 <= len(rec):
        t, ln = struct.unpack_from('<II', rec, p)
        if t == 0xFFFFFFFF or ln == 0 or p + ln > len(rec): break
        nl = rec[p + 9]; no = struct.unpack_from('<H', rec, p + 10)[0]
        name = bytes(rec[p + no:p + no + 2 * nl]).decode('utf-16le', 'replace') if nl else ''
        yield t, p, rec[p + 8], name
        p += ln

TYPES = {0x20: 'attribute list', 0x80: 'data', 0xA0: 'directory index', 0xB0: 'bitmap', 0x100: 'log'}
rows = []; summary = []; personal = set()
for pi, (pstart, plen) in enumerate(parts):
    f.seek(pstart); bs = f.read(512)
    if bs[3:11] != b'NTFS    ': print(f'partition {pi}: not NTFS, skipped'); continue
    bps, = struct.unpack_from('<H', bs, 11); spc = bs[13]; spc = spc if spc < 128 else 1 << (256 - spc); cl = bps * spc
    mft_lcn, = struct.unpack_from('<Q', bs, 48); c = struct.unpack_from('<b', bs, 64)[0]; rs = (1 << -c) if c < 0 else c * cl
    # unread areas in partition coordinates, in clusters
    bad = []
    for a, b, k in unread:
        a2 = max(a, pstart); b2 = min(b, pstart + plen)
        if a2 < b2: bad.append(((a2 - pstart) // cl, -(-(b2 - pstart) // cl), k))
    starts = [x[0] for x in bad]; attributed = [0] * len(bad)
    def hits(lcn, ln):
        i = bisect.bisect_right(starts, lcn) - 1
        if i < 0: i = 0
        while i < len(bad) and bad[i][0] < lcn + ln:
            a = max(bad[i][0], lcn); b = min(bad[i][1], lcn + ln)
            if a < b: yield i, a, b
            i += 1
    # $MFT
    f.seek(pstart + mft_lcn * cl); r0 = f.read(rs); mruns = None
    if r0[:4] != b'FILE': print(f'partition {pi} ({plen / 2 ** 30:.1f} GB): MFT is missing from the image (the partition was not read), skipped'); continue
    r0 = fix(r0, bps)
    for t, p, nonres, name in attrs(r0):
        if t == 0x80 and not name and nonres: mruns = runs_of(r0, p); msize, = struct.unpack_from('<Q', r0, p + 48)
    mft = bytearray(); recpos = []          # recpos: (first record number, lcn) for each MFT fragment
    for lcn, ln in mruns:
        recpos.append((len(mft) // rs, lcn)); f.seek(pstart + lcn * cl); mft += f.read(ln * cl)
    mft = mft[:msize]; nrec = len(mft) // rs
    print(f'partition {pi}: cluster {cl}, MFT record {rs}, records {nrec:,}, unread areas {len(bad)}')
    names = {}; sizes = {}; isdir = set(); found = []; lostrec = []; hitpos = []
    rstarts = [x[0] for x in recpos]
    for n in range(nrec):
        raw = mft[n * rs:(n + 1) * rs]
        j = bisect.bisect_right(rstarts, n) - 1; lcn_rec = recpos[j][1] + (n - recpos[j][0]) * rs // cl
        rec_unread = any(True for _ in hits(lcn_rec, max(1, rs // cl)))
        if raw[:4] != b'FILE':
            if rec_unread: lostrec.append(n)
            continue
        rec = fix(raw, bps); flags, = struct.unpack_from('<H', rec, 22)
        if not flags & 1: continue
        base = struct.unpack_from('<Q', rec, 32)[0] & 0xFFFFFFFFFFFF or n
        if flags & 2: isdir.add(n)
        if rec_unread: lostrec.append(n)
        for t, p, nonres, name in attrs(rec):
            if t == 0x30 and not nonres:
                o = p + struct.unpack_from('<H', rec, p + 20)[0]; par = struct.unpack_from('<Q', rec, o)[0] & 0xFFFFFFFFFFFF
                nl = rec[o + 64]; ns = rec[o + 65]; nm = bytes(rec[o + 66:o + 66 + 2 * nl]).decode('utf-16le', 'replace')
                if base not in names or ns != 2: names[base] = (par, nm)
            elif nonres:
                vcn, = struct.unpack_from('<Q', rec, p + 16)
                if vcn == 0: sizes[(base, t, name)] = struct.unpack_from('<Q', rec, p + 48)[0]
                for lcn, ln in runs_of(rec, p):
                    if lcn is not None:
                        for i, a, b in hits(lcn, ln):
                            attributed[i] += b - a; found.append((base, t, name, (vcn + a - lcn) * cl, (b - a) * cl, bad[i][2]))
                            hitpos.append((base, pstart + a * cl, pstart + b * cl))
                    vcn += ln
    def path(n, depth=0):
        if n == 5: return ''
        if n not in names or depth > 60: return f'<record {n}>'
        par, nm = names[n]; return path(par, depth + 1) + '\\' + nm
    # 4 MB blocks that touch personal files (everything except movies, programs and system files) - for a targeted -Scrape
    for base, da, db in hitpos:
        pth = path(base).lower(); ext = pth.rsplit('.', 1)[-1]
        if pth.startswith(('\\video\\', '\\$', '\\music\\')) or ext in ('mkv', 'avi', 'exe', 'ipa'): continue
        personal.update(range(da // CH, (db - 1) // CH + 1))
    # optional argument: a fragment of a file path - write out its unread areas (disk offsets) for retry-sectors.ps1
    if args.pattern is not None:
        pat = args.pattern.lower()
        sel = sorted((da, db - da) for base, da, db in hitpos if pat in path(base).lower())
        open(os.path.join(D, f'{NAME}.retry-sectors.txt'), 'w').write(''.join(f'{a}\t{n}\n' for a, n in sel))
        print(f'areas of file "{pat}": {len(sel)}, bytes: {sum(n for _, n in sel):,}')
    # per-file summary
    per = collections.OrderedDict()
    for base, t, name, off, ln, k in found:
        size = sizes.get((base, t, name))
        if size is not None:
            ln = min(off + ln, size) - off
            if ln <= 0: continue            # tail beyond the end of the file data - harmless
        key = (base, t, name); d = per.setdefault(key, {'bad': 0, 'untried': 0, 'zone': 0, 'n': 0, 'first': off, 'size': size})
        d[k] += ln; d['n'] += 1; d['first'] = min(d['first'], off)
    for (base, t, name), d in per.items():
        rows.append((pi, path(base) + (':' + name if name and t == 0x80 else ''), TYPES.get(t, hex(t)) if not (t == 0x80) else ('directory' if base in isdir else 'file'),
                     d['size'], d['bad'], d['untried'], d['zone'], d['n'], d['first']))
    for n in lostrec:
        rows.append((pi, path(n), 'MFT RECORD UNREAD', None, 0, 0, rs, 1, 0))
    tot = sum(b - a for a, b, _ in bad) * cl; att = sum(attributed) * cl
    summary.append((pi, tot, att, len(per), len(lostrec)))
    print(f'  unread in the partition {tot:,} bytes; belongs to files/metadata {att:,}; belongs to nothing (free space inside used blocks) {tot - att:,}')
    print(f'  objects affected: {len(per)}, unread MFT records: {len(lostrec)}')

out = os.path.join(D, f'{NAME}.damaged-files.tsv')
rows.sort(key=lambda r: (r[0], r[1].lower()))
with open(out, 'w', encoding='utf-8-sig', newline='') as o:
    o.write('partition\tpath\tkind\tsize\tunreadable\tuntried\tsolid zone or hang\tareas\tfirst offset in file\n')
    for r in rows: o.write('\t'.join('' if v is None else str(v) for v in r) + '\n')
print('saved', out, 'rows', len(rows))
open(os.path.join(D, f'{NAME}.scrape-chunks.txt'), 'w').write('\n'.join(str(c) for c in sorted(personal)) + '\n')
print('blocks with personal files:', len(personal), 'of them partially read:', sum(1 for c in personal if m[c] == 6), 'untouched:', sum(1 for c in personal if m[c] not in (2, 6)))
