#!/bin/zsh
# Auto-toggle macOS Wi-Fi system proxy, Clash Verge mode (rule <-> direct), and Tailscale (up <-> down)
# when connecting to / leaving a travel router.
# Eliminates double-proxy tunneling for browsers, CLI tools (HTTP_PROXY=127.0.0.1:7897), and Tailscale client
# (when the travel router itself already runs Tailscale for LAN -> Tailnet access).
set -u

SERVICE="Wi-Fi"
ROUTER_GW="192.168.88.1"
ROUTER_MAC="aa:bb:cc:dd:ee:ff" # Replace with your travel router's LAN MAC address (lowercase)
CLASH_SOCK="/var/run/clash-verge-service/users/$(id -u)/verge-mihomo.sock"
TS_BIN="/Applications/Tailscale.app/Contents/MacOS/Tailscale"
STATE_FILE="$HOME/.local/state/tr3000-auto-proxy.state"
LOG_FILE="$HOME/.local/log/tr3000-auto-proxy.log"

mkdir -p "$(dirname "$STATE_FILE")" "$(dirname "$LOG_FILE")"

log() {
  printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" >> "$LOG_FILE"
}

write_state_atomic() {
  local tmp_file
  tmp_file=$(mktemp "$(dirname "$STATE_FILE")/.tr3000-state.XXXXXX") || return 1
  if ! printf '%s\n' "$1" > "$tmp_file"; then
    rm -f "$tmp_file"
    return 1
  fi
  if ! mv -f "$tmp_file" "$STATE_FILE"; then
    rm -f "$tmp_file"
    return 1
  fi
  return 0
}

WIFI_IFACE=$(networksetup -listallhardwareports 2>/dev/null | awk '/Hardware Port: Wi-Fi/{getline; print $2}')
[ -z "$WIFI_IFACE" ] && WIFI_IFACE="en0"

WIFI_IP=$(ipconfig getifaddr "$WIFI_IFACE" 2>/dev/null || true)
[ -z "$WIFI_IP" ] && exit 0

WIFI_GW=$(networksetup -getinfo "$SERVICE" 2>/dev/null | awk -F': ' '/^Router:/{print $2}')
# Defer decision if Wi-Fi has IP but Router field is transiently empty
[ -z "$WIFI_GW" ] && exit 0

norm_mac() {
  python3 -c "import sys; p=sys.argv[1].lower().split(':'); print(':'.join(x.zfill(2) for x in p) if len(p)==6 else '')" "$1" 2>/dev/null
}

IS_TRAVEL_ROUTER=0
if [ "$WIFI_GW" = "$ROUTER_GW" ]; then
  RAW_MAC=$(arp -n "$ROUTER_GW" 2>/dev/null | awk '{print $4}' | head -n1)
  if [ -z "$RAW_MAC" ] || [ "$RAW_MAC" = "(incomplete)" ]; then
    ping -c 1 -W 300 "$ROUTER_GW" >/dev/null 2>&1 || true
    RAW_MAC=$(arp -n "$ROUTER_GW" 2>/dev/null | awk '{print $4}' | head -n1)
  fi
  GW_MAC=$(norm_mac "$RAW_MAC")
  if [ "$GW_MAC" = "$ROUTER_MAC" ]; then
    IS_TRAVEL_ROUTER=1
  else
    [ -z "$GW_MAC" ] && exit 0
  fi
fi

get_proxy_tuple() {
  local out en srv port
  out=$(networksetup -get${1}proxy "$SERVICE" 2>/dev/null)
  en=$(echo "$out" | awk -F': ' '/^Enabled:/{print $2}')
  srv=$(echo "$out" | awk -F': ' '/^Server:/{print $2}')
  port=$(echo "$out" | awk -F': ' '/^Port:/{print $2}')
  echo "${en:-No}|${srv:-}|${port:-0}"
}

port_is_open() {
  [ -n "$1" ] && [ -n "$2" ] && [ "$2" -gt 0 ] 2>/dev/null && nc -z -w 1 "$1" "$2" >/dev/null 2>&1
}

get_clash_mode() {
  [ -S "$CLASH_SOCK" ] || return 0
  curl -s --max-time 3 --unix-socket "$CLASH_SOCK" http://localhost/configs 2>/dev/null | \
    python3 -c "import sys,json; print(json.load(sys.stdin).get('mode',''))" 2>/dev/null || true
}

set_clash_mode() {
  [ -S "$CLASH_SOCK" ] || return 0
  curl -s --max-time 3 -o /dev/null -w "%{http_code}" --unix-socket "$CLASH_SOCK" \
    -X PATCH -H "Content-Type: application/json" \
    -d "{\"mode\":\"$1\"}" http://localhost/configs 2>/dev/null | grep -q "^204$"
}

get_ts_pref() {
  [ -x "$TS_BIN" ] || return 0
  python3 -c 'import subprocess,sys,json
try:
    out = subprocess.check_output([sys.argv[1], "debug", "prefs"], stderr=subprocess.DEVNULL, timeout=3)
    v = json.loads(out).get(sys.argv[2])
    print("true" if v is True else ("false" if v is False else ("" if v is None else v)))
except Exception:
    pass
' "$TS_BIN" "$1" 2>/dev/null || true
}

get_ts_state() {
  [ -x "$TS_BIN" ] || return 0
  python3 -c 'import subprocess,sys,json
try:
    out = subprocess.check_output([sys.argv[1], "status", "--json"], stderr=subprocess.DEVNULL, timeout=3)
    print(json.loads(out).get("BackendState", ""))
except Exception:
    pass
' "$TS_BIN" 2>/dev/null || true
}

run_ts_cmd_timeout() {
  local subcmd="$1" secs="$2"
  python3 -c 'import subprocess,sys
try:
    r = subprocess.run([sys.argv[1], sys.argv[2]], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=int(sys.argv[3]))
    sys.exit(r.returncode)
except subprocess.TimeoutExpired:
    sys.exit(124)
except Exception:
    sys.exit(1)
' "$TS_BIN" "$subcmd" "$secs" 2>/dev/null
}

if [ "$IS_TRAVEL_ROUTER" -eq 1 ]; then
  W_T=$(get_proxy_tuple web)
  S_T=$(get_proxy_tuple secureweb)
  K_T=$(get_proxy_tuple socksfirewall)
  C_MODE=$(get_clash_mode)
  TS_WANT=$(get_ts_pref WantRunning)

  NEED_SYS_OFF=0
  if [[ "$W_T" == Yes* ]] || [[ "$S_T" == Yes* ]] || [[ "$K_T" == Yes* ]]; then
    NEED_SYS_OFF=1
  fi
  NEED_CLASH_DIRECT=0
  if [ -n "$C_MODE" ] && [ "$C_MODE" != "direct" ]; then
    NEED_CLASH_DIRECT=1
  fi
  # Strictly check WantRunning=true to avoid mistaking NeedsLogin/transient states for user-enabled Tailscale
  NEED_TS_DOWN=0
  if [ -x "$TS_BIN" ] && [ "$TS_WANT" = "true" ]; then
    NEED_TS_DOWN=1
  fi

  if [ "$NEED_SYS_OFF" -eq 1 ] || [ "$NEED_CLASH_DIRECT" -eq 1 ] || [ "$NEED_TS_DOWN" -eq 1 ]; then
    if [ ! -f "$STATE_FILE" ] || ! grep -q "^MODE=bypassed_from_on$" "$STATE_FILE" 2>/dev/null; then
      NEW_STATE=$(cat <<STATE
MODE=bypassed_from_on
WEB=$W_T
SECUREWEB=$S_T
SOCKS=$K_T
CLASH_MODE=${C_MODE:-}
TS_WAS_ON=$NEED_TS_DOWN
STATE
)
      if ! write_state_atomic "$NEW_STATE"; then
        log "ERROR: failed to write state file atomically; aborting bypass to preserve restore ability."
        exit 1
      fi
    else
      # Only backfill missing fields from legacy state files; never overwrite an existing TS_WAS_ON=0
      UPDATED_STATE=$(cat "$STATE_FILE")
      DIRTY=0
      if ! grep -q "^CLASH_MODE=" "$STATE_FILE" 2>/dev/null && [ -n "$C_MODE" ] && [ "$C_MODE" != "direct" ]; then
        UPDATED_STATE="${UPDATED_STATE}"$'\n'"CLASH_MODE=$C_MODE"
        DIRTY=1
      fi
      if ! grep -q "^TS_WAS_ON=" "$STATE_FILE" 2>/dev/null && [ "$NEED_TS_DOWN" -eq 1 ]; then
        UPDATED_STATE="${UPDATED_STATE}"$'\n'"TS_WAS_ON=1"
        DIRTY=1
      fi
      if [ "$DIRTY" -eq 1 ]; then
        if ! write_state_atomic "$UPDATED_STATE"; then
          log "ERROR: failed to update state file atomically; aborting bypass."
          exit 1
        fi
      fi
    fi

    if [ "$NEED_SYS_OFF" -eq 1 ]; then
      networksetup -setwebproxystate "$SERVICE" off && \
      networksetup -setsecurewebproxystate "$SERVICE" off && \
      networksetup -setsocksfirewallproxystate "$SERVICE" off && \
      log "Connected to travel router ($WIFI_IP) -> disabled local Wi-Fi system proxy."
    fi

    if [ "$NEED_CLASH_DIRECT" -eq 1 ]; then
      if set_clash_mode "direct"; then
        log "Connected to travel router ($WIFI_IP) -> switched Clash Verge mode '$C_MODE' -> 'direct'."
      else
        log "ERROR: failed to switch Clash Verge mode to direct."
      fi
    fi

    if [ "$NEED_TS_DOWN" -eq 1 ]; then
      if run_ts_cmd_timeout down 5 && [ "$(get_ts_pref WantRunning)" = "false" ]; then
        log "Connected to travel router ($WIFI_IP) -> stopped local Tailscale; using router Tailscale."
      else
        log "ERROR: failed to stop local Tailscale."
      fi
    fi
  else
    if [ ! -f "$STATE_FILE" ]; then
      write_state_atomic "MODE=bypassed_from_off" || true
    fi
    exit 0
  fi
else
  if [ -f "$STATE_FILE" ] && grep -q "^MODE=bypassed_from_on$" "$STATE_FILE" 2>/dev/null; then
    WEB=$(awk -F'=' '/^WEB=/{print $2}' "$STATE_FILE")
    SECUREWEB=$(awk -F'=' '/^SECUREWEB=/{print $2}' "$STATE_FILE")
    SOCKS=$(awk -F'=' '/^SOCKS=/{print $2}' "$STATE_FILE")
    SAVED_CLASH_MODE=$(awk -F'=' '/^CLASH_MODE=/{print $2}' "$STATE_FILE")
    SAVED_TS_ON=$(awk -F'=' '/^TS_WAS_ON=/{print $2}' "$STATE_FILE")

    ALL_OK=1
    restore_one() {
      local kind="$1" tuple="$2"
      local en srv port rest cur
      en="${tuple%%|*}"
      rest="${tuple#*|}"
      srv="${rest%%|*}"
      port="${rest#*|}"
      if [ "$en" = "Yes" ]; then
        cur=$(get_proxy_tuple "$kind")
        if [ "$cur" = "$tuple" ]; then
          return 0
        fi
        if port_is_open "$srv" "$port"; then
          if ! (networksetup -set${kind}proxy "$SERVICE" "$srv" "$port" && \
                networksetup -set${kind}proxystate "$SERVICE" on); then
            ALL_OK=0
          fi
        else
          ALL_OK=0
        fi
      fi
    }

    restore_one web "$WEB"
    restore_one secureweb "$SECUREWEB"
    restore_one socksfirewall "$SOCKS"

    if [ -n "$SAVED_CLASH_MODE" ] && [ "$SAVED_CLASH_MODE" != "direct" ]; then
      CUR_CLASH_MODE=$(get_clash_mode)
      if [ "$CUR_CLASH_MODE" != "$SAVED_CLASH_MODE" ]; then
        if [ -S "$CLASH_SOCK" ] && set_clash_mode "$SAVED_CLASH_MODE"; then
          log "Left travel router -> restored Clash Verge mode to '$SAVED_CLASH_MODE'."
        else
          ALL_OK=0
        fi
      fi
    fi

    if [ "$SAVED_TS_ON" = "1" ]; then
      if [ ! -x "$TS_BIN" ]; then
        log "WARN: Tailscale binary unavailable; deferring restore and keeping saved state."
        ALL_OK=0
      else
        TS_CUR_WANT=$(get_ts_pref WantRunning)
        if [ "$TS_CUR_WANT" != "true" ]; then
          # Run bare `tailscale up` with external 3s timeout so all existing non-default prefs are preserved
          run_ts_cmd_timeout up 3 || true
          TS_AFTER_WANT=$(get_ts_pref WantRunning)
          TS_AFTER_STATE=$(get_ts_state)
          if [ "$TS_AFTER_WANT" = "true" ]; then
            log "Left travel router -> restored local Tailscale (WantRunning=true, BackendState=${TS_AFTER_STATE:-unknown})."
          else
            log "ERROR: failed to restore local Tailscale (WantRunning=${TS_AFTER_WANT:-unknown})."
            ALL_OK=0
          fi
        fi
      fi
    fi

    if [ "$ALL_OK" -eq 1 ]; then
      write_state_atomic "MODE=normal" || true
      log "Left travel router (now $WIFI_IP / gw=$WIFI_GW) -> restored saved Wi-Fi system proxy states."
    else
      log "Left travel router (now $WIFI_IP / gw=$WIFI_GW) -> deferred restore; keeping saved state."
    fi
  else
    if ! grep -q "^MODE=normal$" "$STATE_FILE" 2>/dev/null; then
      write_state_atomic "MODE=normal" || true
    fi
  fi
fi
