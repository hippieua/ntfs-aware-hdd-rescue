# ntfs-aware-hdd-rescue

Scripts and a field-tested procedure for getting files off a failing hard disk on Windows, without
booting Linux: a ddrescue-style imager in PowerShell that reads only the space NTFS actually uses,
tells you which **files** the unread sectors belong to, and goes back for those sectors with a
"run-up" read that recovered most of what plain retries could not.

This is not a product. It is the toolkit that came out of one real recovery (a 2 TB WD Green with
SMART status FAILED), cleaned up and published in case it saves someone else's family photos.
Read [docs/METHOD.md](docs/METHOD.md) before pointing it at a disk you care about.
If you work through an AI coding agent, [AGENTS.md](AGENTS.md) holds the safety rules it should follow.

## What it did on the disk it was written for

| | |
|---|---|
| Disk | 2 TB, 3.5", ~75,000 power-on hours, SMART FAILED, 1,265 reallocated and 872 pending sectors |
| Connection | USB-SATA bridge, Windows 11, PowerShell 7 |
| Used space | 797.5 GiB (free space was never read) |
| After the main passes (about 21 hours) | 510 MiB unread, touching 52 personal files |
| After targeted re-reads of personal files | **18 sectors (72 KiB) unread, in 8 personal files** |
| Left unread on purpose | about 338 MiB in films, installers and system files nobody asked for |

## Why not just ddrescue

If you can boot Linux and connect the disk over SATA, use GNU ddrescue - it is the reference tool
and this project borrows its strategy. This toolkit exists for the case where you have a Windows
machine, a USB adapter and a disk that is dying now. It adds three things on top of the basic idea:

1. **Used space first.** The NTFS volume bitmap is read at the start; free space is skipped (or
   left for last). On a half-empty disk this halves the stress on the drive.
2. **Damage is reported as files, not offsets.** `map-bad-files.py` parses NTFS inside the image and
   lists every file that overlaps an unread area, with byte counts. You then decide which files are
   worth more hours of the disk's remaining life and feed only those back to the reader.
3. **Run-up retries.** A sector that fails 8-9 times in a row when read alone often reads when the
   head arrives differently. Reading the 64 KiB of healthy neighbours immediately before it and then
   the sector itself worked best. Details and numbers are in the method document.

## Requirements

- Windows 10/11, [PowerShell 7](https://github.com/PowerShell/PowerShell) (`pwsh`), an elevated prompt
- Python 3 for the NTFS tools; `numpy` and `Pillow` only for `draw-polar.py`
- The failing disk on a **USB** adapter (the scripts deliberately look only at USB disks)
- Somewhere to put an image the full size of the disk (a NAS share works; the image is a plain raw file)

## Quick start

```powershell
# 1. Find the disk: serial number and exact size in bytes
Get-Disk | Format-List Number, FriendlyName, SerialNumber, Size, BusType

# 2. Image the used areas. Safe to interrupt with Ctrl+C and start again - it resumes from the map.
pwsh -File .\scripts\image-hdd.ps1 -Serial <SERIAL> -Size <BYTES> -OutDir \\nas\share\images -Name mydisk -SkipFree

# 3. See which files are damaged
python .\scripts\map-bad-files.py --image \\nas\share\images\mydisk.img --name mydisk

# 4. Go back for the blocks that hold files you care about
pwsh -File .\scripts\scrape-loop.ps1 -Serial <SERIAL> -Size <BYTES> -OutDir \\nas\share\images -Name mydisk -Passes 3

# 5. Go back for individual sectors of chosen files (path fragment, case-insensitive)
python .\scripts\map-bad-files.py --image \\nas\share\images\mydisk.img --name mydisk "\users\"
pwsh -File .\scripts\retry-sectors.ps1 -Serial <SERIAL> -Size <BYTES> -OutDir \\nas\share\images -Name mydisk -Rounds 40
```

State files (`mydisk.map.bin`, `.used.bin`, `.bad.txt`, `.log`) are kept next to the scripts by
default (`-StateDir`). Back them up before every new series; they are tiny and they are your progress.

## Scripts

**Imaging the failing disk**

| Script | What it does |
|---|---|
| `image-hdd.ps1` | The main imager. Passes: forward, postponed forward, postponed from the end, holes, splitting to 64 KiB and 4 KiB. `-Scrape` reprocesses dead zones and partially read blocks. Resumable. |
| `scrape-loop.ps1` | Runs `image-hdd.ps1 -Scrape` several times over the blocks listed in `<name>.scrape-chunks.txt`. |
| `retry-sectors.ps1` | Repeated reads of individual 4 KiB sectors with three different head approaches, in rounds. |
| `map-bad-files.py` | Maps unread areas to NTFS file paths. Writes `<name>.damaged-files.tsv`, `<name>.scrape-chunks.txt` and, given a path fragment, `<name>.retry-sectors.txt`. |
| `extract-file.py` | Pulls one file out of the image by name, without mounting it. |
| `draw-map.ps1`, `draw-polar.py` | Pictures of the read map: a flat grid and a platter-like polar view. |
| `usb-reset.ps1` | Rescans devices and restarts the USB hub when the adapter drops off the bus. |
| `image-disk.ps1` | Plain sector-by-sector imager for a healthy disk (used for the system SSD). |

**Putting the data onto a new disk**

| Script | What it does |
|---|---|
| `write-image.ps1` | Writes a raw image to a new, empty disk. **Erases the target.** Chooses it by serial, model and size, writes the partition table last, verifies a sample. |
| `finish-system-disk.ps1` | For a restored Windows (BIOS/MBR) system image: `chkdsk /F`, active flag, BCD via `bcdboot` with a manual `bcdedit` fallback, and a data partition in the remaining space. |
| `copy-data.ps1` | `robocopy` from the mounted image to the new partition, keeping ACLs, owners and timestamps. |
| `find-dups.ps1` | Lists byte-identical duplicate files (size + SHA-256). Deletes nothing. |

## Safety rules that mattered

- Never let Windows "scan and fix" the failing disk. No `chkdsk`, no SMART self-tests, no surface
  scanners with remap or erase. Every write and every long test costs sectors.
- Do not poll SMART while a read pass is running - on a struggling drive it can stall the bus.
- Image first, repair the copy. All file-system repair in this project was done on the image or on
  the new disk, never on the patient.
- Check the target twice before `write-image.ps1`. Some USB-SATA bridges report **their own** serial
  number for whatever disk is plugged in; the new blank disk can show the same serial the dying one had.
- Keep the old disk until the recovered files have been opened and checked.

## Limitations

- NTFS only, MBR or GPT, source disk on USB only.
- Layout assumptions tuned on one 2 TB drive: 4 MiB map blocks, 4096-byte physical sectors. The
  picture scripts have 2 TB axis ticks hard-coded.
- `map-bad-files.py` does not parse `$ATTRIBUTE_LIST` contents and reports resident data only as an
  unread MFT record. `extract-file.py` handles plain non-resident files only (not compressed,
  encrypted or resident ones) and looks files up by bare name.
- `map-bad-files.py` decides what goes into `scrape-chunks.txt` with a hard-coded filter that skips
  `\video\`, `\music\`, system paths and a few extensions. Edit it for your own priorities.
- The English versions of the scripts were translated from the originals that did the actual
  recovery. `image-hdd.ps1`, `retry-sectors.ps1` and the picture scripts were re-run in their built-in
  test mode (a file with simulated bad ranges instead of a disk); the rest were only syntax-checked.
  None of the English versions has been **re-run against a failing disk**. Log-message wording
  changed in translation, so they will not resume a run started with different wording.
- No warranty. A dying disk can stop responding at any moment, with any tool.

## License

MIT - see [LICENSE](LICENSE).
