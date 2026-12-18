# Dragon Leap on the iPhone

The Mac app and the iPhone app are one product: the same WireGuard exits, the same route rules and the same agent interface. This page covers what is built for the phone. The design is in `docs/DESIGN.md` in the private design repository ("One owner, many devices").

## Parts

| Part | Where | What it does |
|---|---|---|
| iPhone app and packet tunnel extension | `ios/` | The tunnel is WireGuardKit (the same pinned copy as the Mac engine, `ne/scripts/fetch-wireguardkit.sh`). It runs on every network through connect-on-demand and decides, per network, whether to carry traffic or park. |
| Control plane | `controlplane/` | A small always-on service: devices push status and pull commands. |
| `dragonctl --device NAME` | `lib/dragonleap/device.py` | `status`, `up`, `down`, `mode split\|full`, `on-demand cellular\|wifi on\|off`, and `dragonctl devices`, from any machine that holds a lease. |

## How the tunnel decides (`ios/Shared/Plan.swift`, tested in `ios/Tests/plan`)

- **Split mode** sends only the profile's routes through the tunnel. **Full mode** sends everything.
- **On-demand per network type:** engaged on cellular (default on) and on Wi-Fi (default off). `up` engages now on any network and lasts until the network changes. `down` parks the tunnel everywhere until `up`.
- **Parked** means the extension keeps running and talking to the control plane, but WireGuard is stopped and nothing is routed into it. That is how `up` can reach a phone that is "off".
- **A route that collides with the network the phone is standing on is dropped.** A phone on a LAN that uses the same subnet as a routed home LAN would otherwise send its replies to that LAN into the tunnel and cut its own connection to the machines next to it. If nothing is left, the tunnel parks. **Full mode parks on any network whose subnet the profile routes.**
- The phone's tunnel address is on the WireGuard subnet, so the Mac (through its home link) reaches the phone there from anywhere.

## Keys

- The WireGuard private key is generated on the phone and stays in the iOS keychain (access group shared by the app and the extension). It is never shown, logged, or sent. The public key is shown in the app and reported to the control plane.
- The device key (for signing control plane requests) is in the Secure Enclave.
- The profile the phone pulls holds endpoints, the server's public key and routes, no private keys.

## Install

1. Build and install a development build (the team must be a paid Apple Developer Program team: the Network Extension packet-tunnel entitlement is not available on a free team):

   ```sh
   bash ne/scripts/fetch-wireguardkit.sh
   (cd ios && xcodegen generate)
   xcodebuild -project ios/DragonLeapPhone.xcodeproj -scheme DragonLeapPhone -configuration Debug \
     -destination 'id=<device UDID>' -allowProvisioningUpdates -allowProvisioningDeviceRegistration build
   xcrun devicectl device install app --device <device UDID> <DerivedData>/Build/Products/Debug-iphoneos/DragonLeap.app
   ```

2. In the app, **Allow VPN configuration** (iOS asks the owner to confirm with Face ID or the passcode).
3. Enrol: `node controlplane/server.mjs admin enroll-code --name iphone` on the control plane machine, then open `dragonleap://enroll?url=<control plane address>&code=<code>` on the phone or type both into the app.
4. Set the profile (`admin profile iphone profile.json`) and give the phone **its own peer** on the router's WireGuard server, with the public key the app shows and the next free tunnel address. Do not reuse another app's peer: its private key lives only inside that app, and a separate peer lets the old app stay as a fallback.
5. **Take over from the WireGuard app** starts the tunnel and turns on connect-on-demand. Never run two tunnels at once: iOS runs one VPN at a time, so starting Dragon Leap stops the other app's tunnel. Leave that tunnel off and keep its configuration as a fallback; Dragon Leap never deletes it.

## Known dependency: Tailscale Funnel

The phone reaches the control plane over the public internet, with no Tailscale on the phone or the Mac. For now the machine running the control plane publishes it through **Tailscale Funnel** on a path of an existing Funnel port. That means the control plane's reachability depends on that machine's Tailscale node and Tailscale's relay service, even though no client needs Tailscale. Careful with `tailscale funnel --set-path`: without `--https=<port>` it uses port 443 and can switch a tailnet-only service on that port to public.

**Planned replacement: Cloudflare Tunnel** (`cloudflared` on the same machine, a hostname on the owner's own domain). The phone's control plane address is configuration, so the swap needs no app change. It was not used first because creating a tunnel and its DNS record needs an owner approval for each change.

## Not done yet

Passkey enrolment (a one-time code stands in), silent push (the running extension holds a long poll, and a periodic background refresh covers a phone whose tunnel is not running), route data from the phone, rule proposals from agents, the local-country list, TestFlight distribution.
