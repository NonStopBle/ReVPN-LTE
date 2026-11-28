# ReVPN on a 4G LTE Modem (Qualcomm MSM8916 / HiMI UFI)

Running [ReVPN](https://github.com/NonStopBle/ReVPN) directly on a cheap 4G LTE
USB modem/dongle, with a custom web page to manage it, built and tuned for the
dongle's very small memory / storage / CPU budget.

> **Status / honesty note.** This is a build-and-tune guide for a constrained
> embedded target, not a one-click install. Two hard prerequisites are called
> out up front ([§2](#2-prerequisites--the-two-blockers)) because without them
> nothing runs: the dongle has **no compiler** (so ReVPN must be cross-compiled
> on your PC) and ships **no root** (so it cannot open the TUN device as-is).
> The root blocker is **solved on this unit** by an EDL `ro.secure=0` boot patch
> — the full, verified procedure is [§2.1](#21-root-on-the-dongle-required-to-open-tun).
> Everything else assumes those are solved.

---

## 1. The target device

Values below are read from the actual dongle over `adb shell`.

| Property        | Value                                                        |
|-----------------|--------------------------------------------------------------|
| SoC             | Qualcomm MSM8916, 4× ARM Cortex-A53                          |
| CPU arch        | `armv7l` (32-bit userspace) → cross-target `armhf`          |
| Kernel          | Linux **3.10.28** SMP PREEMPT (vendor "HiMI" build)          |
| OS              | Android 4.4.4 userspace (`/system/bin/sh`), **non-root** shell (uid 2000) |
| RAM             | **393 MB total**, ~13 MB free + ~229 MB buff/cache, 192 MB zram swap |
| Storage         | `/data` 1.5 GB (writable), `/system` 775 MB (read-only)      |
| TUN device      | `/dev/tun` present (`crw-rw---- system:1016`) — **not world-openable** |
| IP forwarding   | `net.ipv4.ip_forward = 1` already on                         |
| Firewall        | `/system/bin/iptables` present                               |
| WireGuard       | **No** kernel module (`wlan.ko` only) — irrelevant, ReVPN is userspace/TUN |
| AF_XDP          | **Unavailable** — needs kernel ≥ 5.1, this is 3.10            |
| Web UI (stock)  | `/system/bin/himiwebserver` (root) on port 80, HTML baked into the binary |
| ADB serial      | reachable from PC; dongle NATs clients behind `192.168.100.1` |

**Consequences for ReVPN:**

- Build **MinSizeRel / `-Os`**, strip, and prefer static C++ runtime — storage
  and RAM are the binding constraints, not raw CPU.
- **Never** build with `--xdp` (kernel too old) — use the standard datapath.
- Run with **`--workers 1`** — 4 cores exist but free RAM does not; extra worker
  threads cost memory for little gain on a ~LTE-rate link.
- The modem's own uplink is the real bottleneck, so a lean single-threaded
  copy loop is plenty.

---

## 2. Prerequisites — the two blockers

### 2.1 Root on the dongle (required to open TUN)

ReVPN needs to create a TUN interface. On this device `/dev/tun` is owned by
`system` with mode `0660`, and the adb shell runs as uid 2000, which is **not**
in that group — so a non-root ReVPN will fail at interface creation. Software
root is not available here:

- `adb root` → refused (adbd stripped of root on this build)
- `setprop service.adb.root 1` → no effect
- no `su` / Magisk present

> **Firmware note.** This hardware is the MSM8916 "UZ801" family, but there are
> several firmware variants. Some (the classic UZ801, documented at
> [theXappy/UZ801-LTE-USB-MODEM](https://github.com/theXappy/UZ801-LTE-USB-MODEM))
> **ship rooted** — `adb shell` is already uid 0, or UART gives a working
> `su root`. **This particular unit does not**: it runs a locked "HiMI/UFI"
> build (web UI is `himiwebserver` with `/himiapi/json`, not the UZ801
> `POST /ajax {"funcNo":2001}` API), `adb shell` is uid 2000, and there is no
> `su`. So on this unit, root must be flashed in.

The path is **flashing a minimally-patched stock `boot.img` over Qualcomm
EDL** — specifically, flipping `ro.secure=1` → `ro.secure=0` in the boot
ramdisk's `default.prop`. On this KitKat build that one change makes `adbd`
start as **uid 0** at boot, which is all we need: a root adb shell can open
`/dev/tun`. This is smaller and far safer than Magisk here (see the box below)
and is **reversible** by reflashing the original `boot` partition.

> **Why not Magisk?** Magisk ≥ v26 requires Android 6.0+; this dongle is
> **Android 4.4.4 / kernel 3.10**. Magisk's `magiskinit` and its two-stage /
> overlay boot machinery assume a far newer system and would very likely fail
> to boot — a brick risk for no benefit, since we need no Magisk modules, only
> an openable TUN. The `ro.secure=0` ramdisk edit achieves the goal with a
> near-zero-risk change to a single partition.

> **Why not TWRP + SuperSU** (the [AlienWolfX](https://github.com/AlienWolfX/UZ801-USB-MODEM)
> method)? That targets the classic UZ801 v3.2 and starts with
> `fastboot boot twrp-...img`. On this HiMI unit fastboot is gutted
> (`fastboot getvar all` returns empty; `fastboot oem edl` → "unknown
> command"), so `fastboot boot` of an unflashed image will not work. EDL is the
> only usable door on this unit.

#### Scripted path (two `.sh` wrappers)

The whole procedure below is wrapped in two scripts in the repo root, so you
don't have to paste the steps by hand. The manual steps that follow remain the
reference — the scripts just run exactly them, with sanity checks.

```sh
# 1. Back up every partition + extract the stock boot image (read-only; never
#    writes flash). Device must be in EDL (05c6:9008) first: adb reboot edl
./get_firmware.sh [BACKUP_DIR]          # default ./firmware-backup-<date>

# 2. Patch ro.secure=1 -> 0 and rebuild boot (python3/cpio/gzip only). Build is
#    non-destructive; flashing is OPT-IN behind --flash.
BK=<BACKUP_DIR> ./patch_firmware.sh             # build boot-patched.img only
BK=<BACKUP_DIR> ./patch_firmware.sh --flash     # build + flash + verify + reset + check root
BK=<BACKUP_DIR> ./patch_firmware.sh revert      # restore the stock boot.bin
```

Both honor `EDL=/path/to/edl` (default `~/tools/edlenv/bin/edl` or `edl` on
`PATH`). `get_firmware.sh` records `SHA256SUMS.critical` for the non-regenerable
partitions and warns on a too-small backup disk; `patch_firmware.sh` re-reads
the rebuilt ramdisk to confirm `ro.secure=0` survived *before* it will flash,
verifies the readback after writing, and refuses to proceed on any mismatch.
The rebuilt image's kernel and DTB are byte-identical to stock and the ramdisk
differs only in `ro.secure` (plus build-time cpio mtimes / gzip framing, which
don't affect boot — `aboot` on this `user_debug=31` build verifies no boot
signature). If a flash ever leaves the dongle non-booting, re-enter EDL and run
the `revert` form — EDL sits below `aboot`, so it can't lock you out.

#### Step 0 — Enter EDL and take a full backup *first*

Two ways into EDL on this hardware:

- `adb reboot edl` (this unit honors it), **or**
- **hardware:** short `GND` + `D+` on the USB connector (confirmed on UZ801 v3.2
  boards). The device then enumerates as `05c6:9008` (Qualcomm HS-USB QDLoader).

There is also a **UART console** for recovery — the pin row on the side *without*
the SIM slot, 115200 8N1, no flow control. Useful if a flash leaves it
non-booting.

Confirm EDL, then dump every partition (especially `modem`, `fsg`,
`modemst1/2`, `persist`, `sec` — they hold the IMEI and radio calibration).
`edl` is bkerler's tool ([github.com/bkerler/edl](https://github.com/bkerler/edl)):

```sh
lsusb | grep 05c6:9008                       # Qualcomm QDLoader — you are in EDL
BK=/path/to/backup-dir                        # on a disk with ≥ 4 GB free
sudo edl rl "$BK" --memory=emmc --genxml      # dumps all partitions + rawprogram0.xml
# record hashes of the irreplaceable ones:
( cd "$BK" && sha256sum modem.bin modemst1.bin modemst2.bin fsg.bin fsc.bin \
    persist.bin sec.bin > SHA256SUMS.critical )
```

Keep a **second copy of this backup off the laptop.** `modem`/`fsg`/`modemst*`
cannot be regenerated; they are your IMEI and RF calibration.

#### Step 1 — Extract the stock boot image from the backup

The dump writes the `boot` partition as `boot.bin` (a standard Android boot
image: 2048-byte pages, kernel + gzip ramdisk + appended device-tree blob).

```sh
cp "$BK/boot.bin" boot.img
```

#### Step 2 — Unpack the ramdisk, patch `ro.secure`, repack

Done entirely with system tools (`cpio`, `gzip`, `python3`) — no third-party
binary is executed. The kernel and the appended DTB are copied **byte-for-byte**;
only `default.prop` inside the ramdisk changes.

```sh
# 2a. split header / kernel / ramdisk / dtb using the boot header fields
python3 - <<'PY'
import struct
d=open('boot.img','rb').read()
k,ka,r,ra,s,sa,t,p,dt=struct.unpack('<9I',d[8:44])   # sizes + page size p
pg=lambda n:(n+p-1)//p*p
ko=p; ro=ko+pg(k); so=ro+pg(r); dto=so+pg(s)
open('kernel','wb').write(d[ko:ko+k])
open('ramdisk.gz','wb').write(d[ro:ro+r])
if dt: open('dt.img','wb').write(d[dto:dto+dt])
print('page',p,'kernel',k,'ramdisk',r,'dt',dt)
PY

# 2b. unpack ramdisk, flip the flag (keep ro.debuggable=1), repack
mkdir rd && (cd rd && zcat ../ramdisk.gz | cpio -idm)
sed -i 's/^ro.secure=1/ro.secure=0/' rd/default.prop
grep -E 'ro.secure|ro.debuggable' rd/default.prop        # expect ro.secure=0
( cd rd && find . | sort | cpio -o -H newc --owner=0:0 ) | gzip -9 > ramdisk-new.gz

# 2c. rebuild the boot image: keep the original header page, patch only the
#     ramdisk size, and recompute the mkbootimg SHA1 id over the sections.
python3 - <<'PY'
import struct, hashlib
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
open('boot-patched.img','wb').write(out)
print('wrote boot-patched.img',len(out),'bytes; sha1',sha.hexdigest())
PY
```

Sanity-check that the change survived the round-trip by re-reading
`default.prop` out of `boot-patched.img`'s ramdisk region — it must show
`ro.secure=0`.

#### Step 3 — Flash the patched `boot` partition over EDL

The `boot` partition is label `boot` on LUN 0 (physical partition 0). With the
device in EDL (`05c6:9008`):

```sh
sudo edl w boot boot-patched.img --memory=emmc      # write
sudo edl r boot boot-readback.bin --memory=emmc     # read back
cmp -n $(stat -c%s boot-patched.img) boot-patched.img boot-readback.bin \
  && echo "VERIFY OK"                                # bytes we wrote match
```

**Do not reboot on a failed verify** — reflash, or restore stock (below).

#### Step 4 — Reset and confirm root

```sh
sudo edl reset          # or power-cycle the dongle
adb wait-for-device
adb shell id            # expect: uid=0(root) gid=0(root)
```

On this build `adbd` comes up as root automatically (no `adb root` needed),
because it reads `ro.secure=0` at boot. Verify TUN is now reachable:

```sh
adb shell getprop ro.secure            # 0
adb shell ls -l /dev/tun               # crw-rw---- system vpn 10, 200
adb shell cat /proc/sys/net/ipv4/ip_forward   # 1
```

> **TUN node path.** This kernel exposes the clone device at **`/dev/tun`**
> (char 10,200), and there is **no `/dev/net/tun`** — the path ReVPN and most
> TUN programs open by default. You *cannot* just create it on this unit: the
> stripped toolbox has **no `mknod` and no working `ln -s`** (`ln` returns
> `link failed`), and `/dev` is a plain `tmpfs`. The robust fix is therefore a
> one-line **source fallback** (included in `revpn-lowmem.patch`, see
> [§3.4](#34-what-revpn_lowmem-changes)): try `/dev/net/tun`, then fall back to
> `/dev/tun`. No runtime node creation is needed. As root, opening `/dev/tun`
> succeeds despite its `system:vpn 0660` perms.

#### Reverting to stock boot

If the patched boot ever misbehaves, re-enter EDL and restore the original
(or just run `BK=<BACKUP_DIR> ./patch_firmware.sh revert`, which does exactly
this with a readback check):

```sh
sudo edl w boot "$BK/boot.bin" --memory=emmc
sudo edl r boot boot-revert-readback.bin --memory=emmc
cmp "$BK/boot.bin" boot-revert-readback.bin && echo "REVERT OK"
sudo edl reset
```

EDL writes below the `aboot` bootloader, so **a bad `boot` image can never lock
you out of EDL** — recovery is always available. (This also means the method
only yields root if `aboot` is *not* enforcing boot-image signature
verification; on this `user_debug=31` build it is not, which is why the patched
image boots.)

### 2.2 A cross-compiler on your PC (the dongle has none)

```sh
# Debian/Ubuntu host
sudo apt install g++-arm-linux-gnueabihf cmake git
```

You will build `ReVPN-engine` for `armhf` on the PC and `adb push` it to the
dongle. The device cannot compile anything itself.

### 2.3 busybox on the dongle (already staged)

The management page and helper scripts assume busybox at
`/data/local/tmp/busybox` (a static `armhf` build), with applet symlinks in the
same directory. If not already present:

```sh
adb push busybox /data/local/tmp/busybox
adb shell 'cd /data/local/tmp && chmod 755 busybox && \
  for c in $(./busybox --list); do [ "$c" = busybox ] || ./busybox ln -sf busybox "$c"; done'
```

---

## 3. Cross-compiling ReVPN for the dongle (size-optimized)

### 3.1 Toolchain file

`toolchain-armhf.cmake`:

```cmake
set(CMAKE_SYSTEM_NAME Linux)
set(CMAKE_SYSTEM_PROCESSOR arm)
set(CMAKE_C_COMPILER   arm-linux-gnueabihf-gcc)
set(CMAKE_CXX_COMPILER arm-linux-gnueabihf-g++)
# MUST link fully static: the dongle runs Android/Bionic, not glibc, so a
# dynamic glibc binary can't find its loader (/lib/ld-linux-armhf.so.3).
set(CMAKE_EXE_LINKER_FLAGS_INIT "-static -static-libstdc++ -static-libgcc")
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)
```

> **Fully static is mandatory, not optional.** A `-static-libstdc++`-only
> binary still links glibc dynamically and will fail on the dongle with a
> missing-loader error at exec. Confirm the result with
> `file ReVPN-engine` → *"statically linked"* and
> `arm-linux-gnueabihf-readelf -l ReVPN-engine | grep INTERP` → *no output*.
> If you pass `CMAKE_EXE_LINKER_FLAGS` on the command line it **overrides**
> this `_INIT`, so repeat `-static -no-pie` there (see §3.2).

### 3.2 Build

ReVPN's upstream `build.sh` targets the host. For the dongle, invoke CMake
directly with the toolchain + a size build, and pass **`-DREVPN_LOWMEM`** (see
[§3.4](#34-what-revpn_lowmem-changes)) so the engine's buffers are sized for a
~400 MB device instead of a workstation:

```sh
git clone https://github.com/NonStopBle/ReVPN
cd ReVPN
git apply ../revpn-lowmem.patch     # LOWMEM buffers + /dev/tun fallback

# Note: the toolchain path is resolved relative to the BUILD dir, so pass it
# absolute. MESHVPN_LTO only engages for Release builds, so for MinSizeRel we
# add -flto by hand. Because we set CMAKE_EXE_LINKER_FLAGS explicitly, we must
# re-state -static -no-pie here (it overrides the toolchain's _INIT flags).
cmake -S engine -B build-armhf \
  -DCMAKE_TOOLCHAIN_FILE="$PWD/../toolchain-armhf.cmake" \
  -DCMAKE_BUILD_TYPE=MinSizeRel \
  -DMESHVPN_XDP=OFF -DMESHVPN_SODIUM=OFF -DMESHVPN_NATIVE=OFF -DMESHVPN_LTO=OFF \
  -DCMAKE_CXX_FLAGS="-DREVPN_LOWMEM -Os -ffunction-sections -fdata-sections -flto" \
  -DCMAKE_EXE_LINKER_FLAGS="-static -no-pie -static-libstdc++ -static-libgcc -Wl,--gc-sections -flto"
cmake --build build-armhf -j"$(nproc)"
arm-linux-gnueabihf-strip --strip-all build-armhf/ReVPN-engine
file build-armhf/ReVPN-engine        # must say: statically linked
ls -lh build-armhf/ReVPN-engine      # ~840 KB stripped (static glibc inside)
```

**Verified on this unit (2026-11-29):** 859 KB stripped static ARMv7 binary;
runs on the dongle; in client mode with `--workers 1` it idles at **VmRSS
≈ 440 KB, 1 thread**, and brings up `tun0` (10.13.0.x/16, MTU 1380) via the
`/dev/tun` fallback. `busybox` was already staged at `/data/local/tmp/busybox`.

**Crypto choice (size vs security):**

- Default (`-DMESHVPN_SODIUM=OFF`) uses an **XOR placeholder** — *not real
  encryption*. Smallest binary, fine only for a trusted/throwaway link.
- `-DMESHVPN_SODIUM=ON` gives real ChaCha20-Poly1305 but needs an `armhf`
  libsodium available to the cross toolchain and adds to the footprint. Prefer
  this for anything real. See [§6](#6-low-footprint-tuning-cheat-sheet).

### 3.3 Push to the dongle

```sh
adb push build-armhf/ReVPN-engine /data/local/tmp/ReVPN-engine
adb shell 'chmod 755 /data/local/tmp/ReVPN-engine'
```

> The upstream `ReVPN.sh` wrapper (whiptail menu, systemd generation) assumes a
> full Linux and is **not** used on the dongle. We drive the engine binary
> directly with flags, wrapped by the small control script in [§5](#5-run-control-script).

### 3.4 What `-DREVPN_LOWMEM` changes

Stock ReVPN is tuned for workstations/servers and allocates buffers that would
eat most of this dongle's RAM. `-DREVPN_LOWMEM` is a source patch (applied to
`engine/meshvpn.cpp` in this project) that shrinks them with no change to the
wire protocol or features. The flag only takes effect when you build with it;
without it the engine is byte-for-byte the upstream behavior.

| Knob (meshvpn.cpp)      | Upstream default      | With `REVPN_LOWMEM` | Effect                                        |
|-------------------------|-----------------------|---------------------|-----------------------------------------------|
| `SO_RCVBUF` / `SO_SNDBUF` | 64 MB **each way, per worker socket** | 1 MB each | Requests ~2 MB instead of ~128 MB of kernel socket memory |
| `BATCH` (recvmmsg)      | 64                    | 8                   | Fewer in-flight packet slots                  |
| `RX_SLOT` (per batch slot) | 64 KB (`MAX_PKT`)  | ~9 KB (`MAX_TUN_PKT`+hdr) | Real datagrams never exceed one TUN frame     |
| **Per-worker RX array** | **64 × 64 KB = 4 MB** | **8 × ~9 KB ≈ 72 KB** | ~57× smaller — the single biggest RAM win     |

Each knob is independently overridable, e.g. `-DREVPN_LOWMEM -DREVPN_BATCH=16`
if you want a larger batch. Combined with `--workers 1` at runtime, the engine's
own buffers drop from multiple megabytes per worker to well under 200 KB total.
The TUN MTU (`--mtu 1380`) bounds packet size, so the smaller `RX_SLOT` cannot
truncate real traffic.

> These edits live in this project's working copy of ReVPN. If you re-clone
> upstream, re-apply them (or build from the copy under this repo). They are
> deliberately small and `#ifdef`-guarded so they can be upstreamed cleanly.

---

## 4. Which ReVPN mode fits a modem

The modem sits behind the carrier's CGNAT, so it's a natural **client/peer**,
not a public relay.

| Mode            | Fit for this dongle                                                    |
|-----------------|------------------------------------------------------------------------|
| `--client`      | **Recommended.** Dongle joins a mesh via a rendezvous server, P2P hole-punch with relay fallback. |
| `--decentralized` | Good when you have no server — exchange STUN tokens out-of-band. |
| `--server`      | Only if you also have a public reachable endpoint; CGNAT usually rules it out. |
| `--stress`      | Benchmarking only.                                                     |

Core flags we use: `--port`, `--connect <ip:port>`, `--vpn-ip`, `--subnet`,
`--mtu`, `--encrypt/--no-encrypt`, `--relay-only`, `--workers`, `--node-id`.

Example (as **root** on the dongle):

```sh
/data/local/tmp/ReVPN-engine --mode client \
  --connect 203.0.113.10:9000 \
  --vpn-ip 10.13.0.2 --subnet 10.13.0.0/24 \
  --mtu 1380 --workers 1
```

---

## 5. Run control script

The engine reports status only to **stdout** (interactive `s` key) — it has no
HTTP or socket API. So we background it, redirect its log to a file, and manage
it with a tiny script. The web page ([§7](#7-management-web-page)) just calls
this script.

`/data/local/tmp/revpn-ctl.sh`:

```sh
#!/data/local/tmp/busybox sh
# Minimal ReVPN supervisor for the modem. Run as root.
BB=/data/local/tmp/busybox
BIN=/data/local/tmp/ReVPN-engine
DIR=/data/local/tmp/revpn
CONF=$DIR/revpn.conf          # KEY=VALUE lines: CONNECT, VPN_IP, PORT, MTU, ENCRYPT
PID=$DIR/revpn.pid
LOG=$DIR/revpn.log
$BB mkdir -p "$DIR"

start() {
  [ -f "$PID" ] && $BB kill -0 "$($BB cat "$PID")" 2>/dev/null && { echo "already running"; return; }
  . "$CONF" 2>/dev/null
  set -- --mode client --connect "$CONNECT" --vpn-ip "$VPN_IP" \
         --mtu "${MTU:-1380}" --workers 1
  [ "$ENCRYPT" = "false" ] && set -- "$@" --no-encrypt
  $BB setsid "$BIN" "$@" >"$LOG" 2>&1 &
  echo $! > "$PID"
  echo "started pid $(cat "$PID")"
}
stop() {
  [ -f "$PID" ] && $BB kill "$($BB cat "$PID")" 2>/dev/null
  $BB rm -f "$PID"; echo stopped
}
status() {
  if [ -f "$PID" ] && $BB kill -0 "$($BB cat "$PID")" 2>/dev/null; then
    echo "RUNNING pid=$($BB cat "$PID")"
  else echo STOPPED; fi
}
case "$1" in
  start) start ;; stop) stop ;; restart) stop; start ;;
  status) status ;; log) $BB tail -n 60 "$LOG" ;;
  *) echo "usage: $0 {start|stop|restart|status|log}" ;;
esac
```

```sh
adb push revpn-ctl.sh /data/local/tmp/revpn-ctl.sh
adb shell 'chmod 755 /data/local/tmp/revpn-ctl.sh'
```

---

## 6. Low-footprint tuning cheat sheet

| Lever                | Setting                         | Why                                            |
|----------------------|----------------------------------|------------------------------------------------|
| Build type           | `MinSizeRel` (`-Os`)            | Smallest binary; storage/RAM are the limits    |
| Strip                | `strip ReVPN-engine`            | Removes symbols, big size win                  |
| AF_XDP               | **OFF**                          | Kernel 3.10 has no XDP; avoids libbpf bloat    |
| `-march=native`      | **OFF**                          | Must match generic ARMv7, not the build host   |
| LTO                  | ON                               | Smaller + faster at no runtime cost            |
| Worker threads       | `--workers 1`                   | Fewer stacks/buffers; link is the bottleneck   |
| Crypto               | libsodium for real use           | XOR is a placeholder only; choose consciously  |
| MTU                  | `--mtu 1380` (default)          | Avoids fragmentation over the LTE path         |
| Location             | `/data/local/tmp` (`/data`)     | `/system` is read-only; `/data` has 1.5 GB     |
| Static C++ runtime   | `-static-libstdc++ -static-libgcc` | Avoid depending on the dongle's old libs    |
| Logging              | rotate/trim `revpn.log`         | Don't let the log grow on a tiny disk          |

RAM reality check: with ~13 MB nominally free (most RAM is reclaimable
cache), a single-worker stripped engine fits, but keep an eye on `free -m` and
`dmesg` for the low-memory killer. If it gets killed, lower MTU/worker buffers
before anything else.

---

## 7. Management web page

A single static page served by **busybox httpd** on port **8080**, calling
small CGI scripts that shell out to `revpn-ctl.sh`. It never touches the stock
UI on port 80.

```
/data/local/tmp/revpn-web/
├── www/
│   └── index.html          # the dashboard (status, start/stop, config form, log)
└── cgi-bin/
    ├── status              # -> revpn-ctl.sh status   (text/plain)
    ├── start               # -> revpn-ctl.sh start
    ├── stop                # -> revpn-ctl.sh stop
    ├── log                 # -> revpn-ctl.sh log
    └── save                # writes revpn.conf from form fields
```

Start the server (as root, so the CGIs can control the root-owned engine):

```sh
/data/local/tmp/busybox httpd -p 8080 -h /data/local/tmp/revpn-web/www \
  -c /data/local/tmp/revpn-web/httpd.conf
```

`httpd.conf` maps `/cgi-bin` as executable. Then open
**`http://192.168.100.1:8080`** from any device on the dongle's network.

What the page shows / does:

- **Status badge** — RUNNING/STOPPED, PID, polled from `/cgi-bin/status`.
- **Start / Stop / Restart** buttons.
- **Config form** — server `--connect`, `--vpn-ip`, `--mtu`, encryption on/off;
  POSTs to `/cgi-bin/save`, which rewrites `revpn.conf`.
- **Live log tail** — last lines of `revpn.log` (parsed peer/stat lines from the
  engine's status output), refreshed on an interval.

> Because the engine has no machine-readable status, the "peers / throughput"
> view is produced by parsing the engine's human status lines out of the log.
> It's best-effort, not a protocol API.

The HTML/CGI implementations live in [`revpn-web/`](./revpn-web/) in this repo
(to be added) — copy that folder to `/data/local/tmp/revpn-web/`.

---

## 8. Autostart on boot (optional)

The dongle's Android `init` is locked (`/system` read-only), so the clean way is
a small loop launched from somewhere writable, or — if you have Magisk — a
`post-fs-data.d` / `service.d` script:

```sh
# /data/adb/service.d/revpn.sh  (Magisk)
#!/system/bin/sh
until [ -e /dev/tun ]; do sleep 1; done
/data/local/tmp/revpn-ctl.sh start
/data/local/tmp/busybox httpd -p 8080 \
  -h /data/local/tmp/revpn-web/www -c /data/local/tmp/revpn-web/httpd.conf
```

---

## 9. Troubleshooting

| Symptom                                  | Likely cause / fix                                             |
|------------------------------------------|----------------------------------------------------------------|
| `open /dev/tun: Permission denied`       | Not root — see [§2.1](#21-root-on-the-dongle-required-to-open-tun). |
| `TUN: Operation not permitted`           | Same; or kernel built without TUN (check `/dev/tun` exists).   |
| Binary won't exec (`not found`)          | Wrong arch — must be `armhf`, or a broken self-symlink; re-push. |
| Killed after a few seconds               | Low-memory killer — drop `--workers`, lower MTU, trim log.     |
| No peers connect                         | CGNAT on the LTE side; use `--relay-only` or a reachable server. |
| Web page loads but buttons do nothing    | httpd not run as root, or `cgi-bin` not marked executable in `httpd.conf`. |
| Changes lost after reset                 | `/data/local/tmp` survives reboot but not factory reset.       |

---

## 10. Legal / license

ReVPN is licensed **PolyForm Noncommercial 1.0.0** — personal/noncommercial use
only; commercial use needs a separate license from its authors (Rezier Labs).
This repo is deployment tooling around it and does not relicense ReVPN. Only run
this on a modem **you own**, on networks and a carrier plan you're authorized to
use.

## Layout of this repo

```
.
├── README.md                 # this file
├── toolchain-armhf.cmake     # cross-compile toolchain for the dongle
├── revpn-lowmem.patch        # source edits to meshvpn.cpp (the -DREVPN_LOWMEM knobs)
├── revpn-ctl.sh              # process supervisor (runs on the dongle)
├── deploy.sh                 # push manager + supervisor to the dongle
└── revpn-web/                # busybox-httpd management page + CGI
    ├── www/index.html
    ├── httpd.conf
    └── cgi-bin/{status,start,stop,restart,log,config,save}
```

Apply the source patch to a fresh ReVPN clone with:

```sh
cd ReVPN && git apply /path/to/revpn-lowmem.patch
```
