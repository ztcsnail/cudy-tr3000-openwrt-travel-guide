#!/bin/sh
# Auto-toggle Nikki (Mihomo) IPv6 based on upstream public IPv6 availability.
# Triggered by /etc/hotplug.d/iface/99-nikki-ipv6-auto or run manually.
# Deploy to: /usr/local/bin/nikki-ipv6-auto.sh (chmod +x)

LOCK_FILE="/tmp/nikki-ipv6-auto.lock"
FAIL_FLAG="/tmp/nikki-ipv6-auto.failed"
DELAY=3
DRY_RUN=0

while [ $# -gt 0 ]; do
	case "$1" in
		--no-delay) DELAY=0 ;;
		--dry-run) DRY_RUN=1 ;;
	esac
	shift
done

for cmd in ip uci flock; do
	if ! command -v "$cmd" >/dev/null 2>&1; then
		logger -t nikki-ipv6-auto "Missing required command: $cmd"
		echo "error: missing required command: $cmd" >&2
		exit 1
	fi
done

# Delay BEFORE acquiring lock so concurrent hotplug bursts do not stack sleep intervals
if [ "$DELAY" -gt 0 ]; then
	sleep "$DELAY"
fi

exec 9>"$LOCK_FILE"
if ! flock -x 9; then
	logger -t nikki-ipv6-auto "Failed to acquire lock: $LOCK_FILE"
	echo "error: failed to acquire lock" >&2
	exit 1
fi

# Detect upstream public unicast IPv6 (2000::/3) on the SAME outbound device as default IPv6 route,
# excluding local/LAN/VPN interfaces and tentative/dadfailed/deprecated addresses.
has_upstream_public_v6() {
	devs="$(ip -6 route show default 2>/dev/null \
		| awk '$1 == "default" { for (i=1; i<=NF; i++) if ($i == "dev" && (i+1)<=NF) print $(i+1) }' \
		| grep -Ev "^(lo|br-lan|tailscale0|nikki)$" \
		| sort -u)"
	[ -n "$devs" ] || return 1
	for d in $devs; do
		if ip -6 addr show dev "$d" scope global 2>/dev/null \
			| grep -E 'inet6[[:space:]]+[23][0-9a-fA-F]{3}:' \
			| grep -Ev '(tentative|dadfailed|deprecated)' \
			| grep -q .; then
			return 0
		fi
	done
	return 1
}

if has_upstream_public_v6; then
	WANT=1
else
	WANT=0
fi

CUR_IPV6="$(uci -q get nikki.mixin.ipv6 || echo unset)"
CUR_DNS_IPV6="$(uci -q get nikki.mixin.dns_ipv6 || echo unset)"
CUR_PROXY_IPV6="$(uci -q get nikki.proxy.ipv6_proxy || echo unset)"

if [ "$DRY_RUN" = "1" ]; then
	echo "DRY_RUN: want=$WANT current=(ipv6=$CUR_IPV6 dns_ipv6=$CUR_DNS_IPV6 ipv6_proxy=$CUR_PROXY_IPV6) fail_flag=$([ -f "$FAIL_FLAG" ] && echo 1 || echo 0)"
	exit 0
fi

if [ ! -f "$FAIL_FLAG" ] && [ "$CUR_IPV6" = "$WANT" ] && [ "$CUR_DNS_IPV6" = "$WANT" ] && [ "$CUR_PROXY_IPV6" = "$WANT" ]; then
	logger -t nikki-ipv6-auto "IPv6 state unchanged (want=$WANT), skip reload"
	echo "unchanged: want=$WANT"
	exit 0
fi

if ! uci set nikki.mixin.ipv6="$WANT" \
	|| ! uci set nikki.mixin.dns_ipv6="$WANT" \
	|| ! uci set nikki.proxy.ipv6_proxy="$WANT" \
	|| ! uci commit nikki; then
	touch "$FAIL_FLAG"
	logger -t nikki-ipv6-auto "UCI update/commit failed (want=$WANT), marked for retry"
	echo "uci_failed: want=$WANT" >&2
	exit 1
fi

VERIFY_IPV6="$(uci -q get nikki.mixin.ipv6 || echo unset)"
VERIFY_DNS_IPV6="$(uci -q get nikki.mixin.dns_ipv6 || echo unset)"
VERIFY_PROXY_IPV6="$(uci -q get nikki.proxy.ipv6_proxy || echo unset)"
if [ "$VERIFY_IPV6" != "$WANT" ] || [ "$VERIFY_DNS_IPV6" != "$WANT" ] || [ "$VERIFY_PROXY_IPV6" != "$WANT" ]; then
	touch "$FAIL_FLAG"
	logger -t nikki-ipv6-auto "UCI read-back mismatch (want=$WANT), marked for retry"
	echo "verify_failed: want=$WANT" >&2
	exit 1
fi

logger -t nikki-ipv6-auto "Upstream IPv6 changed -> set nikki ipv6/dns_ipv6/ipv6_proxy=$WANT and reload"
if /etc/init.d/nikki reload; then
	rm -f "$FAIL_FLAG"
	echo "updated: want=$WANT"
else
	touch "$FAIL_FLAG"
	logger -t nikki-ipv6-auto "Reload failed (want=$WANT), marked for retry"
	echo "reload_failed: want=$WANT" >&2
	exit 1
fi
