#!/data/local/tmp/busybox sh
# revpn-tg.sh — automatic ReVPN decentralized-token exchange over Telegram.
#
#   revpn-tg.sh run     loop while the service is enabled (spawned by revpn-ctl.sh)
#   revpn-tg.sh once    one sync pass, print what happened (web "Sync now")
#   revpn-tg.sh test    check bot token + chat access (web "Test")
#
# Runs unchanged on BOTH sides: the modem (busybox) and a Linux PC (sh/coreutils).
#
# How it works — one shared bot, one dedicated private group. The bot keeps a
# single PINNED message in that group listing every peer:
#
#     #revpn-mesh v1
#     alice s1.<sealed token>
#     bob   s1.<sealed token>
#
# Each sealed token is the peer's engine token encrypted with the group's shared
# passphrase (revpn-seal: Argon2i + XChaCha20-Poly1305, bound to the peer ID), so
# whoever reads the group without the passphrase learns nothing usable.
# Every pass, each agent:
#   1. reads the pinned message (getChat),
#   2. decrypts the other peers' lines -> peers file used by the engine,
#   3. re-publishes its OWN line if missing/stale (editMessageText, or a new
#      pinned message if none exists yet),
#   4. if the peer set really changed, kicks the engine so the supervisor
#      restarts it with the new --peer-token list.
# Bots cannot read messages (theirs or other bots'), which is why state lives in
# the pinned message, read back through getChat. Lost concurrent edits heal on
# the next pass because each agent re-checks its own line every time.
#
# Restart-loop guard: a peer token's public PORT is ignored when comparing if
# that peer reports a symmetric NAT (nat_delta != 0) — its port changes on every
# restart, and the engine already port-predicts around it. Otherwise two such
# peers would restart each other forever.

# ── paths (modem default; on a PC everything lives next to this script) ───────
case "$0" in */*) H=${0%/*} ;; *) H=. ;; esac
H=$(cd "$H" && pwd)
if [ -x "$H/busybox" ]; then BB="$H/busybox"; else BB=""; fi
DIR=$H/revpn
CONF=$DIR/revpn.conf
SECRET=$DIR/tg.secret          # TG_BOT="..."  TG_CHAT="..."     (0600)
PASSF=$DIR/tg.pass             # shared passphrase, first line    (0600)
PEERS=$DIR/peers               # "id token" lines the engine uses
MYTOK=$DIR/my.token            # our own token (written by revpn-ctl.sh)
CACHE=$DIR/tg.cache            # "id sealed token" decrypt cache  (0600)
STATUS=$DIR/tg.status
WANT=$DIR/enabled
EPID=$DIR/engine.pid
LOG=$DIR/revpn.log
SEAL=$H/revpn-seal
CA=$DIR/cacert.pem
HDR="#revpn-mesh v1"
umask 077

say() { echo "[tg] $*"; }
logl() { echo "[tg] $($BB date '+%H:%M:%S' 2>/dev/null) $*" >> "$LOG"; }

load() {
  MODE=client; PEER_ID=""; TG_ENABLE=false; TG_POLL=60; TG_BOT=""; TG_CHAT=""
  [ -f "$CONF" ] && . "$CONF"
  [ -f "$SECRET" ] && . "$SECRET"
  case "$TG_POLL" in ''|*[!0-9]*) TG_POLL=60 ;; esac
  [ "$TG_POLL" -lt 20 ] && TG_POLL=20
}

ready() {
  [ -n "$PEER_ID" ] || { echo "no Peer ID set"; return 1; }
  [ -n "$TG_BOT" ]  || { echo "no bot token set"; return 1; }
  [ -n "$TG_CHAT" ] || { echo "no chat ID set"; return 1; }
  [ -s "$PASSF" ]   || { echo "no passphrase set"; return 1; }
  [ -x "$SEAL" ]    || { printf '%s\n' "$SEAL missing"; return 1; }
  return 0
}

# ── Telegram call. The URL (with the bot token) goes in via curl -K on stdin,
#    so the secret never shows up in `ps`. Extra args are form fields.
tg() {
  m=$1; shift
  set -- -sS -m 25 "$@"
  [ -f "$CA" ] && set -- --cacert "$CA" "$@"
  echo "url = \"${TG_API:-https://api.telegram.org}/bot$TG_BOT/$m\"" | curl -K - "$@" 2>&1
}
jerr() { printf '%s\n' "$1" | $BB sed -n 's/.*"description":"\([^"]*\)".*/\1/p'; }

# ── crypto helpers (cache decrypts: Argon2 costs ~0.4 s on the modem) ─────────
unseal() {   # id sealed -> token on stdout, rc!=0 if it won't open
  hit=$([ -f "$CACHE" ] && $BB awk -v i="$1" -v s="$2" '$1==i && $2==s {print $3; exit}' "$CACHE")
  if [ -n "$hit" ]; then t=$hit; else
    t=$(printf '%s\n' "$2" | "$SEAL" dec "$PASSF" "$1" 2>/dev/null) || return 1
  fi
  # must be a ReVPN 2.x token ("2,id,...") and itself claim the same ID —
  # refuses peers still on 1.x, and a mislabeled line
  tid=$(printf '%s\n' "$t" | $BB base64 -d 2>/dev/null | $BB cut -d, -f1,2)
  [ "$tid" = "2,$1" ] || return 1
  [ -n "$hit" ] && { printf '%s\n' "$t"; return 0; }
  printf '%s\n' "$1 $2 $t" >> "$CACHE"
  $BB tail -n 64 "$CACHE" > "$CACHE.t" && $BB mv "$CACHE.t" "$CACHE"
  printf '%s\n' "$t"
}
seal() { printf '%s\n' "$2" | "$SEAL" enc "$PASSF" "$1"; }

# Token payload: 2,id,pub_ip,pub_port,vpn_ip,lan_ip,lan_port,nat_delta,pubkey
# Comparison key for a peers file: id,ip,port,vpn,lan,pubkey — port dropped for
# symmetric-NAT peers (see header). Sorted so order doesn't matter.
keys() {
  [ -f "$1" ] || return 0
  while read -r id tok; do
    [ -n "$tok" ] || continue
    printf '%s\n' "$tok" | $BB base64 -d 2>/dev/null | $BB awk -F, '{
      p=$4; if ($8 != "" && $8 != "0") p="*"; print $2","$3","p","$5","$6","$9 }'
    echo
  done < "$1" | $BB grep . | $BB sort
}

valid_id()  { case "$1" in ''|*[!A-Za-z0-9_-]*) return 1 ;; esac; [ ${#1} -le 32 ]; }
valid_box() { case "$1" in s1.*) case "${1#s1.}" in ''|*[!A-Za-z0-9_-]*) return 1 ;; esac ;; *) return 1 ;; esac; }

# ── one sync pass. Prints a human summary; writes $STATUS. ────────────────────
sync_once() {
  load
  why=$(ready) || { echo "not configured: $why"; printf '%s\n' "$($BB date +%s) idle $why" > "$STATUS"; return 1; }
  my=$([ -f "$MYTOK" ] && $BB cat "$MYTOK")

  j=$(tg getChat --data-urlencode "chat_id=$TG_CHAT")
  case "$j" in *'"ok":true'*) ;; *)
    e=$(jerr "$j"); [ -n "$e" ] || e=$(printf '%s\n' "$j" | $BB head -c 160)
    echo "telegram error: $e"; printf '%s\n' "$($BB date +%s) error $e" > "$STATUS"; return 1 ;;
  esac
  mid=$(printf '%s\n' "$j" | $BB sed -n 's/.*"pinned_message":{"message_id":\([0-9]*\).*/\1/p')
  txt=$(printf '%s\n' "$j" | $BB sed -n 's/.*"pinned_message":{.*"text":"\([^"]*\)".*/\1/p' | $BB sed 's/\\n/\n/g')
  if [ "$(printf '%s\n' "$txt" | $BB head -n1)" != "$HDR" ]; then mid=""; txt=""; fi   # not ours

  : > "$PEERS.new"; keep=""; mine=""; bad=0; n=0
  # (no pipe into the loop: keep vars in this shell)
  printf '%s\n' "$txt" | $BB sed 1d > "$DIR/tg.lines"
  while read -r id box rest; do
    valid_id "$id" && valid_box "$box" || continue
    if [ "$id" = "$PEER_ID" ]; then mine=$(unseal "$id" "$box"); continue; fi
    keep="$keep$id $box
"
    if t=$(unseal "$id" "$box"); then printf '%s\n' "$id $t" >> "$PEERS.new"; n=$((n+1)); else bad=$((bad+1)); fi
  done < "$DIR/tg.lines"
  $BB rm -f "$DIR/tg.lines"

  pub=no
  if [ -n "$my" ] && [ "$mine" != "$my" ]; then
    body="$HDR
$keep$PEER_ID $(seal "$PEER_ID" "$my")"
    r=""
    [ -n "$mid" ] && r=$(tg editMessageText --data-urlencode "chat_id=$TG_CHAT" \
                          --data-urlencode "message_id=$mid" --data-urlencode "text=$body")
    case "$r" in *'"ok":true'*) pub=edited ;; *)
      r=$(tg sendMessage --data-urlencode "chat_id=$TG_CHAT" --data-urlencode "text=$body" \
                         --data-urlencode "disable_notification=true")
      nm=$(printf '%s\n' "$r" | $BB sed -n 's/.*"result":{"message_id":\([0-9]*\).*/\1/p')
      if [ -n "$nm" ]; then
        tg pinChatMessage --data-urlencode "chat_id=$TG_CHAT" --data-urlencode "message_id=$nm" \
           --data-urlencode "disable_notification=true" >/dev/null
        pub=new
      else
        echo "publish failed: $(jerr "$r")"
      fi ;;
    esac
    [ "$pub" != no ] && logl "published own token ($pub)"
  fi

  chg=no
  if [ "$(keys "$PEERS.new")" != "$(keys "$PEERS")" ]; then
    $BB mv "$PEERS.new" "$PEERS"; chg=yes
    logl "peer set changed ($n peer(s)) — restarting engine"
    ep=$($BB cat "$EPID" 2>/dev/null)
    [ -n "$ep" ] && $BB kill "$ep" 2>/dev/null   # supervisor relaunches with new peers
  else
    $BB mv "$PEERS.new" "$PEERS"                  # same peers; keep freshest tokens
  fi

  st="ok peers=$n"; [ $bad -gt 0 ] && st="$st unusable=$bad"
  [ -n "$my" ] || st="$st own-token=pending"
  printf '%s\n' "$($BB date +%s) $st published=$pub changed=$chg" > "$STATUS"
  printf '%s\n' "$st published=$pub changed=$chg"
  [ $bad -gt 0 ] && echo "($bad line(s) not usable — that peer still runs ReVPN 1.x, or its passphrase differs)"
  return 0
}

case "$1" in
  run)
    echo $$ > "$DIR/tg.pid"
    while [ -f "$WANT" ]; do
      load
      if [ "$MODE" = decentralized ] && [ "$TG_ENABLE" = true ]; then sync_once >/dev/null 2>&1; fi
      j=$($BB od -An -N1 -tu1 /dev/urandom | $BB tr -d ' ')   # jitter de-syncs writers
      s=$((TG_POLL + ${j:-0} % 15)); while [ $s -gt 0 ] && [ -f "$WANT" ]; do
        [ -f "$DIR/tg.kick" ] && { $BB rm -f "$DIR/tg.kick"; break; }
        $BB sleep 1; s=$((s-1)); done
    done
    $BB rm -f "$DIR/tg.pid" ;;
  once) sync_once ;;
  test)
    load; why=$(ready) || { echo "not configured: $why"; exit 0; }
    r=$(tg getMe)
    case "$r" in *'"ok":true'*) echo "bot: @$(printf '%s\n' "$r" | $BB sed -n 's/.*"username":"\([^"]*\)".*/\1/p')" ;;
      *) echo "bot token rejected: $(jerr "$r")"; exit 0 ;; esac
    r=$(tg getChat --data-urlencode "chat_id=$TG_CHAT")
    case "$r" in *'"ok":true'*) echo "chat: $(printf '%s\n' "$r" | $BB sed -n 's/.*"title":"\([^"]*\)".*/\1/p') — reachable" ;;
      *) echo "chat not reachable: $(jerr "$r") (add the bot to the group as admin)" ;; esac ;;
  *) echo "usage: $0 {run|once|test}" ;;
esac
