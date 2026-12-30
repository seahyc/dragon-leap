# Network check

`dragonleap-check` answers "is my network fine?" in a few lines (`--json` for agents) with a truthful exit
code: 0 fine, 1 broken, 2 degraded. Run by a timer every ten minutes, it also repairs and reports.

Run it on **two** machines, so that either one going down is noticed. Give each machine the checks only it
should report, and let one show the other's results through `[peer]` (it fails when that watcher stops). A
top-level `heartbeat` command, run after each timed run, lets the other side check this one the same way.

## What a check is

| Key | Meaning |
|---|---|
| `type` | `command` (default: `run`, exit 0 fine, 75 not applicable), `node` (`device` online at the coordinator), `http` (`url`, optional `status`; otherwise anything below 500), `backup` (age, decryption and the last scheduled run of [deploy/backup](../backup/README.md)) |
| `severity` | `warn` for a spare path: shown, never messaged |
| `when_online` | skip unless that device is online |
| `unless` | a command; skip when it succeeds (someone else reports this) |
| `needs` | names of checks this one depends on; if one fails, this one is not reported separately |
| `covered_by` | a row (for example `server/coordinator`) that, when failing, makes this one stay quiet |
| `repair` | restarts your own service; tried on the second and third failing run, then never again for that incident |
| `notify_after` | failing runs before a message (3, or 4 with `repair`) |

One message covers everything that became due in the same run. Nothing is sent on recovery. A check must be
fine three runs in a row before the same fault can be reported again.

## Install

```sh
$EDITOR ~/.config/dragonleap/check.toml     # start from check.example.toml
dragonleap-check --timer --dry-run          # after install.sh: what would it do now?
sh install.sh
```

## One-minute machine uptime (`dragonleap-uptime`)

Runs on the coordinator host, which is outside the home. It messages once when `home-pi`, `hpelite` or
`thinkpad` has been offline for 5 minutes and once when it is back, through `check.toml`'s `notify`.
`dragonleap-check` on a second machine is what notices the coordinator host itself going down.

```sh
install -m 0755 dragonleap-uptime ~/.local/bin/
install -m 0644 -t ~/.config/systemd/user dragonleap-uptime.service dragonleap-uptime.timer
systemctl --user daemon-reload && systemctl --user enable --now dragonleap-uptime.timer
dragonleap-uptime quiet thinkpad 2026-12-31T09:55+08:00 2026-12-31T10:20+08:00   # planned restart
```
