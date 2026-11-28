#!/usr/bin/env bash
# patch_firmware.sh — Step 2-4 of rooting the HiMI/UFI MSM8916 dongle (README §2.1).
#
# Takes the stock boot image from get_firmware.sh, flips ro.secure=1 -> 0 in the
# ramdisk's default.prop (so adbd comes up as uid 0, which can open /dev/tun),
# repacks it with the kernel + DTB byte-for-byte and a recomputed mkbootimg SHA1,
# and sanity-checks the round-trip. Only system tools are used (python3, cpio,
# gzip) — no third-party binary runs on your boot image.
#
#   BK=<backup-dir> ./patch_firmware.sh            # build boot-patched.img only
#   BK=<backup-dir> ./patch_firmware.sh --flash     # also flash + verify + reset + confirm root
#
# Flashing is the one irreversible step and is OPT-IN (--flash). A bad boot
# image can never lock you out of EDL (EDL lives below aboot), and stock is
# restorable with revert_firmware below — but nothing is written without --flash.
#
# Env: BK=backup dir holding boot.img (REQUIRED)   EDL=/path/to/edl
set -euo pipefail

FLASH=0
case "${1:-}" in
  --flash) FLASH=1 ;;
  "" ) ;;
  revert) FLASH=revert ;;
  *) echo "usage: BK=<dir> $0 [--flash|revert]"; exit 2 ;;
esac

# ── inputs ────────────────────────────────────────────────────────────────────
BK="${BK:-}"
[ -n "$BK" ] || { echo "!! set BK=<backup-dir> (the folder get_firmware.sh wrote)"; exit 1; }
BK="$(cd "$BK" && pwd)"
BOOT="$BK/boot.img"; [ -f "$BOOT" ] || BOOT="$BK/boot.bin"
[ -f "$BOOT" ] || { echo "!! no boot.img/boot.bin in $BK — run get_firmware.sh first"; exit 1; }

EDL="${EDL:-}"
if [ -z "$EDL" ]; then
  if [ -x "$HOME/tools/edlenv/bin/edl" ]; then EDL="$HOME/tools/edlenv/bin/edl"
  elif command -v edl >/dev/null 2>&1;    then EDL="$(command -v edl)"; fi
fi

for t in python3 cpio gzip zcat; do command -v "$t" >/dev/null || { echo "!! missing tool: $t"; exit 1; }; done

OUT="$BK/boot-patched.img"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT

# ── revert path (restore stock) ───────────────────────────────────────────────
if [ "$FLASH" = revert ]; then
  [ -x "${EDL:-/nonexistent}" ] || { echo "!! edl not found — set EDL="; exit 1; }
  lsusb | grep -i 05c6:9008 >/dev/null || { echo "!! device not in EDL (05c6:9008)"; exit 1; }
  echo "== restoring STOCK boot from $BK/boot.bin =="
  sudo "$EDL" w boot "$BK/boot.bin" --memory=emmc
  sudo "$EDL" r boot "$BK/boot-revert-readback.bin" --memory=emmc
  cmp "$BK/boot.bin" "$BK/boot-revert-readback.bin" && echo "REVERT VERIFY OK" \
    || { echo "!! REVERT VERIFY FAILED — do not reboot, re-run revert"; exit 1; }
  sudo "$EDL" reset || true
  exit 0
fi

echo "== 2a. split boot image (header / kernel / ramdisk / dtb) =="
cp "$BOOT" "$WORK/boot.img"
( cd "$WORK" && python3 - <<'PY'
import struct
d=open('boot.img','rb').read()
k,ka,r,ra,s,sa,t,p,dt=struct.unpack('<9I',d[8:44])   # sizes + page size p
pg=lambda n:(n+p-1)//p*p
ko=p; ro=ko+pg(k); so=ro+pg(r); dto=so+pg(s)
open('kernel','wb').write(d[ko:ko+k])
open('ramdisk.gz','wb').write(d[ro:ro+r])
if dt: open('dt.img','wb').write(d[dto:dto+dt])
print('   page',p,'kernel',k,'ramdisk',r,'dt',dt)
PY
)

echo "== 2b. unpack ramdisk, flip ro.secure, repack =="
mkdir "$WORK/rd"
( cd "$WORK/rd" && zcat ../ramdisk.gz | cpio -idm 2>/dev/null )
[ -f "$WORK/rd/default.prop" ] || { echo "!! default.prop not in ramdisk — unexpected boot layout"; exit 1; }
grep -q '^ro.secure=1' "$WORK/rd/default.prop" \
  || echo "   note: ro.secure=1 not found as-is (already patched? continuing)"
sed -i 's/^ro.secure=1/ro.secure=0/' "$WORK/rd/default.prop"
echo "   default.prop now:"; grep -E 'ro.secure|ro.debuggable' "$WORK/rd/default.prop" | sed 's/^/     /'
grep -q '^ro.secure=0' "$WORK/rd/default.prop" || { echo "!! ro.secure=0 not set — aborting"; exit 1; }
( cd "$WORK/rd" && find . | sort | cpio -o -H newc --owner=0:0 2>/dev/null ) | gzip -9 > "$WORK/ramdisk-new.gz"

echo "== 2c. rebuild boot image with patched ramdisk + recomputed SHA1 =="
( cd "$WORK" && OUT="$OUT" python3 - <<'PY'
import struct, hashlib, os
orig=open('boot.img','rb').read(); hdr=bytearray(orig[:2048])
p=struct.unpack('<I',hdr[36:40])[0]; dt=struct.unpack('<I',hdr[40:44])[0]
pg=lambda n:(n+p-1)//p*p
kernel=open('kernel','rb').read()
ramdisk=open('ramdisk-new.gz','rb').read()
dtb=open('dt.img','rb').read() if dt else b''
struct.pack_into('<I',hdr,16,len(ramdisk))               # ramdisk_size field
sha=hashlib.sha1()
for blob,size in [(kernel,len(kernel)),(ramdisk,len(ramdisk)),(b'',0)]:
    sha.update(blob); sha.update(struct.pack('<I',size))
if dt: sha.update(dtb); sha.update(struct.pack('<I',len(dtb)))
hdr[576:608]=sha.digest()+b'\x00'*(32-sha.digest_size)
out=bytearray(hdr)+b'\x00'*(pg(len(hdr))-len(hdr))
for blob in (kernel,ramdisk,b'',dtb):
    out+=blob+b'\x00'*(pg(len(blob))-len(blob))
open(os.environ['OUT'],'wb').write(out)
print('   wrote',os.environ['OUT'],len(out),'bytes; sha1',sha.hexdigest())
PY
)

echo "== sanity: ro.secure in the REBUILT image's ramdisk =="
( cd "$WORK" && OUT="$OUT" python3 - <<'PY'
import struct, gzip, io, os
d=open(os.environ['OUT'],'rb').read()
k,ka,r,ra,s,sa,t,p,dt=struct.unpack('<9I',d[8:44])
pg=lambda n:(n+p-1)//p*p
ro=p+pg(k); rd=gzip.decompress(d[ro:ro+r])
# find default.prop quickly inside the newc cpio without full unpack
i=rd.find(b'default.prop')
seg=rd[i:i+4096] if i>=0 else b''
ok=b'ro.secure=0' in rd
print('   round-trip ro.secure=0 present:', ok)
raise SystemExit(0 if ok else 1)
PY
) || { echo "!! patched image does NOT contain ro.secure=0 — not safe to flash"; exit 1; }

echo
echo "Built: $OUT"
echo "       sha1 $(sha1sum "$OUT" | cut -d' ' -f1)"

if [ "$FLASH" != 1 ]; then
  cat <<EOF

Build only (not flashed). To flash it:
  BK="$BK" ./patch_firmware.sh --flash
To revert to stock later:
  BK="$BK" ./patch_firmware.sh revert
EOF
  exit 0
fi

# ── flash (opt-in) ────────────────────────────────────────────────────────────
[ -x "${EDL:-/nonexistent}" ] || { echo "!! edl not found — set EDL=/path/to/edl"; exit 1; }
lsusb | grep -i 05c6:9008 >/dev/null || { echo "!! device not in EDL (05c6:9008) — enter EDL first"; exit 1; }

echo "== flashing boot partition =="
sudo "$EDL" w boot "$OUT" --memory=emmc
echo "== readback verify (only the bytes we wrote) =="
sudo "$EDL" r boot "$BK/boot-readback.bin" --memory=emmc
IMGSZ=$(stat -c%s "$OUT")
cmp -n "$IMGSZ" "$OUT" "$BK/boot-readback.bin" \
  && echo "VERIFY OK: first $IMGSZ bytes match" \
  || { echo "!! VERIFY FAILED — do NOT reboot; re-flash or run: BK=$BK $0 revert"; exit 1; }

echo "== reset and confirm root =="
sudo "$EDL" reset || true
if command -v adb >/dev/null 2>&1; then
  adb wait-for-device
  sleep 2
  echo -n "   adb id        : "; adb shell id 2>/dev/null || echo "(adb not ready yet)"
  echo -n "   ro.secure     : "; adb shell getprop ro.secure 2>/dev/null
  echo -n "   /dev/tun      : "; adb shell ls -l /dev/tun 2>/dev/null
else
  echo "   (adb not on PATH — after the dongle re-enumerates: adb shell id  -> expect uid=0)"
fi
echo "Done. Expect uid=0(root). If not booting, re-enter EDL and run: BK=$BK $0 revert"
