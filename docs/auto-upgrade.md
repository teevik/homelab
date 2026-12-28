# Automatic host deploys

`modules/nixos/auto-upgrade.nix` runs `nixos-upgrade.service` at 03:00 UTC. It
switches the host to `github:teevik/homelab` as merged on `main`, using the
committed `flake.lock`; the host never updates inputs itself.

- **Merging to `main` deploys to the host** as root the following night, as
  Argo CD already does for the cluster.
- A deploy from an unmerged branch lasts until the next run. To keep it, merge
  it or pause the timer: `sudo systemctl stop nixos-upgrade.timer` (until the
  next boot or deploy).
- A run that changes T3 Code restarts it, which ends running agent sessions.
- It never reboots. A new kernel waits for `just reboot`.

`just deploy` still deploys at once. To run the nightly job now:

```sh
ssh homelab sudo systemctl start nixos-upgrade.service
ssh homelab journalctl -u nixos-upgrade -n 100
```

## Alerts

- `HostUpgradeFailed`: the last run failed. A build failure leaves the host on
  the old configuration; an activation failure can leave it half switched.
- `HostUpgradeStale`: no run has finished for over a day and a half.
- `HostRebootPending`: a deployed kernel has waited a week for a reboot.

## Rolling back

Nothing rolls back by itself. Switch to the previous generation, then revert
the commit on `main` before the next night, or it is deployed again:

```sh
ssh homelab sudo nixos-rebuild switch --rollback
```

If the host is unreachable, pick an older entry in the boot menu; it keeps the
last eight generations.
