#!/usr/bin/env bash
# Push the ReVPN manager + supervisor to the modem and fix permissions.
# Run from this repo root on your PC.  Usage: ./deploy.sh [adb-serial]
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

SER="${1:-}"
ADB=(adb)
[ -n "$SER" ] && ADB=(adb -s "$SER")

DST=/data/local/tmp
echo ">> target: $("${ADB[@]}" get-serialno 2>/dev/null || echo '?')"

# supervisor + boot payload
"${ADB[@]}" push revpn-ctl.sh "$DST/revpn-ctl.sh"
"${ADB[@]}" push revpn-autostart.sh "$DST/revpn-autostart.sh"

# Telegram token exchange: agent, sealing tool (static armhf), pinned CA root
# for api.telegram.org (the modem ships no CA bundle — 1 cert instead of ~150)
[ -x revpn-tg/bin/revpn-seal-armhf ] || ./revpn-tg/build.sh
"${ADB[@]}" shell "mkdir -p $DST/revpn"
"${ADB[@]}" push revpn-tg/revpn-tg.sh          "$DST/revpn-tg.sh"
"${ADB[@]}" push revpn-tg/bin/revpn-seal-armhf "$DST/revpn-seal"
"${ADB[@]}" push revpn-tg/telegram-ca.pem      "$DST/revpn/cacert.pem"

# web tree. busybox httpd runs CGI only from <home>/cgi-bin, and home is www,
# so cgi-bin must live UNDER www.
"${ADB[@]}" shell "mkdir -p $DST/revpn-web/www/cgi-bin"
"${ADB[@]}" push revpn-web/www/index.html "$DST/revpn-web/www/index.html"
"${ADB[@]}" push revpn-web/httpd.conf     "$DST/revpn-web/httpd.conf"
for f in revpn-web/cgi-bin/*; do
  "${ADB[@]}" push "$f" "$DST/revpn-web/www/cgi-bin/$(basename "$f")"
done

# permissions (adb push does not preserve the +x bit reliably)
"${ADB[@]}" shell "chmod 755 $DST/revpn-ctl.sh $DST/revpn-autostart.sh $DST/revpn-tg.sh $DST/revpn-seal $DST/revpn-web/www/cgi-bin/*; chmod 700 $DST/revpn"

cat <<EOF

Deployed. Next, ON THE MODEM AS ROOT:
  $DST/busybox httpd -p 8080 -r 'ReVPN Manager' \\
    -h $DST/revpn-web/www -c $DST/revpn-web/httpd.conf

Then browse to  http://192.168.100.1:8080   (login: admin / admin)
(The ReVPN engine itself still needs root + a cross-built $DST/ReVPN-engine.)
EOF
