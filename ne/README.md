# Dragon Leap: Network Extension engine

Dragon Leap is a menu bar app plus a WireGuard packet-tunnel system extension. The model is simple: **choose an exit or Off**. The user's choice always wins. The app never switches exits by itself.

## Layout

```
ne/
  project.yml                 XcodeGen spec (the .xcodeproj is generated and gitignored)
  scripts/fetch-wireguardkit.sh   fetches wireguard-apple at a pinned commit into Vendor/ and patches it
  App/                        DragonLeap.app: menu bar, LSUIElement, macOS 14+
    main.swift                menu: exits, Off, Add Exit…, Remove Exit, Quit; the 龙 icon
    Engine.swift              one NETunnelProviderManager per exit, the user's choice, status.json
    ExtensionInstaller.swift  OSSystemExtensionRequest activation
    Info.plist, DragonLeap.entitlements       (generated from project.yml)
  Tunnel/                     DragonLeapTunnel system extension (com.seahyc.dragonleap.tunnel)
    main.swift                NEProvider.startSystemExtensionMode()
    PacketTunnelProvider.swift  WireGuardAdapter from WireGuardKit
    Info.plist, DragonLeapTunnel.entitlements (generated from project.yml)
  Shared/                     compiled into both targets
    Shared.swift              app group, bundle IDs, providerConfiguration keys
    Go/                       a tunnel inside a tunnel (via.go), copied into WireGuardKitGo
    Vendor/                   wireguard-apple's wg-quick parser (MIT; WireGuardKit does not ship it)
  Vendor/wireguard-apple/     fetched by the script, gitignored
```

Targets:

| Target | Type | Notes |
|---|---|---|
| `WireGuardGoBridge` | external build (`/usr/bin/make`) | Builds `libwg-go.a` from `Vendor/wireguard-apple/Sources/WireGuardKitGo`, the step wireguard-apple's README describes for macOS. Needs Go (`/opt/homebrew/bin/go`; Go 1.27 works). |
| `DragonLeapTunnel` | system extension | `NEPacketTunnelProvider`. Depends on the bridge and on the `WireGuardKit` package. |
| `DragonLeap` | app | Embeds the extension in `Contents/Library/SystemExtensions/` and links `WireGuardKit` to parse configs. |

### Why WireGuardKit is fetched, not a remote package

Upstream `Package.swift` declares `swift-tools-version:5.3` but uses `.macOS(.v12)`, which Xcode 27's SwiftPM rejects (`'v12' is unavailable`). Its `WireGuardKitC.h` also uses `u_int32_t` without including `<sys/types.h>`, which explicit modules reject. The script pins commit `2fec12a` (upstream `master`, Feb 2023) and applies those two one-line fixes. Nothing else changes.

## How it works

- **Exits.** "Add Exit…" imports a standard wg-quick file. The exit is named after the file (`home.conf` becomes `home`). wg-quick shell hooks (`PostUp` and the rest) are dropped. The file is parsed with WireGuardKit's `TunnelConfiguration`, then saved as an `NETunnelProviderManager`, with the normalised wg-quick text in `providerConfiguration["wgQuickConfig"]`. `DNS =` lines are kept, because the Network Extension sets DNS properly.
- **Choice.** The choice is stored as `exit` (a name or `none`) in the app group's `UserDefaults`, and only a menu pick writes it. `Engine.apply` runs on launch and every 20 s. It stops every exit except the chosen one, and starts the chosen one if it is down. If the choice is Off, it never starts anything.
- **Status.** The app writes a small JSON status file on every change and every 20 s:

  ```
  ~/Library/Group Containers/93MG78A4J4.com.seahyc.dragonleap/status.json
  {"active": "home", "detail": "", "exit": "home", "health": "working", "updated_epoch": 1765450000}
  ```

  `health` takes one of these values:
  - `working`: the latest WireGuard handshake is 180 s old or newer. The age comes from the extension's runtime config through `sendProviderMessage`.
  - `connecting`: the tunnel is starting, or it connected less than 30 s ago.
  - `trouble`: the far end has not replied, or the tunnel did not come up.
  - `offline`: there is no network path.

  Off with a network reports `working`.

## Build

```sh
cd ne
scripts/fetch-wireguardkit.sh          # once, or after changing the pinned commit
xcodegen generate
cd ..
xcodebuild -project ne/DragonLeap.xcodeproj -scheme DragonLeap -configuration Debug CODE_SIGNING_ALLOWED=NO build
```

The product is `DerivedData/DragonLeap-*/Build/Products/Debug/DragonLeap.app`, with `Contents/Library/SystemExtensions/com.seahyc.dragonleap.tunnel.systemextension` inside it.

An unsigned build cannot be installed. Do not try to activate it on a Mac whose network you rely on until the steps below are done.

A signed Debug build (team `93MG78A4J4`, Development profiles) needs Xcode signed in to the Apple ID and run from a GUI session, because the login keychain holds the certificate:

```sh
xcodebuild -project ne/DragonLeap.xcodeproj -scheme DragonLeap -configuration Debug \
  -allowProvisioningUpdates -allowProvisioningDeviceRegistration build
```

## Signing and releases

- **Team.** `DEVELOPMENT_TEAM` in `project.yml` (93MG78A4J4). To build under your own team, change it, the bundle IDs (`com.seahyc.dragonleap*`) and the app group (`<TeamID>.com.seahyc.dragonleap`, also in `Shared/Shared.swift` and `NEMachServiceName`), then `xcodegen generate`.
- **Entitlements.** One file per target with `packet-tunnel-provider`, the value Development profiles allow. Xcode's Developer ID export turns it into `packet-tunnel-provider-systemextension`.
- **App group: team-prefixed.** Automatic signing doesn't register `group.` app groups from the command line, and macOS accepts a `<TeamID>.` group without portal registration.
- **Signed builds need the GUI session** (the login keychain holds the certificate).
- **Scripts.** `install-app.sh` builds and installs the app, keeping the running tunnel extension. `release.sh publish [version]` makes a release end to end: archive, notarize, DMG and zip, an EdDSA-signed appcast, tag and GitHub release; installed copies update within six hours.
- **Merging to main is the release.** `auto-release.sh install` (once, on the release Mac) loads a job that every 10 minutes looks for changes on main to `bin/`, `lib/` or `ne/` (not its scripts, tests or README) since the latest release, runs the tests and publishes. It releases `MARKETING_VERSION` when that is ahead of the latest release, else the next patch number. A change to `ne/Tunnel` also needs `CURRENT_PROJECT_VERSION` bumped. The log is `~/Library/Logs/DragonLeap-auto-release.log`; after three failures on one commit it waits for the next. Xcode must stay signed in to the Apple ID (Settings › Apple Accounts); when it is not, the job waits and notifies.
- **Linux** runs from a git checkout, so the app release does not reach it: `deploy/autopull/install.sh` loads a user timer that fast-forwards the checkout every 10 minutes. A built `dragond` and copies under `/opt` are reinstalled with `deploy/dragond/install.sh`.
- **Self-update** (`App/Updater.swift`, Sparkle 2). The app's build number is the commit count on main (`APP_BUILD`, set by the scripts; local builds add `.1`), kept apart from the tunnel's (`CURRENT_PROJECT_VERSION`), so an app release swaps the extension only when the tunnel changed. The tunnel's `CFBundleShortVersionString` is pinned for the same reason. The Sparkle private key is in the release Mac's login keychain (account `dragonleap`); back it up, since installed copies only accept updates signed with it. Installs wait for a quiet tunnel (under 1 KB/s for a minute) and someone at the Mac; after the relaunch the app hands itself back to its login item. `dragonctl` ships in `Contents/Resources/dragonctl` and the app links it onto the PATH (`App/DragonctlLink.swift`).
- **First run.** The app asks for approval in System Settings › General › Login Items & Extensions, and the first exit shows the VPN configuration prompt. System extensions load only from `/Applications`.

## Known gaps

- **Private keys** sit in `providerConfiguration`, which is stored in the system's Network Extension preferences. wireguard-apple keeps them in the keychain (`passwordReference`) instead. Moving them there is the next hardening step.
- **The app's choice overrides System Settings.** If you disconnect the VPN in System Settings, the app restarts the chosen exit within 20 s. Use the panel to turn it off.
- **IPv6 and DNS** always go through the exit; local-direct and route rules are IPv4 only.
- **Domain rules** use the addresses the domain resolved to while the exit was up (remembered for a day); a domain that moves to new addresses is picked up at the next reconnect.
