# Instructions for AI agents

You are helping someone recover files from a failing hard disk using the scripts in this repository.
The disk may have only a limited number of reads left, and the person may have no other copy of the
data. A wrong command here is not a failed build - it can destroy the only copy of family photos.
Read [docs/METHOD.md](docs/METHOD.md) before acting; it explains why each rule below exists.

## Hard rules

1. **Never write to the failing disk.** No `chkdsk`, no `Repair-Volume`, no `format`, no `diskpart clean`,
   no SMART self-tests, no surface scanners with remap or erase, no "scan and fix" offered by Windows.
   If the user asks for one of these on the failing disk, explain the risk and decline.
2. **Do not query SMART while a read pass is running.** Read it once before imaging and leave it alone.
3. **The image is the only copy.** Do not modify `<name>.img` except through `image-hdd.ps1` and
   `retry-sectors.ps1`. For anything that needs write access, use a copy or a write-cache/delta mount.
4. **Look at the target before anything destructive, and ask.** This applies to deleting or
   overwriting files, deleting state files or delta files, and above all to `write-image.ps1`, which
   erases a whole disk. State the disk number, model, size and serial you are about to write to and
   wait for an explicit yes. Approval for one operation does not carry over to the next.
5. **Do not start long operations on your own.** A new read series, a full-disk copy or a scrape pass
   costs hours and disk life. Propose it, give an estimate, and start only when asked.
6. **Never handle credentials.** If a network share or elevation needs a password, the user types it
   themselves (for example `net use ... *`). Do not ask for it in chat or put it in a command.
7. **Report honestly.** Give the count of unread sectors and affected files as measured, say what was
   not verified, and never describe a file as recovered unless it was actually read without gaps.

## Identifying disks

- Select the source by **serial number and exact byte size** from
  `Get-Disk | Format-List Number, FriendlyName, SerialNumber, Size, BusType`. Never rely on the disk
  number or drive letter: both change after a USB reconnect.
- Some USB-SATA bridges report the bridge's own serial for every disk plugged into them. A new blank
  disk on the same adapter can show the same serial as the failing one. Always confirm model and size
  too, and never have the failing disk and a write target attached through the same kind of bridge
  at the same time.
- A drive mounted by an image mounter may be invisible to `Get-Volume` and `Get-Disk`; check labels
  with `[IO.DriveInfo]::new('F:\').VolumeLabel`.

## Running the scripts

- Windows, PowerShell 7 (`pwsh`). Raw disk access needs elevation. If your session is not elevated,
  start the script with `Start-Process pwsh -Verb RunAs -ArgumentList ...` so the user confirms the
  elevation prompt; send output to a log file, because you will not see that window.
- You usually cannot stop an elevated process you started; the user stops it with Ctrl+C in its
  window. All scripts are safe to interrupt and resume from their state files.
- An elevated process may not see the user's mapped network drive letters. Use UNC paths
  (`\\server\share\...`) in script arguments.
- Do not open the image for writing while it is mounted. Ask the user to dismount first.
- Watch for completion by the log markers: `DONE.` (`image-hdd.ps1`, `image-disk.ps1`),
  `TARGETED READ FINISHED` (`retry-sectors.ps1`), `PASS SERIES FINISHED` (`scrape-loop.ps1`),
  `IMAGE WRITTEN.` / `IMAGE WRITE ERROR` (`write-image.ps1`).
- Before every new read series, copy `<name>.map.bin`, `<name>.bad.txt` and
  `<name>.damaged-files.tsv` into a new `before-N` folder. They are small and they are the progress.
- `image-hdd.ps1` and `retry-sectors.ps1` have a test mode (`-TestSrc <file>`, with `-TestBad` or
  `-TestFail` to simulate errors). Use it to check a change; never test on the real failing disk.

## Order of work

1. Record the disk's identity and SMART once. Agree with the user which folders matter.
2. `image-hdd.ps1 -SkipFree` until `DONE.`. Do not add free space unless asked.
3. `map-bad-files.py` to turn unread ranges into a list of files. Show the user the list.
4. Let the user choose which files are worth more reads. Then `scrape-loop.ps1` for those blocks and
   `retry-sectors.ps1` for individual sectors.
5. After each series, run `map-bad-files.py` again and report the change. When a 40-round series
   yields only a few sectors, say so and recommend stopping rather than continuing by default.
6. Repair and reorganise only on the image or on the new disk.

## Changing the code

- These scripts were tuned on a real dying drive. Keep skip distances, budgets, pass order and file
  formats as they are unless the user asks for a change and understands it alters behaviour.
- Some scripts parse log lines written by others (`draw-map.ps1` and `draw-polar.py` read
  `image-hdd.ps1` messages; `image-hdd.ps1` re-reads its own `Read failure at offset N (error 1117`
  lines on start-up). If you reword a log message, update every regex that matches it.
- State file formats are shared contracts: `map.bin` codes 0-7, `bad.txt` lines
  `offset<TAB>length<TAB>bad|untried`.
- Keep the repository free of personal data: no real serial numbers, host names, IP addresses, user
  names or file names from a recovered disk. Never commit images, maps, logs or TSV reports
  (`.gitignore` covers the usual ones).
- Sizes in messages are binary (GiB/MiB/KiB). A map block is 4 MiB, a sector is 4096 bytes.
