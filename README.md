# Crosswind

> A tiny Docker image that links a home server to a public VPS with WireGuard and forwards selected ports to it. Configured entirely through environment variables.

## What it does

- **Server mode** (runs on the VPS): terminates the WireGuard tunnel and forwards the ports you choose to the home server.
- **Client mode** (runs at home): connects to the VPS and lets other containers expose ports.

```
            internet
               |
        +------v-------+                       +--------------------+
        |     VPS      |   WireGuard tunnel    |    Home server     |
        |  MODE=server |<--------------------->|    MODE=client     |
        |  (host net)  |   10.13.13.1 <-> .2   |  traefik, etc. via |
        |  DNAT 80/443 |                       |  network_mode:     |
        +--------------+                       |  service:wireguard |
                                               +--------------------+
```

Moving to a new VPS or home server means copying one `docker-compose.yml` and one `.env`.

## Requirements

- Linux host on both sides with Docker and Docker Compose
- WireGuard kernel module on both hosts (included in current mainstream distros)
- VPS: public IP, a reachable UDP port for WireGuard (default `51820`)
- VPS: IP forwarding enabled on the host (see below)

## Quick start

### 1. Generate two key pairs

Run once per side (twice in total):

```sh
docker run --rm proxilith/crosswind keygen
```

Place each side's **private** key into its own `.env` and place the **public** key to the *other* side's `.env`.

### 2. Enable IP forwarding on the VPS

```sh
sysctl -w net.ipv4.ip_forward=1
echo 'net.ipv4.ip_forward=1' | sudo tee /etc/sysctl.d/99-wg-tunnel.conf
```

### 3. Start the server (VPS)

`docker-compose.yml`:

```yaml
services:
  wireguard:
    image: proxilith/crosswind
    network_mode: host
    cap_add: [NET_ADMIN]
    restart: unless-stopped
    env_file: .env
    environment:
      MODE: server
      FORWARD_TCP: "80,443"
      FORWARD_UDP: ""
```

`.env`:

```
WG_PRIVATE_KEY=<server private key>
WG_PEER_PUBLIC_KEY=<client public key>
```

```sh
docker compose up -d
```

### 4. Start the client (home server)

`docker-compose.yml`:

```yaml
services:
  crosswind:
    image: proxilith/crosswind
    container_name: crosswind
    cap_add: [NET_ADMIN]
    restart: unless-stopped
    env_file: .env
    networks: [tunnel]   # default = internet access to reach the VPS
    environment:
      MODE: client
      VPS_IP: <vps ip or hostname>

networks:
  tunnel:
    external: true                  # attach the services you expose to this network too
```

`.env`:

```
WG_PRIVATE_KEY=<client private key>
WG_PEER_PUBLIC_KEY=<server public key>
```

```sh
docker compose up -d
```

### 5. Connect services
Add `network_mode: container:crosswind` to your service's compose file!
```
services:
  traefik:
    image: traefik:v3.7i           # or any service of your choice
    network_mode: "container:crosswind"
```
### 6. Verify

```sh
docker compose logs crosswind      # look for "peer handshake OK"
curl -I http://<vps ip>            # reaches the service on the home server
```

## Configuration

### Basic

| Variable | Mode | Required | Description |
|---|---|---|---|
| `MODE` | both | yes | `server` or `client` |
| `WG_PRIVATE_KEY` | both | yes | This side's private key (put it in `.env`) |
| `WG_PEER_PUBLIC_KEY` | both | yes | The other side's public key |
| `VPS_IP` | client | yes | IP or hostname of the VPS (a hostname is resolved once at startup) |
| `FORWARD_TCP` | server | no | Comma-separated TCP ports or ranges to forward, e.g. `80,443,25565-25570` |
| `FORWARD_UDP` | server | no | Same, for UDP |

### Advanced (usually not needed)

Both sides must use the same values for the tunnel settings.

| Variable | Default | Description |
|---|---|---|
| `WG_PORT` | `51820` | WireGuard UDP port on the VPS |
| `TUNNEL_SERVER_IP` | `10.13.13.1` | Tunnel address of the server |
| `TUNNEL_CLIENT_IP` | `10.13.13.2` | Tunnel address of the client (forwarded traffic is sent here) |
| `TUNNEL_CIDR` | `24` | Tunnel subnet prefix length |
| `WG_INTERFACE` | `wgt0` | Name of the WireGuard interface (not `wg0` by default, so it never clobbers an existing one) |
| `PUBLIC_IF` | auto | Server only: public network interface, detected from the default route |

## How it works

**Server:** creates the WireGuard interface and loads one nftables table (`wgtunnel`) containing:

- DNAT from the public interface to the client's tunnel IP for each forwarded port
- masquerade for traffic leaving through the public interface from the tunnel
- a forward chain that allows only established traffic, tunnel egress, and DNAT'd flows

On shutdown the table and the interface are removed. The container touches nothing else.

**Client:** creates the interface, adds a host route to the VPS outside the tunnel, and replaces the default route with the tunnel (`AllowedIPs = 0.0.0.0/0`). Containers sharing its network namespace see the real source IPs of incoming connections.

## Troubleshooting

| Symptom | Check |
|---|---|
| `IP forwarding is off` at startup | Set `net.ipv4.ip_forward=1` on the VPS host |
| `cannot create WireGuard interface` | Missing `NET_ADMIN`, or no WireGuard kernel module on the host |
| `no default route in container` | The client needs a non-internal Docker network (add `default` to `networks`) |
| No handshake | Keys swapped or mistyped, wrong `VPS_IP`, `<WG_PORT>/udp` blocked at the VPS or cloud firewall |
| Handshake OK, port unreachable | `nft list ruleset` on the VPS; `tcpdump -ni <public if> port <port>` and `tcpdump -ni wgt0 port <port>`; check ufw/Docker forward policy |
| Services behind the client unreachable after the wireguard container restarts | Restart the containers that use `network_mode: service:wireguard` |

## Limitations

- Forwarded ports are the same on the public and the home side (no `public:target` mapping yet)
- One server, one client (a single peer)
- IPv4 only
- `VPS_IP` hostnames are resolved only at startup
- No built-in health check yet

## Security

- The server container runs with host networking and `NET_ADMIN`, which gives it control over the VPS network stack. Only run images you built or trust.
- Keep `.env` private: `chmod 600 .env` and never commit it.
- Rotate keys by generating a new pair on both sides and restarting.

## Building from source

```sh
git clone https://github.com/proxilith/crosswind
cd crosswind
docker build -t crosswind .
```

## License

MIT — see [LICENSE](LICENSE).
