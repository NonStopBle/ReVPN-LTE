#!/usr/bin/env bash
# get_firmware.sh — Step 0+1 of rooting the HiMI/UFI MSM8916 dongle (README §2.1).
#
# Takes a FULL EDL backup of every partition, records hashes of the
# irreplaceable ones (IMEI / RF calibration), and extracts the stock boot image
# ready for patch_firmware.sh. Read-only on the device — it never writes flash.
#
#   ./get_firmware.sh [BACKUP_DIR]        (default: ./firmware-backup-<date>)
#
# Device must already be in EDL mode (lsusb shows 05c6:9008). To get there:
#   adb reboot edl        — or short GND+D+ on the USB connector
#
# Env overrides: EDL=/path/to/edl   (default: $HOME/tools/edlenv/bin/edl or PATH)
set -euo pipefail

# ── locate the edl tool ───────────────────────────────────────────────────────
EDL="${EDL:-}"
if [ -z "$EDL" ]; then
  if [ -x "$HOME/tools/edlenv/bin/edl" ]; then EDL="$HOME/tools/edlenv/bin/edl"
  elif command -v edl >/dev/null 2>&1;    then EDL="$(command -v edl)"
  else echo "!! edl not found — set EDL=/path/to/edl (github.com/bkerler/edl)"; exit 1; fi
fi
[ -x "$EDL" ] || { echo "!! edl not executable: $EDL"; exit 1; }

# ── backup destination ────────────────────────────────────────────────────────
BK="${1:-$(pwd)/firmware-backup-$(date +%Y%m%d)}"
mkdir -p "$BK"
BK="$(cd "$BK" && pwd)"

# critical, non-regenerable partitions (IMEI + radio calibration)
CRITICAL="modem modemst1 modemst2 fsg fsc persist sec"

echo "== sanity =="
echo "   edl    : $EDL"
echo "   backup : $BK"
free_kb=$(df -Pk "$BK" | awk 'NR==2{print $4}')
[ "${free_kb:-0}" -ge 4194304 ] || echo "   WARN: < 4 GB free on backup volume — eMMC is ~3.6 GiB"
lsusb | grep -i 05c6:9008 >/dev/null || {
  echo "!! Device NOT in EDL (05c6:9008). Enter EDL first:"
  echo "     adb reboot edl      (or short GND+D+ on the USB connector)"
  exit 1
}
echo "   device : in EDL (05c6:9008) OK"

# ── full dump of every partition + rawprogram xml ─────────────────────────────
echo "== reading all partitions (this takes a while) =="
sudo "$EDL" rl "$BK" --memory=emmc --genxml

test -f "$BK/boot.bin" || { echo "!! boot.bin not produced — dump failed"; exit 1; }

# ── hashes of the irreplaceable partitions ────────────────────────────────────
echo "== recording hashes of critical partitions =="
( cd "$BK"
  : > SHA256SUMS.critical
  for p in $CRITICAL; do
    if [ -f "$p.bin" ]; then sha256sum "$p.bin" >> SHA256SUMS.critical
    else echo "   WARN: $p.bin missing from dump"; fi
  done
)
cat "$BK/SHA256SUMS.critical"

# ── extract the stock boot image for patching ─────────────────────────────────
cp "$BK/boot.bin" "$BK/boot.img"
echo "   boot.img : $(stat -c%s "$BK/boot.img") bytes  (sha1 $(sha1sum "$BK/boot.img" | cut -d' ' -f1))"

cat <<EOF

Backup complete in:
  $BK

NEXT STEPS
  1. Copy this whole folder to a SECOND disk — modem/fsg/modemst*/persist/sec
     hold your IMEI and RF calibration and CANNOT be regenerated.
  2. Build (and optionally flash) the ro.secure=0 boot image:
       BK="$BK" ./patch_firmware.sh            # build only
       BK="$BK" ./patch_firmware.sh --flash     # build + flash + verify + reset
EOF
