#!/bin/zsh
# Auto-toggle macOS Wi-Fi system proxy, Clash Verge mode (rule <-> direct), and Tailscale (up <-> down)
# when connecting to / leaving a travel router.
# Eliminates double-proxy tunneling for browsers, CLI tools (HTTP_PROXY=127.0.0.1:7897), and Tailscale client
# (the travel router itself already runs Tailscale for direct LAN -> Tailnet access).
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

WIFI_IFACE=$(networksetup -listallhardwareports 2>/dev/null | awk '/Hardware Port: Wi-Fi/{getline; print $2}')
[ -z "$WIFI_IFACE" ] && WIFI_IFACE="en0"

WIFI_IP=$(ipconfig getifaddr "$WIFI_IFACE" 2>/dev/null || true)
[ -z "$WIFI_IP" ] && exit 0

WIFI_GW=$(networksetup -getinfo "$SERVICE" 2>/dev/null | awk -F': ' '/^Router:/{print $2}')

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
  curl -s --unix-socket "$CLASH_SOCK" http://localhost/configs 2>/dev/null | \
    python3 -c "import sys,json; print(json.load(sys.stdin).get('mode',''))" 2>/dev/null || true
}

set_clash_mode() {
  [ -S "$CLASH_SOCK" ] || return 0
  curl -s -o /dev/null -w "%{http_code}" --unix-socket "$CLASH_SOCK" \
    -X PATCH -H "Content-Type: application/json" \
    -d "{\"mode\":\"$1\"}" http://localhost/configs 2>/dev/null | grep -q "^204$"
}

get_ts_pref() {
  [ -x "$TS_BIN" ] || return 0
  "$TS_BIN" debug prefs 2>/dev/null | \
    python3 -c "import sys,json; v=json.load(sys.stdin).get(sys.argv[1]); print('true' if v is True else ('false' if v is False else ('' if v is None else v)))" "$1" 2>/dev/null || true
}

get_ts_state() {
  [ -x "$TS_BIN" ] || return 0
  "$TS_BIN" status --json 2>/dev/null | \
    python3 -c "import sys,json; print(json.load(sys.stdin).get('BackendState',''))" 2>/dev/null || true
}

if [ "$IS_TRAVEL_ROUTER" -eq 1 ]; then
  W_T=$(get_proxy_tuple web)
  S_T=$(get_proxy_tuple secureweb)
  K_T=$(get_proxy_tuple socksfirewall)
  C_MODE=$(get_clash_mode)
  TS_WANT=$(get_ts_pref WantRunning)
  TS_STATE=$(get_ts_state)
  TS_ROUTE_ALL=$(get_ts_pref RouteAll)

  NEED_SYS_OFF=0
  if [[ "$W_T" == Yes* ]] || [[ "$S_T" == Yes* ]] || [[ "$K_T" == Yes* ]]; then
    NEED_SYS_OFF=1
  fi
  NEED_CLASH_DIRECT=0
  if [ -n "$C_MODE" ] && [ "$C_MODE" != "direct" ]; then
    NEED_CLASH_DIRECT=1
  fi
  NEED_TS_DOWN=0
  if [ -x "$TS_BIN" ] && { [ "$TS_WANT" = "true" ] || { [ -n "$TS_STATE" ] && [ "$TS_STATE" != "Stopped" ]; }; }; then
    NEED_TS_DOWN=1
  fi

  if [ "$NEED_SYS_OFF" -eq 1 ] || [ "$NEED_CLASH_DIRECT" -eq 1 ] || [ "$NEED_TS_DOWN" -eq 1 ]; then
    if [ ! -f "$STATE_FILE" ] || ! grep -q "^MODE=bypassed_from_on$" "$STATE_FILE" 2>/dev/null; then
      cat > "$STATE_FILE" <<STATE
MODE=bypassed_from_on
WEB=$W_T
SECUREWEB=$S_T
SOCKS=$K_T
CLASH_MODE=${C_MODE:-rule}
TS_WAS_ON=$NEED_TS_DOWN
TS_ROUTE_ALL=${TS_ROUTE_ALL:-true}
STATE
    else
      if ! grep -q "^CLASH_MODE=" "$STATE_FILE" 2>/dev/null && [ -n "$C_MODE" ] && [ "$C_MODE" != "direct" ]; then
        echo "CLASH_MODE=$C_MODE" >> "$STATE_FILE"
      fi
      if ! grep -q "^TS_WAS_ON=1$" "$STATE_FILE" 2>/dev/null && [ "$NEED_TS_DOWN" -eq 1 ]; then
        if grep -q "^TS_WAS_ON=" "$STATE_FILE" 2>/dev/null; then
          sed -i '' 's/^TS_WAS_ON=.*/TS_WAS_ON=1/' "$STATE_FILE"
        else
          echo "TS_WAS_ON=1" >> "$STATE_FILE"
        fi
        if grep -q "^TS_ROUTE_ALL=" "$STATE_FILE" 2>/dev/null; then
          sed -i '' "s/^TS_ROUTE_ALL=.*/TS_ROUTE_ALL=${TS_ROUTE_ALL:-true}/" "$STATE_FILE"
        else
          echo "TS_ROUTE_ALL=${TS_ROUTE_ALL:-true}" >> "$STATE_FILE"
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
      if "$TS_BIN" down >/dev/null 2>&1; then
        log "Connected to travel router ($WIFI_IP) -> stopped local Tailscale (was state=${TS_STATE:-unknown}, want=${TS_WANT:-unknown}); using router Tailscale."
      else
        log "ERROR: failed to stop local Tailscale."
      fi
    fi
  else
    [ ! -f "$STATE_FILE" ] && echo "MODE=bypassed_from_off" > "$STATE_FILE"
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
      local en srv port rest
      en="${tuple%%|*}"
      rest="${tuple#*|}"
      srv="${rest%%|*}"
      port="${rest#*|}"
      if [ "$en" = "Yes" ]; then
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
      if [ -S "$CLASH_SOCK" ] && set_clash_mode "$SAVED_CLASH_MODE"; then
        log "Left travel router -> restored Clash Verge mode to '$SAVED_CLASH_MODE'."
      else
        ALL_OK=0
      fi
    fi

    if [ "$SAVED_TS_ON" = "1" ] && [ -x "$TS_BIN" ]; then
      TS_CUR_WANT=$(get_ts_pref WantRunning)
      if [ "$TS_CUR_WANT" != "true" ]; then
        # Run bare `tailscale up` with external 3s timeout so all existing non-default prefs are preserved
        python3 -c 'import subprocess,sys
try:
    subprocess.run([sys.argv[1], "up"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=3)
except subprocess.TimeoutExpired:
    pass
' "$TS_BIN" >/dev/null 2>&1 || true
        if [ "$(get_ts_pref WantRunning)" = "true" ]; then
          log "Left travel router -> restored local Tailscale (WantRunning=true, preserving existing prefs)."
        else
          log "ERROR: failed to restore local Tailscale."
          ALL_OK=0
        fi
      fi
    fi

    if [ "$ALL_OK" -eq 1 ]; then
      echo "MODE=normal" > "$STATE_FILE"
      log "Left travel router (now $WIFI_IP / gw=$WIFI_GW) -> restored saved Wi-Fi system proxy states."
    else
      log "Left travel router (now $WIFI_IP / gw=$WIFI_GW) -> deferred restore; keeping saved state."
    fi
  else
    grep -q "^MODE=normal$" "$STATE_FILE" 2>/dev/null || echo "MODE=normal" > "$STATE_FILE"
  fi
fi
