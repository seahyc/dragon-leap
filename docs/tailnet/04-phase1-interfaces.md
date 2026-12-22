# Phase 1 interfaces: `dragonplane`, `dragond`, `dragonctl`

Status: 2026-12-18. The contracts that `tailnet/` (Go) and `lib/dragonleap/tailnet.py`
(Python) are both built against. Pins: Headscale v0.29.8, Tailscale engine 1.106.6
(`tailnet/engine.lock`). No personal values anywhere in this document or the code.

## Boundaries

```
dragonctl / apps / agents ──HTTP+MCP──▶ dragonplane ──REST (loopback, API key)──▶ headscale (child)
        │                                   ▲  edge: TLS, allow-listed control paths proxied to headscale
        └──unix socket──▶ dragond ──LocalAPI + CLI──▶ pinned tailscaled (child) ──Tailscale control──▶ dragonplane edge
```

`dragonplane` is the only thing that talks to Headscale. Headscale listens on loopback only;
its `/api`, `/metrics`, `/swagger` and `/debug` paths are never proxied. `dragond` is the only
thing that talks to the engine. The engine's socket is private to `dragond`.

## dragonplane product API (`/v1`, JSON, bearer token)

Every request except `GET /v1/health` carries `Authorization: Bearer <token>`. A token has a
name, an optional `account` restriction, and scopes. Errors are
`{"error": {"code": "...", "message": "..."}}` with 400/401/403/404/409/502 as usual.
Mutations carry a `reason` string (body field); it is required for `DELETE`s and ACL applies and
recorded in the audit log with the token name as actor.

Scopes: `accounts:read accounts:write devices:read devices:write pairing:write netmap:read
acl:read acl:propose acl:write derp:read audit:read tokens:admin`. `admin` expands to all.
`agent-read` = the `:read` scopes (not `tokens:admin`). An agent-propose token adds `acl:propose`.

| Method + path | Scope | Notes |
|---|---|---|
| `GET /v1/health` | none | `{"ok":bool,"plane":"x","headscale":"up\|down","version":..}` |
| `GET /v1/accounts` | accounts:read | `{"accounts":[{"name","device_count","created_at"}]}` |
| `POST /v1/accounts` `{"name"}` | accounts:write | name `^[a-z][a-z0-9-]{1,31}$`. Idempotent: 200 if it exists, 201 if new |
| `GET /v1/devices?account=` | devices:read | `{"devices":[Device]}` |
| `GET /v1/devices/{id}` | devices:read | Device |
| `DELETE /v1/devices/{id}` `{"reason"}` | devices:write | revoke. The node leaves every netmap on the next map update |
| `POST /v1/pairings` `{"account","ttl":"10m","tags":[],"hostname":""}` | pairing:write | single-use, non-reusable pre-auth key. `ttl` max `pairing.max_ttl` (default 1h), default 10m. `tags` need an unrestricted token and a tag defined in the policy's `tag_owners` |
| `GET /v1/pairings?account=` | pairing:write | unused and used keys, key material redacted |
| `DELETE /v1/pairings/{id}` `{"reason"}` | pairing:write | expire a key |
| `GET /v1/netmap?account=` | netmap:read | agent view, below |
| `GET /v1/acl` | acl:read | `{"policy":Policy,"rendered":<headscale policy JSON>,"updated_at","updated_by"}` |
| `POST /v1/acl/validate` `{"policy":Policy}` | acl:read | `{"ok":bool,"errors":[..],"rendered":..}`; dry run, also runs Headscale's check |
| `PUT /v1/acl` `{"policy":Policy,"reason"}` | acl:write | validates, applies, audits |
| `POST /v1/acl/proposals` `{"policy","why","by"}` | acl:propose | stored, not applied |
| `GET /v1/acl/proposals` | acl:read | `{"proposals":[{"id","by","why","status":"open\|approved\|rejected","created_at","diff_summary"}]}` |
| `POST /v1/acl/proposals/{id}/approve` `{"reason"}` | acl:write | applies it, unless the policy changed after the proposal was made (409: propose again). `.../reject` likewise |
| `GET /v1/derp-map` | derp:read | effective map (embedded region + configured extra regions) |
| `GET /v1/audit?limit=100` | audit:read | newest first, `{"events":[{"ts","actor","action","target","reason","ok"}]}` |
| `GET/POST/DELETE /v1/tokens[/{id}]` | tokens:admin | token creation returns the secret once |
| `POST /mcp` | any (per tool) | MCP, JSON-RPC 2.0 over HTTP POST, same bearer token. `tools/list` shows only what the token may use. There is deliberately no pairing tool: a pairing key must not land in an agent's context |

**Device**: `{"id":"7","name":"laptop","dns_name":"laptop.<base_domain>","account":"alice",
"ips":["100.64.0.1"],"online":true,"last_seen":"RFC3339|null","tags":[],"created_at":"RFC3339",
"expires_at":"RFC3339|null","routes":{"advertised":[],"approved":[]}}`.

**Pairing** (create response): `{"id":"3","account","expires_at","single_use":true,"tags":[],
"login_server":"https://plane.example.com","key":"<secret, shown once>",
"uri":"dragonleap://pair?server=...&key=...","up_command":"dragonctl up --server ... --key-file KEYFILE"}`.

**Netmap**: `{"base_domain","generated_at","devices":[Device]}` (same shape as `GET /v1/devices`,
plus each device's `accessible_from`: ids of devices the policy lets reach it, computed by
the plane, or `null` if it cannot be computed).

**Policy** (typed, validated, default-deny): 
```json
{"groups":{"group:ops":["alice"]},
 "tag_owners":{"tag:server":["alice"]},
 "rules":[{"action":"accept","src":["account:alice","group:ops","tag:server","*"],
           "dst":[{"to":"tag:server","ports":"22,443"},{"to":"account:alice","ports":"*"}],
           "proto":""}]}
```
Selectors: `account:<name>`, `group:<name>`, `tag:<name>`, `*`, an IPv4/IPv6 address or CIDR.
`ports` is `*` or a comma list of ports and `a-b` ranges. `action` is only `accept`.
The plane always adds a baseline allowing each account to reach its own devices, unless
`acl.same_account_allow = false`. Everything else is denied.

## dragond local API (unix socket, JSON)

Socket `/run/dragonleap/dragond.sock` by default (override `DRAGOND_SOCKET` / config), mode
`0600`, or `0660` with the configured group. Filesystem permissions are the authentication.
An optional `api.agent_socket` serves only the read endpoints, `ping` and `POST /v1/proposals`:
it cannot `up`, `down`, `logout`, set an exit or answer a proposal. Without it, "agents propose,
the user decides" holds at the MCP boundary and by convention only, because anything that can
reach the main socket can also answer.

| Method + path | Does |
|---|---|
| `GET /v1/status` | the status contract, from cached probes. Instant |
| `GET /v1/doctor` | runs every probe now (10–20 s); same shape plus `probes`, `verdict`, `suggested_fix` |
| `GET /v1/netmap` | `{"self":{..},"peers":[Peer]}` |
| `POST /v1/up` | `{"control_url","auth_key","hostname","accept_dns":true,"advertise_routes":[],"advertise_exit_node":false}`. `auth_key` may be omitted if already logged in. Returns the status |
| `POST /v1/down` | stop the engine's data plane, keep the node key |
| `POST /v1/logout` | forget this device on the engine side |
| `POST /v1/ping` `{"peer"}` | disco ping: `{"ok","path":"direct\|derp","latency_ms","endpoint","relay"}` |
| `POST /v1/exit` `{"peer":"name\|ip\|none"}` | choose or clear the exit node |
| `POST /v1/proposals` `{"kind":"exit\|routes","value","why","by"}` | agents propose; nothing changes |
| `GET /v1/proposals` | open and decided proposals |
| `POST /v1/proposals/{id}/answer` `{"answer":"yes\|no"}` | the user's decision; `yes` applies it |
| `GET /v1/version` | dragond and engine versions |

**Status contract** (`/v1/status`, and the `tailnet` key of `dragonctl status --json`):
```json
{"schema":1,"product":"dragond","version":"0.1.0",
 "engine":{"name":"tailscaled","version":"1.106.6","mode":"tun|userspace","running":true,"backend_state":"Running"},
 "state":"connected|degraded|needs_login|stopped|starting|error",
 "health":"working|trouble|down|off|unknown",
 "detail":"one human sentence",
 "failing_layer":null,
 "suggested_fix":null,
 "self":{"hostname":"","dns_name":"","ips":[],"control_url":"","key_expiry":null},
 "layers":[{"name":"engine","ok":true,"skipped":false,"detail":"","ms":null}],
 "path":{"summary":"direct|derp|mixed|none|no_peers","direct":0,"derp":0,"none":0,"home_derp":"dl"},
 "peers":[{"name":"","dns_name":"","ips":[],"online":true,"path":"direct|derp|none",
           "endpoint":"","relay":"","last_handshake":null,"os":""}],
 "coexistence":{"foreign_tailscale":false,"evidence":[],"mode":"tun|userspace","note":""},
 "checked_at":"RFC3339"}
```
Layers are ordered `engine, auth, control, derp, dns, path`. `failing_layer` is the first layer
with `ok:false` and `skipped:false`, else `null`. `health` is `working` when none fails and every
online peer has a path; `trouble` when a layer fails but the engine runs; `down` when the engine is
not running; `off` after `down`; `unknown` before the first probe. `dns` is skipped when MagicDNS is
off. `path` is skipped when there is no online peer.

## dragonctl tailnet verbs

Read (always fine): `status [--json]`, `doctor [--json]`, `netmap [--json]`, `ping <peer>`,
`device list|show`, `acl show|validate|proposals`, `derp-map`, `audit`, `proposals`.
Change (only when asked): `up --server URL (--key-file F | --key-stdin)`, `down`, `logout`,
`exit set <peer>|none`, `pair [--account A] [--ttl 10m] [--tag t] [--key-out FILE]`,
`device revoke <id> --reason ".."`, `acl apply FILE --reason ".."`, `account create <name>`.
Propose (agents): `acl propose FILE --why ".."`, `exit propose <peer> --why ".."`,
`routes propose <cidr> --why ".."`. The user decides: `approve <id>` / `reject <id>`.

Secrets never go on argv: keys come from `--key-file` or `--key-stdin`; the plane token comes
from a `0600` file named in config or `DRAGONLEAP_PLANE_TOKEN_FILE`.

Client config (`~/.config/dragonleap/dragonleap.toml`, then `/etc/dragonleap/dragonleap.toml`):
```toml
[plane]
url = "https://plane.example.com"
token_file = "~/.config/dragonleap/plane.token"
[dragond]
socket = "/run/dragonleap/dragond.sock"
```
Precedence: flags, environment (`DRAGONLEAP_PLANE_URL`, `DRAGONLEAP_PLANE_TOKEN_FILE`,
`DRAGOND_SOCKET`), user config, system config, defaults.
