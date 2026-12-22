# Dragon Leap control plane

A small service the owner runs on a machine that is always on. It holds no traffic. It keeps:

- the **devices** (a phone, later a Mac), each with a public key from enrolment;
- each device's latest **status**, which the device pushes;
- each device's **profile** (exits and routes), set by the owner and pulled by the device;
- a **queue of commands** for each device, which the device pulls and answers.

No dependencies: Node 20 or newer. State is one JSON file (`~/.local/share/dragonleap-cp/state.json`, mode 0600).

## Who can do what

| Who | How they prove it | What they can do |
|---|---|---|
| **Device** | Signs every request with its own key (ECDSA, curve P-256; on an iPhone the key lives in the Secure Enclave and cannot be read out). The signature covers method, path, time, a one-use nonce and the body hash, so a recorded request cannot be replayed or altered. | Push status, pull commands and profile, answer commands. |
| **Agent** | A **lease**: a bearer token with a scope (`read`, `propose`, `switch`) and an expiry. | `read`: list devices and status. `switch`: also queue commands (up, down, mode, on-demand, exit, power, telemetry). Each command records the lease that sent it. |
| **Owner** | A second listener on `127.0.0.1` only (port 8831), used through `server.mjs admin ...` on the machine that runs the service. | Mint enrolment codes and leases, set profiles, read the audit log. |

### Enrolment (a one-time code for now)

The design calls for a passkey (a phishing-resistant sign-in stored on a device the owner holds) to authorise enrolment. **This is a stub:** the owner mints a one-time code (`admin enroll-code`), valid for 15 minutes and usable once, and the new device proves it holds its key by signing the code. Five wrong guesses lock enrolment for five minutes. Replace `enroll()` with a passkey ceremony later; nothing else changes.

## Run

```sh
node server.mjs serve                      # public listener 127.0.0.1:8830, admin 127.0.0.1:8831
node server.mjs admin enroll-code --name iphone
node server.mjs admin lease --label mac-dragonctl --scope switch --hours 720
node server.mjs admin profile iphone profile.json
node server.mjs admin devices
node server.mjs admin audit
```

`dragonleap-cp.service` is a systemd user unit. The public listener has to be reachable from the internet over HTTPS: put it behind a Cloudflare Tunnel, or Tailscale Funnel on a path (`tailscale funnel --bg --set-path /dl http://127.0.0.1:8830`; the service accepts the path with or without the `/dl` prefix). Never expose the admin port. Funnel is a known dependency for now; a Cloudflare Tunnel is the planned replacement (see `docs/IPHONE.md`). Pass `--https=<port>` explicitly: the default port can turn a tailnet-only service public.

## Wire format

Device calls are `POST` with a JSON body and these headers: `x-dl-device`, `x-dl-time` (Unix seconds, within two minutes of the server's clock), `x-dl-nonce` (random, never reused) and `x-dl-sig` (base64 of the 64-byte `r||s` signature over `DL1\n<METHOD>\n<path>\n<time>\n<nonce>\n<sha256 hex of body>`).

- `POST /v1/enroll` `{code, pubkey, sig}`: `pubkey` is the base64 of the 65-byte uncompressed point and `sig` signs `DL1-enroll\n<code>\n<pubkey>`.
- `POST /v1/sync` `{status?, wg_public_key?, profile_rev, wait}`: stores the status; returns `{commands, profile_rev, profile?}`. With `wait` (up to 300 seconds) the call is held open until a command or a new profile arrives, so commands reach a running device at once. A status with `telemetry` is also kept as history (the last 2,000 samples).
- `POST /v1/ack` `{id, ok, result, status?}`.

Agent calls carry `Authorization: Bearer <lease>`: `GET /v1/devices`, `GET /v1/devices/<name>`, `GET /v1/devices/<name>/history?since=<unix seconds>` (telemetry samples), `POST /v1/devices/<name>/commands` `{op, args, wait}` (waits for the device's answer), `GET /v1/commands/<id>`.

## Test

```sh
node --test server.test.mjs
```
