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
- The embedded relay is region 900. Add a cloud relay as `[[derp.extra_region]]`; running the
  `derper` there is the relay-fleet work (G5), not done yet.
- Every account can reach its own devices and nothing else until a policy says so. Agents use an
  `agent-propose` token; a person approves with `dragonctl approve <id> --acl --reason ...`.
- Back up `/var/lib/dragonleap/plane` (Headscale's database, keys, tokens, audit log).
- Use the CLI `token create` only for the first token; later tokens go through the API.

Files here: `plane.toml.example`, `dragonplane.service`, `install.sh`.
