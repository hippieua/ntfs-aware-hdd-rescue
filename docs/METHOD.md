# Method

How the recovery was actually run, what worked, what did not, and the numbers behind it.
Units: GiB/MiB/KiB are binary. A map block is 4 MiB, a sector is 4096 bytes.

## 0. Principles

1. **The disk has a limited number of reads left.** Spend them on allocated space, then on the files
   that matter, in that order. Free space and replaceable files (films, installers) come last or never.
2. **Never write to the patient.** No `chkdsk`, no SMART self-tests, no remapping tools. The scripts
   open the disk read-only and set the Windows read-only attribute on it.
3. **Easy areas first.** A head that is fighting a bad zone is not reading good data. Jump away from
   trouble, come back later from the other side, split only at the end.
4. **Every step is resumable.** USB bridges drop off, machines crash, people close laptops. State is
   a one-byte-per-block map plus a list of unread ranges, rewritten atomically at every checkpoint.
5. **Measure in files.** "510 MiB unread" says nothing; "52 personal files touched" tells you what to do next.

## 1. Before reading

- Record SMART **once**, before imaging (`smartctl -x`), and then leave it alone. Do not query SMART
  during read passes.
- Get the serial number and exact byte size from `Get-Disk`. Both are used to find the disk again
  after every USB drop, so a different disk can never be picked up by accident.
- Decline every Windows offer to scan, fix or format the disk or any of its partitions.
- Disable console QuickEdit or do not click inside the window: selecting text with the mouse pauses
  a console program, and the imager silently stops. The scripts turn QuickEdit off themselves.
- Put the image on storage with at least disk size + 10 GiB free.

## 2. Main imaging: `image-hdd.ps1 -SkipFree`

The script reads the partition table, then the NTFS `$Bitmap` of each volume, and builds
`<name>.used.bin`: one byte per 4 MiB block, used or free. Partitions under 1 GiB and anything that
is not understood count as used. With `-SkipFree` only used blocks are ever read.

Map states (`<name>.map.bin`, one byte per block):

| Code | Meaning |
|---|---|
| 0 | free space |
| 1 | used, not tried yet |
| 2 | read |
| 3 | postponed (skipped after a nearby error) |
| 4 | read error on the whole block |
| 5 | "hole": left between two errors |
| 6 | read partially; the unread ranges are in `<name>.bad.txt` |
| 7 | dead zone: the disk hung here, do not touch until `-Scrape` |

Passes, in order:

1. **Forward**, 4 MiB reads, no retries.
   - Read error: mark the block bad and skip the next 16 blocks (64 MiB); the skip doubles on
     repeated errors up to 256 blocks (1 GiB).
   - Hang (Windows error 1117, usually followed by the bridge dropping off USB): mark the block dead
     and jump 512 blocks (2 GiB), doubling up to 8192 (32 GiB).
   - Slow read (over 8 s per block, or a run of blocks over 1 s): skip ahead as well. Slow zones
     are where errors are about to appear, and crawling through them wastes hours.
2. **Postponed, forward again.** The first blocks after any pause or jump often fail only because
   the drive was repositioning. A second forward pass picks those up cheaply and leaves a range as
   soon as it errors or slows down.
3. **Postponed, from the end backwards.** Approaching a bad zone from the far side reads up to its
   other edge. At the first error the rest of the range becomes a "hole".
4. **Holes**, each block once. Eight consecutive errors or a hang turn the rest of the range into a
   dead zone.
5. **Splitting.** Bad blocks are re-read in 64 KiB pieces, failing pieces in 4 KiB sectors, with a
   budget of 16 errors per block. A bad block with bad neighbours on both sides is declared dead
   without splitting: it is inside a damaged area and would burn the budget for nothing.

A checkpoint (flush image, save map and bad list) happens every 256 blocks or 60 seconds. If the
destination disappears, pending blocks are rolled back and the script waits for it. If the source
disappears, the script waits for a disk with the same serial and size to come back.

On start-up the script also re-reads its own log: every block where the disk hung earlier is marked
dead before anything else is read, so a restart never walks into the same hang twice.

**What this gave on the 2 TB disk** (797.5 GiB used):

| Stage | Time | Read so far |
|---|---|---|
| Forward | 6.5 h | 695 GiB (87.2 %) |
| Postponed forward + from the end | 4 h | 763 GiB |
| Holes | 4 h | 793 GiB |
| Splitting 64 KiB -> 4 KiB | 7 h | 797.0 GiB, 510 MiB unread |

## 3. Turn offsets into files: `map-bad-files.py`

The script parses the MFT inside the image (so the MFT itself must have been read - check that
first) and intersects every non-resident attribute's cluster runs with the unread ranges. Output:

- `<name>.damaged-files.tsv` - one row per damaged file or metadata object: path, kind, size, bytes
  unreadable / untried / inside a solid bad zone, number of areas, first damaged offset in the file.
- `<name>.scrape-chunks.txt` - 4 MiB block numbers that hold damaged files passing the priority
  filter (by default everything except media folders, system paths and a few extensions).
- `<name>.retry-sectors.txt` - only when called with a path fragment: disk offsets of the unread
  ranges of matching files.

At this point the question changes from "how much of the disk" to "which files": here 510 MiB of
unread data touched 52 personal files, 159 MiB in total, and the rest was replaceable.

## 4. Scrape only what matters: `image-hdd.ps1 -Scrape -OnlyList`

`-Scrape` reopens dead zones and partially read blocks with practically no error limits, so it must
be pointed at a short list. `scrape-loop.ps1` runs it several times over `scrape-chunks.txt` with a
budget of 48 errors per block per pass.

Repeated passes kept paying off for a while and then flattened:

| After pass | Unread sectors in personal files | Files |
|---|---|---|
| start | - | 52 |
| 1 | 275 | 36 |
| 2 | 201 | |
| 3 | 157 | |
| 4 | 103 | 28 |

## 5. Run-up retries: `retry-sectors.ps1`

The main finding of the whole exercise. A sector that fails many times in a row when requested on
its own is frequently readable if the head reaches it differently. The script works in rounds; in
each round every still-unread 4 KiB sector gets one preparatory read (result ignored) and then one
read of the sector itself. Three approaches rotate:

| Approach | Preparatory read | Share of rounds |
|---|---|---|
| **Run-up** | the 64 KiB immediately before the sector, so the target read is sequential | every second round |
| From the start side | 4 KiB at target - 128 MiB (long seek towards higher LBAs) | every fourth |
| From the end side | 4 KiB at target + 128 MiB (long seek towards lower LBAs) | every fourth |

Odd rounds walk the list in ascending order, even rounds in descending order, so each sector is also
approached from both directions relative to its neighbours in the list.

Observations:

- **Run-up worked best** by a wide margin. The likely reason is that a sequential read lets the
  drive stay on track and settle before the weak sector arrives, instead of seeking straight onto it.
- The long-seek approaches helped occasionally.
- A bare repeated read with no approach recovered **nothing** in dozens of attempts - which is what
  most "retry N times" options in imaging tools do.
- Returns fall off quickly:

| Series (40 rounds each) | Unread sectors | Files |
|---|---|---|
| before | 87 | 28 |
| 1 | 34 | |
| 2 | 21 | |
| 3 | 18 | 8 |

  The last series gained 3 sectors in 40 rounds; six of the eight remaining files had not moved in
  roughly a hundred attempts per sector. That is the signal to stop.

- One archive that mattered was read to zero unread sectors this way and then verified by its own CRCs -
  a file with an internal checksum is the only place where "recovered" can be proven.

Before each series copy `map.bin`, `bad.txt` and the TSV into a `before-N` folder. After it, run
`map-bad-files.py` again and copy the state files next to the image.

## 6. When to stop, and what is left

- Remaining options, in order of cost: more series (expect about one sector per 13 rounds or
  worse), leaving the drive powered off for a day and trying again, connecting it directly over
  SATA under Linux with ddrescue (different firmware timeouts, direct ATA commands).
- Unread sectors are zeros in the image. A photo or video with one zeroed 4 KiB sector usually still
  opens, with a glitch; an archive or database may not.
- Keep the list of damaged files with the recovered data, so that in five years someone knows why
  that one video stutters.

## 7. Working with the image

- **Mounting read-only** with OSFMount (or any image mounter) is enough for copying files out.
- **Mounting writable without changing the image**: OSFMount "Physical Disk Emulation" with a write
  cache keeps all changes in a delta file next to the image; deleting the delta returns the original.
  "Logical Drive Emulation" offers only direct writes - do not use it on your only copy.
  If the image lives on a network share, the driver creates the delta as the SYSTEM account, which
  has no access to the share ("Access is denied"); the share has to be connected from a SYSTEM
  console (`psexec -s -i cmd`, then `net use \\server\share /user:<name> *`).
- A drive mounted through logical emulation may not appear in `Get-Volume`/`Get-Disk`; use
  `[IO.DriveInfo]` to check its label.
- Scripts that write to the image and a mounted image cannot coexist: dismount first.

## 8. Moving to a new disk

Used here for a machine with a small system SSD and the failed data HDD, both replaced by one 1 TB SSD.

1. `write-image.ps1` - raw-write the (healthy) system disk image to the new disk. The first 4 MiB,
   with the partition table, is written last, so Windows does not mount half-written volumes
   mid-copy. 128 GB took 9 minutes over USB.
2. `finish-system-disk.ps1` - `chkdsk /F` on the restored volume, set the partition active, rebuild
   the boot store. `bcdboot` failed on this Windows 7 volume; the script then builds the BCD store by
   hand with `bcdedit` (boot manager entry plus one OS loader entry). Then it creates an NTFS data
   partition in the remaining space.
3. `copy-data.ps1` - `robocopy /E /COPYALL /DCOPY:DAT /B /XJ` from the mounted image to the new data
   partition. `/COPYALL` with backup privilege (`/B`) carries ACLs and owners across even though the
   SIDs belong to another machine, so on the original PC the folders open as before.
4. `find-dups.ps1` - optional clean-up list of byte-identical files.

The disk booted on the original machine on the first try. Things worth knowing beforehand:

- Windows 7 will not boot through a USB adapter, so a USB boot test proves nothing.
- Do not change the SATA mode (AHCI/IDE) in the firmware setup; that gives a `0x7B` stop error.
- Carry a Windows 10 install USB stick for `bootrec`/`bcdboot` in case the boot store needs
  rebuilding on site. It was not needed.

## 9. Things that went wrong along the way

| What | Consequence | Fix |
|---|---|---|
| Mouse selection in the console (QuickEdit) | imager paused for hours | scripts disable QuickEdit |
| USB bridge dropped off after a hang | read handle dead | wait for the same serial + size, reopen, continue |
| Blue screen on the imaging PC | interrupted run | atomic state files; resumed from the map |
| State file replace failed under a network hiccup | script crashed mid-series | retries around the replace |
| USB bridge reports its own serial for any disk | new blank disk had the dying disk's serial | check model and size as well |
| `[math]::Min(4MB, $len - $pos)` in PowerShell | Int32 overflow on a 128 GB image | cast both sides to `[long]` |

None of them cost data: the map on disk was consistent every time.
