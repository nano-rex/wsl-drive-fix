#!/usr/bin/env bash
# fix-wsl-drives.sh: remount Windows drives that WSL lost ("No such device").
#
# When a USB disk drops out and comes back, Windows remounts it but WSL's
# /mnt/<letter> stays pointed at the dead device. This script finds those
# stale drvfs mounts and remounts them.
#
# Under systemd the user's terminals live in PID 1's mount namespace, while
# `wsl -e ...` (e.g. over ssh) can get a different one, so a plain remount only
# fixes the caller's view. By default this script works inside PID 1's
# namespace, which is what the user's terminals see.

set -euo pipefail

usage() {
  cat <<USAGE
Usage: sudo $0 [options] [letters...]

Checks /mnt/<letter> for every drive Windows has (or only the letters given)
and remounts the ones that are stale or missing.

Options:
  -n, --dry-run     Only report; change nothing.
  -p, --prune       Also unmount stale /mnt/<letter> whose drive Windows no longer has.
  -H, --here        Work in the current mount namespace instead of PID 1's.
  -t, --target PID  Work in the mount namespace of PID (default 1).
  -u, --uid UID     Owner uid for remounted drives (default: \$SUDO_UID, else 1000).
  -g, --gid GID     Owner gid (default: \$SUDO_GID, else 1000).
  -h, --help        Show this help.

Examples:
  sudo $0                 # fix every stale drive
  sudo $0 g k             # only G: and K:
  sudo $0 --dry-run
  # from another machine over ssh (Windows OpenSSH):
  ssh user@pc 'wsl -u root -e bash -s' < $0
  ssh user@pc 'wsl -u root -e bash -s -- --dry-run g k' < $0
USAGE
}

DRY=0 PRUNE=0 TARGET=1 HERE=0
OWN_UID=${SUDO_UID:-1000} OWN_GID=${SUDO_GID:-1000}
LETTERS=()
while [ $# -gt 0 ]; do
  case "$1" in
    -n|--dry-run) DRY=1 ;;
    -p|--prune) PRUNE=1 ;;
    -H|--here) HERE=1 ;;
    -t|--target) TARGET=$2; shift ;;
    -u|--uid) OWN_UID=$2; shift ;;
    -g|--gid) OWN_GID=$2; shift ;;
    -h|--help) usage; exit 0 ;;
    [a-zA-Z]|[a-zA-Z]:) LETTERS+=("$(printf '%s' "${1%:}" | tr A-Z a-z)") ;;
    *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

[ "$(id -u)" -eq 0 ] || { echo "run as root (sudo, or wsl -u root)" >&2; exit 1; }

# Run a command inside the target mount namespace.
in_ns() {
  if [ "$HERE" -eq 1 ]; then "$@"; else nsenter -t "$TARGET" -m -- "$@"; fi
}

# Drive letters Windows currently has (lowercase). Uses interop; falls back to
# the letters already mounted under /mnt if Windows can't be asked.
windows_letters() {
  local ps out
  for ps in powershell.exe /mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe; do
    if out=$(timeout 30 "$ps" -NoProfile -NonInteractive -Command \
        "(Get-PSDrive -PSProvider FileSystem | ? { \$_.Root -match '^[A-Z]:\\\\\$' }).Name" </dev/null 2>/dev/null) \
        && [ -n "$out" ]; then
      printf '%s\n' "$out" | tr -d '\r' | tr A-Z a-z | grep -E '^[a-z]$' | sort -u
      return 0
    fi
  done
  echo "warning: cannot ask Windows for its drives; checking existing /mnt mounts only" >&2
  WIN_UNKNOWN=1
  in_ns awk '$3=="9p" || $3=="drvfs" {print $2}' /proc/mounts | sed -n 's#^/mnt/\([a-z]\)$#\1#p' | sort -u
}

# ok | stale | unmounted
state_of() {
  local d=/mnt/$1
  if ! in_ns awk -v m="$d" '$2==m {f=1} END {exit !f}' /proc/mounts; then echo unmounted; return; fi
  if in_ns timeout 15 ls "$d" </dev/null >/dev/null 2>&1; then echo ok; else echo stale; fi
}

remount() {
  local l=$1 U
  U=$(printf '%s' "$l" | tr a-z A-Z)
  in_ns umount -l "/mnt/$l" 2>/dev/null || true
  in_ns mkdir -p "/mnt/$l"
  in_ns mount -t drvfs "$U:" "/mnt/$l" -o "uid=$OWN_UID,gid=$OWN_GID"
}

WIN_UNKNOWN=0
mapfile -t WIN < <(windows_letters)
win_has() { printf '%s\n' "${WIN[@]}" | grep -qx "$1"; }

if [ ${#LETTERS[@]} -eq 0 ]; then
  mapfile -t LETTERS < <( { printf '%s\n' "${WIN[@]}"
    in_ns awk '{print $2}' /proc/mounts | sed -n 's#^/mnt/\([a-z]\)$#\1#p'; } | sort -u)
fi

fixed=0 failed=0
for l in "${LETTERS[@]}"; do
  s=$(state_of "$l")
  if [ "$WIN_UNKNOWN" -eq 1 ] || win_has "$l"; then
    case "$s" in
      ok) echo "$l: ok" ;;
      *)
        if [ "$DRY" -eq 1 ]; then echo "$l: $s (would remount)"; continue; fi
        if remount "$l" && [ "$(state_of "$l")" = ok ]; then
          echo "$l: $s -> remounted, ok"; fixed=$((fixed+1))
        else
          echo "$l: $s -> REMOUNT FAILED" >&2; failed=$((failed+1))
        fi ;;
    esac
  else
    case "$s" in
      unmounted) echo "$l: not a Windows drive, not mounted" ;;
      ok) echo "$l: mounted but Windows has no $l: (left alone)" ;;
      stale)
        if [ "$PRUNE" -eq 1 ] && [ "$DRY" -eq 0 ]; then
          in_ns umount -l "/mnt/$l" && echo "$l: stale, drive gone -> unmounted"
        else
          echo "$l: stale, drive gone from Windows (use --prune to unmount)"
        fi ;;
    esac
  fi
done

echo "remounted: $fixed, failed: $failed"
[ "$failed" -eq 0 ]
