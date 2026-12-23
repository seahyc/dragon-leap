# Control plane backup and restore

Lose the `dragonplane` host and every device has to be paired again: its database and server keys are
the network. `dragonleap-backup` runs daily on a **different** always-on machine and keeps:

| Archive | Contents | Stored |
|---|---|---|
| `plane-*.tar.gz.age` | `/var/lib/dragonleap/plane` and `/etc/dragonleap` from the plane host | on the backup machine |
| `cp-*.tar.gz.age` | the device control plane's `state.json` (`controlplane/`) | here and on `COPY_SSH` |

Encryption is [age](https://age-encryption.org) to public keys. An existing SSH key pair works, so there
is no new secret to look after. List at least two, on two machines.

## Set up

```sh
sh install.sh
$EDITOR ~/.config/dragonleap/backup.env
cat ~/.ssh/id_ed25519.pub other-machine.pub > ~/.config/dragonleap/backup.recipients
dragonleap-backup run
```

A failed run leaves the unit failed: `systemctl --user status dragonleap-backup`.

## Test the restore

Starts a second plane from the newest archive on loopback ports, so nothing reaches it, and checks that
it has the same devices, addresses and server key as the real one.

```sh
(cd ../../tailnet && make build) && ../../tailnet/scripts/fetch-engine.sh /tmp/engine
dragonleap-backup restore-test --dragonplane ../../tailnet/build/dragonplane \
    --headscale /tmp/engine/headscale --live-url https://plane.example.com
```

The token in `--token-file` needs the `devices:read` scope.

## Restore for real

1. Set up a host as in [deploy/plane](../plane/README.md) and stop `dragonplane`.
2. `age -d -i ~/.ssh/id_ed25519 plane-….tar.gz.age | sudo tar xzf - -C /`
3. `sudo chown -R dragonplane: /var/lib/dragonleap/plane`
4. Point the plane's public name at the new host and start `dragonplane`. Devices reconnect without pairing.
