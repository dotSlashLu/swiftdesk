# ScreenSwoop Zero-Knowledge Relay

A lightweight, single-binary, zero-dependency Go relay server for ScreenSwoop (Apache-2.0).

## Security Model

- **Zero-Knowledge**: The relay forwards opaque `ChaCha20-Poly1305` ciphertext between peers. It never sees video frames, audio, keystrokes, clipboard data, or connection passwords.
- **Anti-Spoofing Registration**: Hosts authenticate `/v1/register` by signing a server-issued 32-byte nonce with their Ed25519 private key; the relay derives the `DeviceID` directly from the verified public key.
- **Extensible Authorization**: Ships with `--auth-token` (`SWIFTDESK_RELAY_TOKEN`) for private self-hosting and a clean `auth.Authorizer` interface + per-session bandwidth `Quota` for future managed relay deployments.

## Quick Deployment (Docker + Nginx / Caddy TLS)

```sh
cd relay
SWIFTDESK_RELAY_TOKEN="your-secret-token" docker compose up -d --build
```

### Caddy Example (`relay.example.com`)

```caddy
relay.example.com {
    reverse_proxy 127.0.0.1:8443
}
```

### Nginx Example (`relay.example.com`)

```nginx
server {
    listen 443 ssl http2;
    server_name relay.example.com;

    location / {
        proxy_pass http://127.0.0.1:8443;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host $host;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        proxy_buffering off;
    }
}
```

## Endpoints

- `GET /healthz` — Health check & online host count
- `GET /metrics` — JSON counters (`online_hosts`, `active_tunnels`, `total_tunnels`, `total_bytes_relayed`, `auth_failures`)
- `WS  /v1/register` — Host Ed25519 registration & incoming session signaling
- `WS  /v1/connect?target=<DEVICE_ID>` — Client tunnel request
- `WS  /v1/tunnel?token=<SESSION_TOKEN>` — Host paired binary tunnel
