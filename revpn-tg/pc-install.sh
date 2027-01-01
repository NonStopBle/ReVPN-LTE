#!/usr/bin/env bash
# Install the OTHER side of a decentralized ReVPN mesh on a Linux PC:
# the same supervisor + Telegram agent the modem runs, in one folder.
#
#   ./revpn-tg/pc-install.sh [DEST]        (default DEST=/opt/revpn)
#
# Then:  sudo DEST/revpn-ctl.sh enable   |  disable | status | log | tg-test | tg-sync
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
DEST=${1:-/opt/revpn}
ENG=ReVPN/build-host/ReVPN-engine
[ -x "$ENG" ] || { echo "build the host engine first: ./build-engine.sh host"; exit 1; }
[ -x revpn-tg/bin/revpn-seal-x86_64 ] || ./revpn-tg/build.sh

sudo install -d -m 755 "$DEST"; sudo install -d -m 700 "$DEST/revpn"
sudo install -m 755 "$ENG" "$DEST/ReVPN-engine"
sudo install -m 755 revpn-tg/bin/revpn-seal-x86_64 "$DEST/revpn-seal"
# same scripts as the modem, with a plain /bin/sh shebang
for f in revpn-ctl.sh revpn-tg/revpn-tg.sh; do
  sed '1s|.*|#!/bin/sh|' "$f" | sudo tee "$DEST/$(basename "$f")" >/dev/null
  sudo chmod 755 "$DEST/$(basename "$f")"
done

C=$DEST/revpn/revpn.conf
if ! sudo test -f "$C"; then
  echo "== first-time setup (must match the group/bot/passphrase the modem uses)"
  read -rp "Peer ID for this PC [pc]: " ID; ID=${ID:-pc}
  read -rp "VPN IP for this PC [10.13.0.3]: " VIP; VIP=${VIP:-10.13.0.3}
  read -rp "Telegram bot token: " BOT
  read -rp "Telegram group chat ID (e.g. -100123...): " CHAT
  read -rsp "Shared passphrase (>= 8 chars): " PASS; echo
  [ ${#PASS} -ge 8 ] || { echo "passphrase too short"; exit 1; }
  ID=$(printf %s "$ID" | tr -cd 'A-Za-z0-9_-' | cut -c1-32)
  printf 'MODE="decentralized"\nPEER_ID="%s"\nVPN_IP="%s"\nDPORT="51001"\nMTU="1340"\nTG_ENABLE="true"\nTG_POLL="60"\n' \
    "$ID" "$VIP" | sudo tee "$C" >/dev/null
  printf 'TG_BOT="%s"\nTG_CHAT="%s"\n' "$(printf %s "$BOT" | tr -cd 'A-Za-z0-9:_-')" \
    "$(printf %s "$CHAT" | tr -cd 'A-Za-z0-9@_-')" | sudo tee "$DEST/revpn/tg.secret" >/dev/null
  printf '%s\n' "$PASS" | sudo tee "$DEST/revpn/tg.pass" >/dev/null
  sudo chmod 600 "$C" "$DEST/revpn/tg.secret" "$DEST/revpn/tg.pass"
fi
echo "installed to $DEST.  Check:  sudo $DEST/revpn-ctl.sh tg-test   then   sudo $DEST/revpn-ctl.sh enable"
