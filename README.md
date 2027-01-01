<p align="center">
  <img src="docs/images/4g_lte.png" alt="4G LTE USB modem" width="520">
</p>

<h1 align="center">ReVPN-LTE</h1>

<p align="center">
  Turn a cheap <b>4G LTE USB modem</b> (Qualcomm MSM8916 "UZ801 / HiMI UFI") into a
  <b>ReVPN</b> mesh-VPN node, with its own web dashboard on the modem.
</p>

<p align="center">
  <b>Supported model: UZ801-LTE-USB-MODEM</b> (Qualcomm MSM8916, incl. HiMI / UFI firmware variants)<br>
  <i>Creative by <b>Rezier Labs</b></i>
</p>

---

## What is this?

[ReVPN](https://github.com/NonStopBle/ReVPN) is a TUN-based mesh VPN. It uses
**UDP hole punching**, so devices connect straight to each other when they can,
and fall back to relaying through a server when they can't.

<p align="center">
  <img src="docs/images/revpn-overview.png" alt="ReVPN overview" width="720">
</p>

This repo runs ReVPN **on the modem itself**. Any phone or laptop on the
modem's Wi-Fi can then reach your other ReVPN machines (home PC, VPS, Raspberry
Pi...) over the 4G link, from anywhere. You don't need a public IP or port
forwarding on the SIM side.

<p align="center">
  <img src="docs/images/revpn-communication.png" alt="ReVPN communication" width="720">
</p>

```
 [Laptop / phone] ──Wi-Fi──► [LTE modem + ReVPN] ──4G──► Internet ──► [ReVPN server (VPS)]
                                                                   ▲
                                          [Home PC + ReVPN] ───────┘   (P2P when possible)
```

---

> **ReVPN 2.x only.** This version uses ReVPN's new encrypted protocol. It can't
> talk to ReVPN 1.x, so update the server, the modem and every other device
> together. See [Updating from 1.x](#updating-from-revpn-1x).

## Quick start (TL;DR)

```sh
git clone https://github.com/NonStopBle/ReVPN-LTE
cd ReVPN-LTE
./install.sh          # plug the modem in when it asks; follow the prompts
```

Then open **http://192.168.100.1:8080** (login `admin` / `admin`).

The rest of this page explains each step in detail, in case you want to know
what is happening or something goes wrong.

---

## Contents

1. [What you need](#step-1--what-you-need)
2. [Start the ReVPN server](#step-2--start-the-revpn-server-vps-or-home-pc)
3. [Prepare your PC](#step-3--prepare-your-pc)
4. [Plug in the modem and check it](#step-4--plug-in-the-modem-and-check-it)
5. [Root the modem (EDL, D+ to GND)](#step-5--root-the-modem-edl)
6. [Run install.sh](#step-6--run-installsh)
7. [Configure ReVPN in the web dashboard](#step-7--configure-revpn-in-the-web-dashboard)
8. [Connect another computer to the mesh](#step-8--connect-another-computer-to-the-mesh)
9. [Test that it works](#step-9--test-that-it-works)
10. [Autostart and updates](#step-10--autostart-and-updates)
11. [Troubleshooting](#troubleshooting)
12. [Undo everything (back to stock)](#undo-everything-back-to-stock)

---

## Step 1 — What you need

| Item | Why |
|---|---|
| **UZ801-LTE-USB-MODEM** (MSM8916; UZ801 / HiMI UFI firmware, the one in the photo) | The device we turn into a VPN node |
| A working **SIM card** with data | The modem's internet uplink |
| A **Linux PC** (Ubuntu / Debian recommended) | Builds ReVPN and flashes the modem. The modem can't compile anything itself |
| A **USB port** on the PC (a USB extension cable helps) | adb + EDL access |
| **Tweezers or a short wire** | Only needed if the modem refuses to enter EDL by itself (Step 5) |
| **A ReVPN server**: a cheap VPS with a public IP, or one home PC with a forwarded UDP port | The meeting point (rendezvous / relay) for your devices. Not needed in decentralized mode |
| ~4 GB of free disk space | Full backup of the modem's flash |

> ⚠️ **Read before starting:** Step 5 rewrites the modem's `boot` partition.
> The installer **backs up the whole flash first**, and you can always undo it
> (see [Undo everything](#undo-everything-back-to-stock)). Even so, only do this
> on a modem you own.

---

## Step 2 — Start the ReVPN server (VPS or home PC)

The server is the **rendezvous point**. Every node, including the modem,
registers with it so they can find each other and punch through NAT. If a direct
path is impossible (for example a carrier CGNAT), it relays the traffic.

The modem sits behind the mobile carrier's NAT, so **it can't be the server**.
Run the server on a machine with a public IP.

### 2.1 Get a machine with a public IP

Any small Linux VPS works (1 vCPU / 512 MB is plenty). Note its public IP. We
use `203.0.113.10` in the examples below; replace it with yours.

### 2.2 Install build tools on the server

```sh
sudo apt update
sudo apt install -y git cmake g++ make libsodium-dev
```

### 2.3 Download and build ReVPN

```sh
git clone https://github.com/NonStopBle/ReVPN
cd ReVPN
./build.sh
```

- `git clone` downloads the ReVPN source.
- `./build.sh` compiles the engine to `build/ReVPN-engine`. It takes about 1–3
  minutes on a small VPS.

### 2.4 Open the UDP port in the firewall

ReVPN uses **UDP** only. The default port is `9000`.

```sh
sudo ufw allow 9000/udp        # if you use ufw
```

Also allow **UDP 9000 inbound** in your VPS provider's web panel
("Security group" / "Firewall"). This is the most commonly forgotten step.

**Strict-firewall fallback (recommended):** some networks (office Wi-Fi,
hotels, some carriers) block unusual UDP ports. The ReVPN client then
switches to **UDP 443** automatically after 10 s. Most networks leave 443
open because browsers use it for QUIC. To make the server answer on 443
too, redirect it to 9000 in the kernel:

```sh
sudo ufw allow 443/udp
sudo iptables -t nat -A PREROUTING -p udp --dport 443 -j REDIRECT --to-ports 9000
```

Also open **UDP 443** in the provider panel. To keep the rule after a
reboot, put the same line in the `*nat` section of `/etc/ufw/before.rules`
(as `-A PREROUTING ...`), or install `iptables-persistent`.

### 2.5 Start the server (test run)

```sh
sudo ./ReVPN.sh --server --port 9000
```

- `sudo`: ReVPN creates a TUN network interface, which needs root.
- `--server`: run as the rendezvous/relay server.
- `--port 9000`: the UDP port clients connect to.

You should see it start up and wait for clients. Leave it running and open a
second terminal for the next steps.

Get the **server's public key**. You'll type it into the modem in Step 7:

```sh
./ReVPN.sh --show-key
```

The server only lets in devices you approve, so nothing can connect yet. You
approve the modem in Step 7 and other computers in Step 8.

> No flags handy? Run `./ReVPN.sh` with no arguments for a full-screen menu.
> Pick **Server** and fill in the port.

### 2.6 Keep the server running forever (systemd)

When the test works, press `Ctrl+C` and install it as a service so it survives
reboots:

```sh
sudo tee /etc/systemd/system/revpn-server.service >/dev/null <<EOF
[Unit]
Description=ReVPN server
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=$PWD/build/ReVPN-engine --mode server --bind 0.0.0.0:9000 --key-file $PWD/config/identity.key --authorized $PWD/config/authorized_keys
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

sudo systemctl daemon-reload
sudo systemctl enable --now revpn-server
sudo systemctl status revpn-server      # should say: active (running)
journalctl -u revpn-server -f           # live log (Ctrl+C to quit)
```

Your server address is now **`203.0.113.10:9000`**. Write it down, you'll
type it into the modem's dashboard in Step 7.

> **No server at all?** ReVPN also has a **decentralized** mode where peers
> swap short tokens (by hand or through a Telegram bot) instead of using a
> server. You can pick it in the dashboard in Step 7. A server is still the
> easiest and most reliable option.

---

## Step 3 — Prepare your PC

On the Linux PC you'll plug the modem into:

```sh
git clone https://github.com/NonStopBle/ReVPN-LTE
cd ReVPN-LTE
```

`install.sh` installs any missing tools for you, but here is what it needs, so
you know:

```sh
sudo apt install -y adb g++-arm-linux-gnueabihf cmake git python3 cpio gzip usbutils curl make
```

| Tool | Used for |
|---|---|
| `adb` | Talking to the modem (Android Debug Bridge) |
| `g++-arm-linux-gnueabihf` | Cross-compiling ReVPN for the modem's ARM CPU |
| `cmake`, `git` | Building ReVPN |
| `python3`, `cpio`, `gzip` | Unpacking and patching the boot image |
| `lsusb` (usbutils) | Detecting EDL mode |
| [`edl`](https://github.com/bkerler/edl) | Reading and writing the modem's flash in EDL mode. `install.sh` installs it into `~/tools/edlenv` |

---

## Step 4 — Plug in the modem and check it

1. Put the SIM card in the modem.
2. Plug the modem into the PC's USB port.
3. Wait ~30 seconds for it to boot (the LEDs light up).
4. Check that the PC sees it:

```sh
adb devices
```

Expected:

```
List of devices attached
0123456789ABCDEF    device
```

- `device`: good, continue.
- `unauthorized`: unplug and replug.
- Empty list: try another USB port or cable. See [Troubleshooting](#troubleshooting).

5. Check whether it's already rooted:

```sh
adb shell id
```

- `uid=0(root)`: already rooted. You can skip Step 5 and run `./install.sh --no-root`.
- `uid=2000(shell)`: not rooted (normal for HiMI units). Continue to Step 5.

---

## Step 5 — Root the modem (EDL)

**Why root?** ReVPN creates a virtual network card (`/dev/tun`). On this modem
only root can open it. The modem ships without root and `adb root` is blocked,
so we flip one setting (`ro.secure=1` → `0`) inside the boot image. After that,
`adb` starts as root at every boot. Nothing else changes: the kernel and the
radio are untouched.

`install.sh` does this whole step automatically. Here is what happens:

### 5.1 Enter EDL mode

**EDL** (Emergency Download) is a Qualcomm recovery mode built into the chip,
below the bootloader. In EDL the PC can read and write the flash directly.

**Way A — software (try first):**

```sh
adb reboot edl
```

**Way B — hardware: short D+ to GND.** Use this if Way A doesn't work, or the
modem doesn't boot.

1. **Unplug** the modem from the PC.
2. Look at the modem's USB-A plug with the **contacts facing up**. From left to
   right, the 4 pins are:

   ```
    ┌──────────────────────────┐
    │  ▭     ▭     ▭     ▭     │
    │ VBUS   D-    D+   GND    │
    └──────────────────────────┘
   ```

3. With **tweezers or a thin wire**, connect (short) the **D+** pin to the
   **GND** pin. They are the two pins on the right, side by side.
4. **Keep them shorted** and plug the modem into the PC.
5. Hold for **2–3 seconds**, then remove the tweezers.
6. The LEDs stay **off**. That's normal in EDL.

**Confirm you are in EDL:**

```sh
lsusb | grep 05c6:9008
```

Expected: `... ID 05c6:9008 Qualcomm, Inc. Gobi Wireless Modem (QDL mode)`.
If nothing shows, unplug and repeat. `install.sh` keeps asking until EDL is
detected.

### 5.2 Back up the whole flash (automatic)

```sh
./get_firmware.sh                 # writes ./firmware-backup-YYYYMMDD/
```

This copies **every partition**. It's read-only and never writes to the modem.
It also saves `SHA256SUMS.critical` for the partitions that hold your **IMEI and
radio calibration** (`modem`, `fsg`, `modemst1/2`, `persist`, `sec`).

> 📁 **Copy this backup folder to a USB stick or the cloud.** Those partitions
> can't be regenerated if lost.

### 5.3 Patch and flash the boot image (automatic)

```sh
BK=./firmware-backup-YYYYMMDD ./patch_firmware.sh --flash
```

This script:

1. Unpacks `boot.bin` from the backup.
2. Changes **only** `ro.secure=1` → `ro.secure=0` in `default.prop`.
3. Repacks it with the kernel and device tree **byte-for-byte identical**.
4. Checks that the change survived, **before** writing anything.
5. Writes it to the `boot` partition, reads it back, and compares the two.
6. Restarts the modem and checks that `adb shell id` reports `uid=0(root)`.

If any check fails, it stops and writes nothing.

---

## Step 6 — Run install.sh

```sh
./install.sh
```

What you'll see, step by step:

| Stage | What it does | What you do |
|---|---|---|
| **1/5 Tools** | Installs missing PC packages and `edl` | Type your sudo password if asked |
| **2/5 Find modem** | Waits up to 2 min for the modem over adb or EDL | **Plug the modem in** now |
| **3/5 Root** | If not root: EDL → backup → patch → flash → reboot | If prompted, **short D+ to GND** (Step 5.1 Way B) and press ENTER |
| **4/5 Build** | Builds libsodium and a ~950 KB **static ARM** ReVPN engine (`build-engine.sh`) | Wait 1–3 min |
| **5/5 Deploy** | Pushes the engine, supervisor, Telegram agent and web dashboard to `/data/local/tmp`, then starts the dashboard on port **8080** | Nothing |

It ends with:

```
Install complete!
  Open  http://192.168.100.1:8080   login: admin / admin
```

> **Low-RAM build.** The modem has only ~390 MB of RAM, so `build-engine.sh`
> builds ReVPN with `-DREVPN_LOWMEM`, which shrinks its buffers without changing
> the protocol.


---

## Step 7 — Configure ReVPN in the web dashboard

1. Connect your laptop or phone to the **modem's Wi-Fi**, or stay on USB.
2. Open **http://192.168.100.1:8080** in a browser.
3. Log in with **admin / admin**, then **change the password right away**
   (Password section).
4. Fill in the settings:

| Field | What to enter | Example |
|---|---|---|
| **Mode** | `client` (uses your server from Step 2) or `decentralized` (no server) | `client` |
| **Server** | Your server's `IP:port` from Step 2 | `203.0.113.10:9000` |
| **Server public key** | What `./ReVPN.sh --show-key` prints on the server (44 characters) | `oJT+NX...WA0=` |
| **Comm** | `p2p` = direct when possible (recommended). `relay` = always through the server (for very strict networks) | `p2p` |
| **VPN IP** | This modem's address on the VPN. **Must be different on every device** | `10.13.0.2` |
| **MTU** | Keep the default | `1340` |
| **LAN bridge** | Leave off. It is meant to let VPN peers reach devices on the modem's Wi-Fi, but the ReVPN engine only delivers traffic addressed to the modem itself | off |

5. Press **Save**.
6. **Approve the modem on the server.** Copy **This modem's public key** from
   the dashboard, then on the server, in the ReVPN folder:

   ```sh
   ./ReVPN.sh --add-client <modem key> 10.13.0.2 modem
   ```

   The VPN IP must match the one you entered in the dashboard. In
   decentralized mode there is no server, so skip this step.
7. Press **Enable**.
8. The status badge turns **RUNNING** and the log shows the engine connecting
   to the server.

**Enable** turns on a supervisor on the modem. It restarts ReVPN whenever it
exits or the 4G link drops. **Disable** stops it. The setting is remembered
across reboots.

---

## Step 8 — Connect another computer to the mesh

On each other machine that should join (home PC, laptop, Pi):

```sh
git clone https://github.com/NonStopBle/ReVPN
cd ReVPN
./build.sh                     # needs: sudo apt install libsodium-dev
./ReVPN.sh --show-key          # this computer's public key
```

On the **server**, approve it:

```sh
./ReVPN.sh --add-client <computer key> 10.13.0.3 laptop
```

Then connect from the computer:

```sh
sudo ./ReVPN.sh --client --connect 203.0.113.10:9000 --server-key <server key> --vpn-ip 10.13.0.3
```

Give each device its **own** VPN IP: `10.13.0.3`, `10.13.0.4`, ...
On Windows, use `ReVPN.bat` from the ReVPN repo instead.

---

## Step 9 — Test that it works

From the computer you set up in Step 8:

```sh
ping 10.13.0.2          # the modem
```

From the modem (`adb shell`):

```sh
ping -c 3 10.13.0.3     # the computer
ip addr show tun0       # should show 10.13.0.2
```

In the dashboard, the **Peers** panel lists connected nodes and whether each
link is **p2p** or **relay**.

---

## Step 10 — Autostart and updates

- **Autostart:** `revpn-autostart.sh` starts the dashboard at boot. It also
  brings the tunnel back up if it was enabled before the reboot. It lives on
  `/data`, so you can edit it without reflashing.
- **Update the manager / scripts:** `git pull && ./deploy.sh`
- **Update the ReVPN engine:** `cd ReVPN && git pull && cd .. && ./install.sh --no-root`

### Updating from ReVPN 1.x

1. Update the server to ReVPN 2.x first.
2. `git pull`, then update or delete the old `ReVPN/` folder. `build-engine.sh`
   stops with instructions if it is still 1.x.
3. `./install.sh --no-root` installs the new engine and dashboard. Don't run only
   `deploy.sh`: the new scripts need the new engine.
4. In the dashboard, fill in **Server public key**, set **MTU** to `1340`, Save.
5. Approve the modem on the server (Step 7), then press Enable.

In decentralized mode, every peer needs 2.x and a new token. Old tokens are
ignored. Peers that use Telegram publish their new token by themselves.

The modem's private key is `/data/local/tmp/revpn/identity.key`. Never copy or
share it. If you delete it, the modem gets a new key that you must approve again.

---

## Troubleshooting

| Problem | Fix |
|---|---|
| `adb devices` is empty | Try another USB port or cable. Run `sudo adb kill-server; adb devices`. Add udev rules (`sudo apt install android-sdk-platform-tools-common`) |
| `lsusb` doesn't show `05c6:9008` | Not in EDL. Redo the **D+ to GND** short (Step 5.1 B), and keep it shorted *while* plugging in |
| `edl` says "Sahara" / handshake error | Unplug, wait 10 s, re-enter EDL. Use a USB 2.0 port if you can |
| `adb shell id` still shows `uid=2000` after flashing | The flash didn't stick. Re-run `BK=... ./patch_firmware.sh --flash` |
| Dashboard won't load | `adb shell /data/local/tmp/busybox ps w \| grep httpd`. If missing, rerun `./install.sh --no-root` |
| `open /dev/tun: Permission denied` | Engine not running as root. See Step 5 |
| Status stays STOPPED / "server unreachable" | Check that UDP 9000 is open on the VPS **and** in the provider panel (Step 2.4) |
| Peers show **relay**, never p2p | Normal behind strict carrier CGNAT. It works, just via the server. A log line `One-way direct` means half the traffic still goes direct |
| Log shows `Server:WAIT` and it never connects | The server doesn't answer devices it doesn't know. Check that the modem's key is approved with the **same VPN IP**, and that the server key is right |
| Worked before, `Server:WAIT` after a reboot | The modem's clock went backwards, and the server refuses older handshakes. It connects once the network sets the time. Check with `adb shell date` |
| Log says `Server silent on UDP 9000 -> trying UDP 443` | The network blocks port 9000. Add the 443 redirect on the server (Step 2.4) |
| Modem reboots or the engine gets killed | Low RAM. Keep MTU = 1340 |

---

## Undo everything (back to stock)

Enter EDL (Step 5.1), then:

```sh
BK=./firmware-backup-YYYYMMDD ./patch_firmware.sh revert
```

This writes back the original `boot.bin`, verifies it, and restarts the modem.
EDL sits below the bootloader, so **you can always get back in**, even after a
bad flash.

---

## Repo layout

```
ReVPN-LTE/
├── install.sh              ← one-command installer (start here)
├── get_firmware.sh         EDL full backup (read-only)
├── patch_firmware.sh       ro.secure=0 boot patch: build / --flash / revert
├── deploy.sh               push manager + scripts to the modem
├── revpn-ctl.sh            supervisor on the modem (enable/disable/status/log)
├── revpn-autostart.sh      boot-time starter
├── build-engine.sh         cross-builds libsodium + the ReVPN engine
├── toolchain-armhf.cmake   cross-compile settings
├── revpn-web/              web dashboard (busybox httpd + CGI)
├── revpn-tg/               Telegram token exchange (decentralized mode)
└── docs/
    ├── ADVANCED.md         full technical deep-dive (hardware, manual steps, tuning)
    └── images/
```

For the low-level details (hardware table, manual EDL commands, build flags,
memory tuning), see **[docs/ADVANCED.md](docs/ADVANCED.md)**.

---

## Credits

**Creative by Rezier Labs**: ReVPN engine, ReVPN-LTE tooling, web dashboard and modem port.

Thanks to [theXappy/UZ801-LTE-USB-MODEM](https://github.com/theXappy/UZ801-LTE-USB-MODEM)
for UZ801 hardware research, and [bkerler/edl](https://github.com/bkerler/edl) for the EDL tool.

## License

ReVPN is licensed under **PolyForm Noncommercial 1.0.0**: personal and
noncommercial use only. This repo is deployment tooling around ReVPN and
doesn't relicense it. Only modify hardware you own, and only use networks and
carrier plans you're allowed to use.
