# Access away from home

A public HTTPS domain lets the iPhone app connect without a VPN app. DNS alone does not connect your domain to a private Pi: inbound routing, a certificate and the reverse proxy must also work.

## Included Caddy setup

1. Choose a domain/subdomain you control, for example `photos.example.com`.
2. Create an A record pointing to your home's public IPv4 address. Remove conflicting records for this subdomain only. Publish AAAA only if IPv6 routing and firewall access to your server actually work. Leave unrelated website records unchanged.
3. Reserve the Pi's LAN address in your router. Forward public TCP ports **80 and 443** to that Pi. Do not forward SSH or API port 8000.
4. Set `PHOTOS_DOMAIN` to your domain and `HOST_BIND=127.0.0.1` in `.env`.
5. Start the included proxy:

```bash
docker compose --profile https up -d --build
```

Caddy obtains/renews the certificate and proxies to the API over the Compose network. See [Caddy automatic HTTPS](https://caddyserver.com/docs/automatic-https). Keep its named volumes; they hold certificate/account state. The API remains accessible to Caddy while its host port is loopback-only.

Open `https://photos.example.com/health` from mobile data, then enter that same base address in Banana Cloud. Use normal certificate verification. Public access exposes the login/API, not an anonymous photo gallery; account permissions still apply.

## Common problems

- **Carrier-grade NAT or blocked inbound ports:** ordinary port forwarding will not work. Ask the ISP for a reachable public address or choose a separate secure tunnel/reverse proxy. None is installed automatically by this project.
- **Dynamic public IP:** update the DNS record when it changes, using your router/provider's supported mechanism.
- **Works on mobile data but fails on home Wi-Fi:** the router may lack NAT loopback. Configure local DNS to resolve the domain to the Pi's private address, or use the LAN server address at home. If the API binds only to loopback, LAN HTTP is unavailable; prefer local DNS with HTTPS rather than exposing port 8000 publicly.
- **Certificate error:** check DNS, port forwarding, the device clock and proxy logs. Do not disable certificate validation.
- **Slow video:** public access cannot exceed your home's upload bandwidth. The server streams original video with byte-range support; large/high-bitrate originals need sufficient bandwidth. Eligible recent cached videos can play locally.

Check proxy logs with `docker compose --profile https logs --tail=100 caddy`. Keep request-path logging disabled because scoped playback URLs contain bearer tickets. Protect the host and maintain an independent backup before Internet exposure.
