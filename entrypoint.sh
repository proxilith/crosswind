#!/bin/sh
set -eu

log() { echo "[wg-tunnel] $*"; }
die() { echo "[wg-tunnel] ERROR: $*" >&2; exit 1; }

# ---- helper: docker run --rm <image> keygen ----
if [ "${1:-}" = "keygen" ]; then
  priv=$(wg genkey)
  echo "private key: $priv"
  echo "public key:  $(printf '%s' "$priv" | wg pubkey)"
  exit 0
fi

# ---- basic config ----
MODE=${MODE:-}
WG_PRIVATE_KEY=${WG_PRIVATE_KEY:-}
WG_PEER_PUBLIC_KEY=${WG_PEER_PUBLIC_KEY:-}
VPS_IP=${VPS_IP:-}                                   # client mode
FORWARD_TCP=$(printf '%s' "${FORWARD_TCP:-}" | tr -d ' ')   # server mode
FORWARD_UDP=$(printf '%s' "${FORWARD_UDP:-}" | tr -d ' ')   # server mode

# ---- advanced config ----
WG_PORT=${WG_PORT:-51820}
TUNNEL_SERVER_IP=${TUNNEL_SERVER_IP:-10.13.13.1}
TUNNEL_CLIENT_IP=${TUNNEL_CLIENT_IP:-10.13.13.2}
TUNNEL_CIDR=${TUNNEL_CIDR:-24}
WG_INTERFACE=${WG_INTERFACE:-wgt0}
PUBLIC_IF=${PUBLIC_IF:-}                             # server: auto-detected
WG_IF=$WG_INTERFACE

# ---- validation ----
is_key()  { printf '%s' "$1" | grep -Eq '^[A-Za-z0-9+/]{43}=$'; }
is_ipv4() { printf '%s' "$1" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; }
is_ports(){ printf '%s' "$1" | grep -Eq '^[0-9]+(-[0-9]+)?(,[0-9]+(-[0-9]+)?)*$'; }

case "$MODE" in server|client) ;; *) die "MODE must be 'server' or 'client'";; esac
is_key "$WG_PRIVATE_KEY"     || die "WG_PRIVATE_KEY missing or malformed"
is_key "$WG_PEER_PUBLIC_KEY" || die "WG_PEER_PUBLIC_KEY missing or malformed"
is_ipv4 "$TUNNEL_SERVER_IP"  || die "TUNNEL_SERVER_IP is not an IPv4 address"
is_ipv4 "$TUNNEL_CLIENT_IP"  || die "TUNNEL_CLIENT_IP is not an IPv4 address"
printf '%s' "$WG_PORT" | grep -Eq '^[0-9]+$' || die "WG_PORT must be a number"
printf '%s' "$TUNNEL_CIDR" | grep -Eq '^[0-9]+$' || die "TUNNEL_CIDR must be a number"

cleanup() {
  log "shutting down"
  nft delete table ip wgtunnel 2>/dev/null || true
  ip link del "$WG_IF" 2>/dev/null || true
}
trap 'cleanup; exit 0' TERM INT

# idempotent start (covers a previous crash)
nft delete table ip wgtunnel 2>/dev/null || true
ip link del "$WG_IF" 2>/dev/null || true

ip link add "$WG_IF" type wireguard \
  || die "cannot create WireGuard interface (missing NET_ADMIN, or no wireguard kernel module on the host?)"

if [ "$MODE" = "server" ]; then
  # ---------------- SERVER ----------------
  [ -z "$FORWARD_TCP" ] || is_ports "$FORWARD_TCP" || die "FORWARD_TCP: use e.g. 80,443,25565-25570"
  [ -z "$FORWARD_UDP" ] || is_ports "$FORWARD_UDP" || die "FORWARD_UDP: use e.g. 25565,24454"
  [ -n "$FORWARD_TCP$FORWARD_UDP" ] || log "WARNING: no FORWARD_TCP/FORWARD_UDP set, nothing will be forwarded"

  PUB_IF=${PUBLIC_IF:-$(ip route show default | awk '/^default/ {print $5; exit}')}
  [ -n "$PUB_IF" ] || die "could not detect public interface, set PUBLIC_IF"
  [ "$(cat /proc/sys/net/ipv4/ip_forward)" = 1 ] \
    || die "IP forwarding is off. On the host run: sysctl -w net.ipv4.ip_forward=1 (and persist it in /etc/sysctl.d/)"

  printf '%s' "$WG_PRIVATE_KEY" | wg set "$WG_IF" \
    listen-port "$WG_PORT" private-key /dev/stdin \
    peer "$WG_PEER_PUBLIC_KEY" allowed-ips "$TUNNEL_CLIENT_IP/32"
  ip addr add "$TUNNEL_SERVER_IP/$TUNNEL_CIDR" dev "$WG_IF"
  ip link set "$WG_IF" up

  DNAT=""
  [ -z "$FORWARD_TCP" ] || DNAT="$DNAT
    iifname \"$PUB_IF\" tcp dport { $FORWARD_TCP } dnat to $TUNNEL_CLIENT_IP"
  [ -z "$FORWARD_UDP" ] || DNAT="$DNAT
    iifname \"$PUB_IF\" udp dport { $FORWARD_UDP } dnat to $TUNNEL_CLIENT_IP"

  nft -f - <<EOF
table ip wgtunnel {
  chain prerouting {
    type nat hook prerouting priority dstnat; policy accept;$DNAT
  }
  chain postrouting {
    type nat hook postrouting priority srcnat; policy accept;
    iifname "$WG_IF" oifname "$PUB_IF" masquerade
  }
  chain forward {
    type filter hook forward priority filter; policy drop;
    ct state established,related accept
    iifname "$WG_IF" oifname "$PUB_IF" accept
    iifname "$PUB_IF" oifname "$WG_IF" ct status dnat accept
  }
}
EOF
  log "server up on $PUB_IF, wg ${WG_PORT}/udp, tcp=[${FORWARD_TCP:-none}] udp=[${FORWARD_UDP:-none}] -> $TUNNEL_CLIENT_IP"

else
  # ---------------- CLIENT ----------------
  [ -n "$VPS_IP" ] || die "VPS_IP must be set in client mode (IP or hostname of the VPS)"

  if is_ipv4 "$VPS_IP"; then
    ENDPOINT_IP=$VPS_IP
  else
    ENDPOINT_IP=$(getent ahostsv4 "$VPS_IP" | awk '{print $1; exit}')
    [ -n "$ENDPOINT_IP" ] || die "could not resolve VPS_IP '$VPS_IP'"
  fi

  GW=$(ip route show default | awk '/^default/ {print $3; exit}')
  DEV=$(ip route show default | awk '/^default/ {print $5; exit}')
  [ -n "$GW" ] && [ -n "$DEV" ] \
    || die "no default route in container. It needs a non-internal docker network to reach the VPS"

  printf '%s' "$WG_PRIVATE_KEY" | wg set "$WG_IF" \
    private-key /dev/stdin \
    peer "$WG_PEER_PUBLIC_KEY" endpoint "$ENDPOINT_IP:$WG_PORT" \
    allowed-ips 0.0.0.0/0 persistent-keepalive 25
  ip addr add "$TUNNEL_CLIENT_IP/$TUNNEL_CIDR" dev "$WG_IF"
  ip link set "$WG_IF" up

  # keep the route to the VPS outside the tunnel, send everything else through it
  ip route add "$ENDPOINT_IP/32" via "$GW" dev "$DEV"
  ip route replace default dev "$WG_IF"
  log "client up, all traffic goes through $ENDPOINT_IP:$WG_PORT"
fi

( sleep 15
  if wg show "$WG_IF" latest-handshakes | awk '$2>0 {f=1} END {exit !f}'; then
    log "peer handshake OK"
  else
    log "WARNING: no handshake yet. Check keys, VPS_IP and that ${WG_PORT}/udp is reachable"
  fi ) &

tail -f /dev/null & wait $!
