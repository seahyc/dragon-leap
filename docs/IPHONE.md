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

## Battery (`ios/Shared/Power.swift`, `ios/Shared/Telemetry.swift`)

A phone's cellular radio stays in a high-power state for several seconds after every exchange, so what drains the battery is how often the phone sends, not how much. Two things send on their own:

- **The control channel.** One long poll to the control plane. A command or a new profile answers it at once; otherwise the control plane holds it open and the phone sends again when it runs out.
- **WireGuard keepalives** while the tunnel carries traffic. They keep the phone reachable from home through the carrier's network address translation (NAT), at the price of a radio wake every 25 seconds.

| Power | Poll held | Keepalive on cellular | Keepalive on Wi-Fi |
|---|---|---|---|
| `baseline` (the first build) | 25 s | 25 s | 25 s |
| `saver` (default) | 290 s | none | 25 s |

Commands arrive at once in both: the held poll is answered as soon as a command is queued. With `saver` on cellular, home cannot start a connection to the phone while it sends nothing; the phone's own traffic still opens the way. The status then says `idle`: the tunnel is ready and nothing is using it. `connecting` means the phone has sent something and has had no answer.

**Telemetry.** With each check-in the phone reports counters: battery level and charging state, low power mode, thermal state, seconds per network type with the tunnel carrying or parked, check-ins (and how many were answered early or cut short to send changed status), failures, control channel bytes, tunnel bytes, and the CPU time of the extension and the app. No network names, addresses or places. The control plane keeps the last 2,000 samples per device. `dragonctl --device iphone battery [--hours H]` splits them into stretches of the same power setting, network and tunnel state and shows each stretch's cost per hour. Turn it off with `dragonctl --device iphone telemetry off` (or in the app).

**Why not silent push.** An Apple Push Notification service (APNs) silent push wakes the app, not the tunnel extension, and iOS limits them to a few an hour and drops them in low power mode. The held poll already brings the phone down to about twelve check-ins an hour with commands arriving at once, without an APNs key on the control plane.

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

## The public address

The phone is not a tailnet device: it reaches the control plane over the public internet with HTTPS. Any reverse proxy with a certificate works. If you already run the coordination server behind one, add a path such as `/dl` there and forward it over the tailnet to the machine running the control plane, letting through only that port. The service accepts the path with or without the `/dl` prefix. Never forward the admin port.

The address is configuration, so moving it needs no app change. Open the enrol link with the new address: the phone keeps its profile, because profiles belong to the device name. The tunnel can hold its last request for up to five minutes, so keep the old address up until `admin devices` shows a fresh check-in and no connection is left on the old one.

## Not done yet

Passkey enrolment (a one-time code stands in), route data from the phone, rule proposals from agents, the local-country list, TestFlight distribution.
