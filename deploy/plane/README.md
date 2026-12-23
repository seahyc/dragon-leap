# dragonplane (control plane)

You run this yourself, on any always-on Linux host with a public name and a TLS certificate.
It serves the product API (`/v1`, `/mcp`) and proxies only the Tailscale control paths and DERP
to a pinned Headscale on loopback. Headscale's own API, metrics and web pages are never
reachable. TCP 443 and UDP 3478 (STUN) are the only inbound ports.

```sh
tailnet/scripts/fetch-engine.sh /tmp/engine          # verified Headscale + engine
(cd tailnet && make build)
sudo ./install.sh --bin ../../tailnet/build/dragonplane --engine-dir /tmp/engine
# edit /etc/dragonleap/plane.toml (public_url, base_domain, TLS files), then:
sudo -u dragonplane dragonplane config check --config /etc/dragonleap/plane.toml
sudo systemctl enable --now dragonplane
sudo -u dragonplane dragonplane token create --config /etc/dragonleap/plane.toml --name admin --preset admin
```

Save the printed token to a `0600` file; it is shown once and stored only as a hash. Point
`dragonctl` at it (`~/.config/dragonleap/dragonleap.toml`, `[plane] url` and `token_file`) and run
`dragonctl account create <name>`, then `dragonctl pair --account <name> --key-out FILE`.

Notes

- `public_url`'s host must not be inside `network.base_domain` (Headscale refuses it).
- **Behind a TLS proxy** (Caddy, nginx): leave the TLS files empty and set `listen` to an address
  the proxy can reach. On a loopback address no extra setting is needed; on a private address (for
  example a Docker bridge, when the proxy runs in a container) also set `allow_insecure_http = true`
  and firewall that port to the proxy only. The proxy must pass `Upgrade` requests through and not
  buffer responses (Caddy: `reverse_proxy ... { flush_interval -1 }`). Keep the DNS record grey-cloud
  (DNS only): the control protocol and DERP cannot go through a proxying CDN.
- **Address ranges.** `network.ipv4_prefix` / `ipv6_prefix` default to Tailscale's own blocks. If a
  host will run both, give the plane a block Tailscale is not using (a `/16` inside `100.64.0.0/10`
  and a `/64` inside `fd7a:115c:a1e0::/48`) before the first device joins, so addresses never collide.
- The embedded relay is region 900. Add a cloud relay as `[[derp.extra_region]]`; running the
  `derper` there is the relay-fleet work (G5), not done yet.
- Every account can reach its own devices and nothing else until a policy says so. Agents use an
  `agent-propose` token; a person approves with `dragonctl approve <id> --acl --reason ...`.
- Back up `/var/lib/dragonleap/plane` (Headscale's database, keys, tokens, audit log): [deploy/backup](../backup/README.md).
- Use the CLI `token create` only for the first token; later tokens go through the API.

Files here: `plane.toml.example`, `dragonplane.service`, `install.sh`.
