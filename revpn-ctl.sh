#!/data/local/tmp/busybox sh
# ReVPN supervisor — the modem AND a Linux PC peer. Run as root (TUN needs it).
#   revpn-ctl.sh {enable|disable|status|log|kick|pubkey|tg-sync|tg-test}
# MODE=client         : --mode client via SERVER (relay / p2p)
# MODE=decentralized  : no server; peer tokens come from Telegram (revpn-tg.sh)
#                       and/or peers.manual, our own token is published back.
#
# enable/disable are the service's desired state. "enable" persists a flag and
# launches a supervisor that keeps the engine running, reconnecting with backoff
# whenever it exits or the server is unreachable — so a dropped LTE link or a
# server restart recovers on its own. "disable" clears the flag and stops both.
# Paths: everything lives next to this script (/data/local/tmp on the modem; any
# folder on a Linux PC). busybox is used when present, plain tools otherwise.
case "$0" in */*) H=${0%/*} ;; *) H=. ;; esac
H=$(cd "$H" && pwd)
if [ -x "$H/busybox" ]; then BB="$H/busybox"; SH="$BB sh"; else BB=""; SH=sh; fi
BIN=$H/ReVPN-engine
TGA=$H/revpn-tg.sh              # Telegram token-exchange agent
DIR=$H/revpn
CONF=$DIR/revpn.conf            # KEY="VALUE": MODE, SERVER, SERVER_KEY, COMM, VPN_IP, MTU, PEER_ID, ...
KEY=$DIR/identity.key          # this device's private key (0600) — never share it
PEERS=$DIR/peers                # "id token" — from Telegram (revpn-tg.sh)
MANUAL=$DIR/peers.manual        # one token per line — pasted by hand
MYTOK=$DIR/my.token             # our own decentralized token, parsed from the log
TPID=$DIR/tg.pid
WANT=$DIR/enabled               # desired-state flag (present = should run)
SPID=$DIR/supervisor.pid        # supervisor loop pid
EPID=$DIR/engine.pid            # current engine pid
LOG=$DIR/revpn.log
MAXLOG=400                      # keep the log small on a tiny disk
BACKOFF=3                       # seconds between reconnect attempts
$BB mkdir -p "$DIR"

alive() { [ -n "$1" ] && $BB kill -0 "$1" 2>/dev/null; }
sup_running() { [ -f "$SPID" ] && alive "$($BB cat "$SPID" 2>/dev/null)"; }

# Load config into shell vars with safe defaults. p2p is the default comm mode.
load_conf() {
  MODE="client"; PEER_ID=""; DPORT="51001"; TG_ENABLE="false"
  SERVER=""; COMM="p2p"; VPN_IP="10.13.0.2"; MTU="1340"; SERVER_KEY=""
  BRIDGE="false"; LAN_IF="bridge1"; LAN_NET="192.168.100.0/24"; VPN_NET="10.13.0.0/16"
  [ -f "$CONF" ] && . "$CONF"
  case "$COMM" in relay|p2p) ;; *) COMM="p2p" ;; esac
  case "$MODE" in client|decentralized) ;; *) MODE="client" ;; esac
}

# All known peer tokens (Telegram + manual), one per line, deduplicated.
# Only ReVPN 2.x tokens (payload "2,..." = base64 "Mi[wxyz]"): the engine exits
# on a 1.x token, so one peer that wasn't updated would take the node down.
peer_tokens() {
  { [ -f "$PEERS" ] && $BB awk '{print $2}' "$PEERS"
    [ -f "$MANUAL" ] && $BB grep -v '^#' "$MANUAL"; } 2>/dev/null | $BB grep '^Mi[wxyz]' | $BB sort -u
}

# This device's public key, for the server's --add-client. Creates the private
# key on first use.
pubkey() { ( umask 077; "$BIN" --mode pubkey --key-file "$KEY" 2>/dev/null ); }

# Build the engine argv from saved config. On failure WHY says what's missing.
engine_args() {
  load_conf
  if [ "$MODE" = decentralized ]; then
    [ -n "$PEER_ID" ] || { WHY="no Peer ID configured"; return 1; }
    set -- --mode decentralized --id "$PEER_ID" --vpn-ip "$VPN_IP" --port "$DPORT" --mtu "$MTU" --key-file "$KEY"
    for t in $(peer_tokens); do set -- "$@" --peer-token "$t"; done
    ARGS="$*"
    return 0
  fi
  [ -n "$SERVER" ] || { WHY="no SERVER configured"; return 1; }
  [ -n "$SERVER_KEY" ] || { WHY="no SERVER KEY configured (ReVPN 2.x needs the server's public key)"; return 1; }
  set -- --mode client --server "$SERVER" --server-key "$SERVER_KEY" --comm "$COMM" \
         --vpn-ip "$VPN_IP" --mtu "$MTU" --key-file "$KEY"
  ARGS="$*"
  return 0
}

# LAN bridge: let remote VPN peers reach any client on the dongle's own network
# (LAN_NET, behind LAN_IF). Needs ip_forward (already 1) + FORWARD accept both
# ways + SNAT so LAN clients reply to the dongle, not the far peer. tun0 is the
# VPN interface created by the engine. Idempotent add/del of the exact rules.
IT=iptables
bridge_rules() {   # $1 = -A (add) | -D (del)
  $IT "$1" FORWARD -i tun0 -o "$LAN_IF" -j ACCEPT 2>/dev/null
  $IT "$1" FORWARD -i "$LAN_IF" -o tun0 -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null
  $IT -t nat "$1" POSTROUTING -s "$VPN_NET" -o "$LAN_IF" -j MASQUERADE 2>/dev/null
}
bridge_up() {
  [ "$BRIDGE" = "true" ] || return 0
  # wait briefly for the engine to create tun0
  i=0; while [ $i -lt 10 ] && ! $BB test -d /sys/class/net/tun0 2>/dev/null; do $BB sleep 1; i=$((i+1)); done
  bridge_rules -D            # clear any stale copy first
  bridge_rules -A
  echo "[ctl] LAN bridge ON: $VPN_NET -> $LAN_NET via $LAN_IF" >> "$LOG"
}
bridge_down() {
  bridge_rules -D
}

# Trim IN PLACE (cat back over the same inode): the running engine holds $LOG
# open for append, so replacing the file with mv would send its output into an
# unlinked inode and the web log would go silent.
trim_log() {
  [ -f "$LOG" ] || return 0
  $BB tail -n "$MAXLOG" "$LOG" > "$LOG.tmp" 2>/dev/null && $BB cat "$LOG.tmp" > "$LOG"
  $BB rm -f "$LOG.tmp"
}

# Our decentralized token = the last bare base64 line the engine printed after
# the most recent "[ctl] ... starting" marker.
grab_token() {
  i=0; while [ $i -lt "${1:-20}" ]; do
    t=$($BB awk '/\[ctl\].*starting:/ {t=""} /^  Mi[wxyz][A-Za-z0-9+\/]+=*$/ {t=$1} END {print t}' "$LOG" 2>/dev/null)
    if [ -n "$t" ]; then
      [ "$t" = "$($BB cat "$MYTOK" 2>/dev/null)" ] || { printf '%s\n' "$t" > "$MYTOK"; : > "$DIR/tg.kick"; }
      return 0
    fi
    $BB sleep 1; i=$((i+1))
  done
  return 1
}

tg_start() {
  [ -x "$TGA" ] || [ -f "$TGA" ] || return 0
  alive "$($BB cat "$TPID" 2>/dev/null)" && return 0
  $BB setsid $SH "$TGA" run >/dev/null 2>&1 &
}
tg_stop() {
  alive "$($BB cat "$TPID" 2>/dev/null)" && $BB kill "$($BB cat "$TPID")" 2>/dev/null
  $BB rm -f "$TPID"
}

# The supervisor: loop the engine while the enabled flag is present, with a
# fixed backoff between attempts. Each attempt re-reads config, so a Save then
# re-enable picks up new settings.
run_supervisor() {
  printf '%s\n' "$$" > "$SPID"
  tg_start                    # Telegram agent idles unless decentralized+TG on
  while [ -f "$WANT" ]; do
    if ! engine_args; then
      echo "[ctl] WARN $WHY — waiting" >> "$LOG"; trim_log; $BB sleep "$BACKOFF"; continue
    fi
    [ -x "$BIN" ] || { echo "[ctl] $BIN missing" >> "$LOG"; $BB sleep "$BACKOFF"; continue; }
    trim_log
    if [ "$MODE" = decentralized ] && [ -z "$(peer_tokens)" ]; then
      # No peers yet: run the engine once just to learn our token (it prints
      # it, then exits for lack of peers), then wait for Telegram / manual
      # tokens. Re-probe every 10 min in case our public address moved.
      echo "[ctl] $($BB date 2>/dev/null) starting: token probe (no peers yet)" >> "$LOG"
      "$BIN" $ARGS < /dev/null >> "$LOG" 2>&1
      grab_token 1 || echo "[ctl] token probe failed (STUN unreachable?)" >> "$LOG"
      w=0; while [ -f "$WANT" ] && [ -z "$(peer_tokens)" ] && [ $w -lt 600 ]; do
        $BB sleep 5; w=$((w+5)); done
      continue
    fi
    echo "[ctl] $($BB date 2>/dev/null) starting: $(printf '%s\n' "$ARGS" | $BB sed 's/--peer-token [^ ]*/--peer-token <hidden>/g')" >> "$LOG"
    "$BIN" $ARGS < /dev/null >> "$LOG" 2>&1 &
    epid=$!; printf '%s\n' "$epid" > "$EPID"
    [ "$MODE" = decentralized ] && grab_token 20
    bridge_up                 # apply LAN bridge once tun0 is up (if enabled)
    wait "$epid" 2>/dev/null
    bridge_down               # always tear the rules down when the engine exits
    $BB rm -f "$EPID"
    [ -f "$WANT" ] || break
    echo "[ctl] engine exited — retrying in ${BACKOFF}s" >> "$LOG"
    $BB sleep "$BACKOFF"
  done
  $BB rm -f "$SPID"
  echo "[ctl] supervisor stopped" >> "$LOG"
}

enable() {
  : > "$WANT" 2>/dev/null || $BB touch "$WANT"
  if sup_running; then echo "already enabled (supervisor pid=$($BB cat "$SPID"))"; return; fi
  $BB setsid $SH "$0" run-supervisor >/dev/null 2>&1 &
  $BB sleep 1
  sup_running && echo "enabled (supervisor pid=$($BB cat "$SPID"))" || echo "enable failed — see log"
}

disable() {
  $BB rm -f "$WANT"
  alive "$($BB cat "$EPID" 2>/dev/null)" && $BB kill "$($BB cat "$EPID")" 2>/dev/null
  alive "$($BB cat "$SPID" 2>/dev/null)" && $BB kill "$($BB cat "$SPID")" 2>/dev/null
  tg_stop
  $BB rm -f "$EPID" "$SPID"
  load_conf; bridge_down         # make sure no bridge rules are left behind
  echo disabled
}

status() {
  if [ -f "$WANT" ]; then want=ENABLED; else want=DISABLED; fi
  if alive "$($BB cat "$EPID" 2>/dev/null)"; then
    eng="RUNNING pid=$($BB cat "$EPID")"
  elif sup_running; then
    load_conf
    if [ "$MODE" = decentralized ] && [ -z "$(peer_tokens)" ]; then
      eng="WAITING"           # have our token, no peer tokens yet
    else
      eng="RETRYING"          # supervisor up, engine between attempts
    fi
  else
    eng="STOPPED"
  fi
  # last meaningful status/connection line from the engine, if any
  last=$([ -f "$LOG" ] && $BB grep -E '\[Status\]|\[Client\]|\[TUN\]|FATAL|WARN' "$LOG" 2>/dev/null | $BB tail -n1)
  printf '%s\n' "$want $eng"
  [ -n "$last" ] && printf '%s\n' "$last"
}

log() {
  [ -f "$LOG" ] || { echo "(no log yet)"; return; }
  trim_log
  $BB tail -n 60 "$LOG"
}

case "$1" in
  enable)          enable ;;
  disable)         disable ;;
  status)          status ;;
  log)             log ;;
  run-supervisor)  run_supervisor ;;   # internal: invoked by enable
  pubkey)          pubkey ;;
  tg-sync)         [ -f "$TGA" ] && $SH "$TGA" once ;;
  tg-test)         [ -f "$TGA" ] && $SH "$TGA" test ;;
  kick)            alive "$($BB cat "$EPID" 2>/dev/null)" && $BB kill "$($BB cat "$EPID")"; echo restarting engine ;;
  # back-compat aliases
  start)           enable ;;
  stop)            disable ;;
  restart)         disable; enable ;;
  *) echo "usage: $0 {enable|disable|status|log|pubkey}" ;;
esac
