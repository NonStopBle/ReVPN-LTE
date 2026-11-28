#!/usr/bin/env bash
# install.sh — one-command installer: plug in the LTE modem and follow the prompts.
#
#   ./install.sh            # full guided install (root → build → deploy → start)
#   ./install.sh --no-root  # skip the rooting stage (modem already rooted)
#
# What it does, in order:
#   1. Checks/installs PC tools (adb, cross-compiler, cmake, python3, edl).
#   2. Waits for you to plug in the modem and finds it over adb.
#   3. If adb is NOT root: backs up the firmware over EDL and flashes the
#      ro.secure=0 boot patch (get_firmware.sh + patch_firmware.sh --flash).
#      If the modem refuses `adb reboot edl`, it asks you to short D+ to GND.
#   4. Clones ReVPN, applies revpn-lowmem.patch, cross-builds a static armhf engine.
#   5. Pushes the engine + manager (deploy.sh) and starts the web UI on :8080.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
HERE=$PWD

SKIP_ROOT=0; [ "${1:-}" = "--no-root" ] && SKIP_ROOT=1
DST=/data/local/tmp
c_ok=$'\e[32m'; c_warn=$'\e[33m'; c_err=$'\e[31m'; c_b=$'\e[1m'; c_0=$'\e[0m'
say()  { echo "${c_b}==>${c_0} $*"; }
ok()   { echo "   ${c_ok}✔${c_0} $*"; }
warn() { echo "   ${c_warn}!${c_0} $*"; }
die()  { echo "   ${c_err}✘ $*${c_0}"; exit 1; }
pause(){ read -rp "   Press ENTER when ready... " _; }

in_edl()   { lsusb | grep -qi 05c6:9008; }
adb_up()   { adb get-state 2>/dev/null | grep -q device; }
adb_root() { [ "$(adb shell id -u 2>/dev/null | tr -d '\r')" = 0 ]; }

# ── 1. PC tools ───────────────────────────────────────────────────────────────
say "Step 1/5 — checking PC tools"
need=()
for t in adb:adb arm-linux-gnueabihf-g++:g++-arm-linux-gnueabihf cmake:cmake git:git \
         python3:python3 cpio:cpio gzip:gzip lsusb:usbutils; do
  command -v "${t%%:*}" >/dev/null || need+=("${t#*:}")
done
if [ ${#need[@]} -gt 0 ]; then
  warn "installing: ${need[*]}"
  sudo apt-get update && sudo apt-get install -y "${need[@]}"
fi
EDL="${EDL:-}"
if [ -z "$EDL" ]; then
  if [ -x "$HOME/tools/edlenv/bin/edl" ]; then EDL="$HOME/tools/edlenv/bin/edl"
  elif command -v edl >/dev/null; then EDL="$(command -v edl)"; fi
fi
if [ -z "$EDL" ] && [ $SKIP_ROOT = 0 ]; then
  warn "edl not found — installing bkerler/edl into ~/tools/edlenv"
  python3 -m venv "$HOME/tools/edlenv"
  "$HOME/tools/edlenv/bin/pip" install -q "git+https://github.com/bkerler/edl"
  EDL="$HOME/tools/edlenv/bin/edl"
fi
export EDL
ok "tools ready"

# ── 2. find the modem ─────────────────────────────────────────────────────────
say "Step 2/5 — plug the LTE modem into a USB port now"
for i in $(seq 1 60); do adb_up || in_edl && break; sleep 2; done
if in_edl; then ok "modem is already in EDL mode (05c6:9008)"
elif adb_up; then ok "modem found over adb: $(adb get-serialno)"
else die "no modem seen. Check the cable/port, then run: adb devices"; fi

# ── 3. root ───────────────────────────────────────────────────────────────────
if [ $SKIP_ROOT = 0 ] && ! { adb_up && adb_root; }; then
  say "Step 3/5 — modem is not root: backup + flash the root boot patch"
  if ! in_edl; then
    warn "asking the modem to reboot into EDL..."
    adb reboot edl 2>/dev/null || true
    for i in $(seq 1 15); do in_edl && break; sleep 2; done
  fi
  while ! in_edl; do
    cat <<EOF
   ${c_warn}The modem did not enter EDL by itself. Do it by hand:${c_0}
     a) Unplug the modem.
     b) Take a pair of tweezers / a thin wire.
     c) On the modem's USB plug, ${c_b}short the D+ pin to GND${c_0}
        (USB-A pins left→right with contacts up: VBUS, D-, D+, GND —
         so D+ and GND are the two neighbouring pins on the right).
     d) While holding the short, plug the modem into the PC.
     e) Hold 2-3 s, then release. The LED stays off — that is normal.
EOF
    pause
    sleep 2; in_edl && break
    warn "still not in EDL (lsusb shows no 05c6:9008) — try again"
  done
  ok "in EDL"
  BK="$HERE/firmware-backup-$(date +%Y%m%d)"
  [ -f "$BK/boot.bin" ] || ./get_firmware.sh "$BK"
  ok "backup saved in $BK  (copy it somewhere safe — it holds your IMEI)"
  BK="$BK" ./patch_firmware.sh --flash
  say "waiting for the modem to boot back up..."
  adb wait-for-device
  adb_root || die "adb is still not root — see README Troubleshooting"
else
  say "Step 3/5 — root"
fi
ok "adb is root (uid 0)"

# ── 4. build ReVPN engine ─────────────────────────────────────────────────────
say "Step 4/5 — building ReVPN-engine for the modem (armhf, static)"
[ -d ReVPN ] || git clone https://github.com/NonStopBle/ReVPN
( cd ReVPN
  git apply --check ../revpn-lowmem.patch 2>/dev/null && git apply ../revpn-lowmem.patch || true
  cmake -S engine -B build-armhf \
    -DCMAKE_TOOLCHAIN_FILE="$HERE/toolchain-armhf.cmake" \
    -DCMAKE_BUILD_TYPE=MinSizeRel \
    -DMESHVPN_XDP=OFF -DMESHVPN_SODIUM=OFF -DMESHVPN_NATIVE=OFF -DMESHVPN_LTO=OFF \
    -DCMAKE_CXX_FLAGS="-DREVPN_LOWMEM -Os -ffunction-sections -fdata-sections -flto" \
    -DCMAKE_EXE_LINKER_FLAGS="-static -no-pie -static-libstdc++ -static-libgcc -Wl,--gc-sections -flto" >/dev/null
  cmake --build build-armhf -j"$(nproc)"
  arm-linux-gnueabihf-strip --strip-all build-armhf/ReVPN-engine )
file ReVPN/build-armhf/ReVPN-engine | grep -q "statically linked" || die "engine is not static"
ok "built $(du -h ReVPN/build-armhf/ReVPN-engine | cut -f1) static engine"

# ── 5. deploy + start web UI ──────────────────────────────────────────────────
say "Step 5/5 — installing onto the modem"
adb shell "[ -x $DST/busybox ]" || die "busybox missing at $DST/busybox — see README step 6"
adb push ReVPN/build-armhf/ReVPN-engine "$DST/ReVPN-engine" >/dev/null
adb shell chmod 755 "$DST/ReVPN-engine"
./deploy.sh >/dev/null
adb shell "$DST/busybox ps w | $DST/busybox grep -q '[h]ttpd -p 8080' || \
  $DST/busybox httpd -p 8080 -r 'ReVPN Manager' -h $DST/revpn-web/www -c $DST/revpn-web/httpd.conf"
ok "web manager running"

cat <<EOF

${c_ok}${c_b}Install complete!${c_0}
  1. Connect your PC/phone to the modem's Wi-Fi (or keep it on USB).
  2. Open  ${c_b}http://192.168.100.1:8080${c_0}   login: admin / admin  (change it!)
  3. Enter your ReVPN server address (e.g. 203.0.113.10:9000), a VPN IP
     (10.13.0.2), press Save, then Enable.
  No server yet? See README "Start the ReVPN server".
EOF
