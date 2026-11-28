#!/data/local/tmp/busybox sh
# Editable boot payload, run once at boot by the ramdisk stub (/sbin/revpn-boot.sh)
# after /data and /system are mounted. Starts the web manager, and resumes the
# ReVPN tunnel ONLY if it was enabled before the reboot. Safe to edit freely —
# changing this file needs no reflash (it lives on writable /data).
BB=/data/local/tmp/busybox
WEB=/data/local/tmp/revpn-web
CTL=/data/local/tmp/revpn-ctl.sh
LOG=/data/local/tmp/revpn/boot.log
$BB mkdir -p /data/local/tmp/revpn

echo "[boot] $($BB date 2>/dev/null) autostart begin" >> "$LOG"

# wait for the TUN clone device (and busybox) to be ready
i=0; while [ $i -lt 30 ] && [ ! -e /dev/tun ]; do $BB sleep 1; i=$((i+1)); done

# start the web manager if it isn't already up
if ! $BB ps w | $BB grep -q "[h]ttpd -p 8080"; then
  $BB httpd -p 8080 -r "ReVPN Manager" -h "$WEB/www" -c "$WEB/httpd.conf" \
    && echo "[boot] httpd started" >> "$LOG"
fi

# resume the tunnel only if it was left enabled (flag persists on /data)
if [ -f /data/local/tmp/revpn/enabled ] && [ -x "$CTL" ]; then
  "$CTL" enable >> "$LOG" 2>&1
  echo "[boot] revpn resumed" >> "$LOG"
fi

echo "[boot] autostart done" >> "$LOG"
