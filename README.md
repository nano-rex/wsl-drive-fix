# wsl-drive-fix

`fix-wsl-drives.sh` remounts Windows drives that WSL has lost.

## The problem

A USB disk drops out for a moment (a loose cable, enclosure power, a hub) and
comes back. Windows remounts it and Explorer works, but inside WSL:

```
$ ls /mnt/g
ls: cannot access '/mnt/g': No such device
```

The `/mnt/<letter>` drvfs mount still points at the device that went away.
`chkdsk`, the disk's health and the files are all fine; only WSL's mount is stale.

### Why a plain remount sometimes "doesn't work"

With systemd enabled, the terminals you open live in PID 1's **mount
namespace**. A command started another way, for example
`ssh pc 'wsl -u root -e ...'`, can land in a *different* namespace. Remounting
there fixes only that view; your terminals still say "No such device". The
script therefore remounts inside PID 1's namespace by default (`nsenter -t 1 -m`).

## Usage

Inside WSL:

```bash
sudo ./fix-wsl-drives.sh            # check every drive Windows has, remount the stale ones
sudo ./fix-wsl-drives.sh g k        # only G: and K:
sudo ./fix-wsl-drives.sh --dry-run  # report only
sudo ./fix-wsl-drives.sh --prune    # also unmount /mnt/<x> whose drive Windows no longer has
```

From another machine, over the Windows PC's OpenSSH server:

```bash
ssh user@pc 'wsl -u root -e bash -s' < fix-wsl-drives.sh
ssh user@pc 'wsl -u root -e bash -s -- --dry-run g k' < fix-wsl-drives.sh
```

Example output:

```
f: ok
g: stale -> remounted, ok
k: stale -> remounted, ok
o: stale, drive gone from Windows (use --prune to unmount)
remounted: 2, failed: 0
```

| Option | Meaning |
| --- | --- |
| `-n, --dry-run` | Report only. |
| `-p, --prune` | Unmount stale mounts whose drive letter Windows no longer has. |
| `-H, --here` | Work in the current mount namespace instead of PID 1's. |
| `-t, --target PID` | Work in the mount namespace of `PID` (default 1). |
| `-u, --uid` / `-g, --gid` | Owner of remounted drives (default `$SUDO_UID`/`$SUDO_GID`, else 1000). |

The exit status is non-zero if any remount failed.

## How it works

1. Asks Windows for its drive letters through interop (`powershell.exe Get-PSDrive`).
   If interop is unavailable it falls back to the letters already mounted under `/mnt`.
2. For each letter, checks `/mnt/<letter>` in the target namespace: **ok**,
   **stale** (mounted but `ls` fails) or **unmounted**.
3. Stale or unmounted letters that Windows has are lazily unmounted (`umount -l`,
   so nothing holding the old mount breaks) and mounted again with
   `mount -t drvfs X: /mnt/x -o uid=…,gid=…`, then checked again.

Restarting WSL (`wsl --shutdown`) also fixes it, but stops everything running in
WSL; this script doesn't.

## Other tips

- Repeated drop-outs are a power or cable problem. Check the enclosure's power
  supply and cable, and avoid hubs.
- Windows event 158 ("Disk N has the same disk identifiers as one or more
  disks") is harmless with multi-bay USB enclosures that report one serial number for every bay.
- `chkdsk X: /scan` runs an online, read-only file-system check without taking the drive offline.
