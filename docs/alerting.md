# Alerting

vmalert evaluates the rules, Alertmanager groups them, and a small forwarder
(`kubernetes/alertmanager-discord.nix`) posts them to Discord. Everything
below builds on that path.

## Channels

Alerts with `severity="critical"` go to the Discord channel meant to notify;
everything else goes to the one meant to be muted and browsed. Each alert
group is one embed that turns green when it resolves. The webhook URLs are
the `discord_alerts_*_webhook_url` secrets.

## Dead-man switch

Every alert above depends on the node being alive. The always-firing
`Watchdog` alert therefore goes to the forwarder's `/hook/heartbeat` every
five minutes, and each delivery pings a [healthchecks.io](https://healthchecks.io)
check (`healthchecks_ping_url` secret; period 10 minutes, grace 10 minutes).
When the node, the network, vmalert, Alertmanager or the forwarder stops, the
pings stop and healthchecks.io notifies Discord through its own integration.

## Hand an alert to an agent

A firing embed ends with a **Hand to agent** link. It opens a page on the
node, reachable only over the tailnet (`modules/nixos/alert-handoff.nix`,
`scripts/alert-handoff.py`). The button there starts a thread on the node's
T3 Code server, in the project `homelab alerts` (a clone of this repository at
`~/homelab`), briefed with the alert, its labels and the last log lines of
the pod it names. The agent is told to diagnose and propose, not to change
anything. Pressing again within 30 minutes reuses the thread.

## Rules for silent failures

`kubernetes/stuck-alerts.nix` covers work that stopped while its pod still
looks healthy:

- `LonghornBackupOverdue`: no nightly backup run has succeeded for 36 hours.
- `BackupRestoreTestOverdue`: no restore test has passed for 40 days.
- `ImmichQueueStuck`: an Immich job queue has not been idle for 12 hours.
- `AppSilent`: a namespace that normally logs steadily has logged nothing
  for its window. This one is LogsQL, evaluated against VictoriaLogs; add a
  namespace or widen a window in `silenceWindows`.

`kubernetes/disk-health.nix` watches the node's only drive through
`smartctl_exporter` on the host: `DiskHealthFailing` and `DiskMediaErrors`
are critical, `DiskSpareLow`, `DiskWearHigh` and `DiskHealthUnknown` warn.

`HostUpgrade*` and `HostRebootPending` cover the nightly NixOS deploy; see
[auto-upgrade.md](auto-upgrade.md).

## Backup restore test

`kubernetes/backup-restore-test.nix` runs at 04:00 UTC on the 1st of each
month. For each target it restores the newest Longhorn backup from S3 into a
scratch volume, mounts it in a checker pod and verifies the expected files.
The live volumes are never touched and the scratch volumes are deleted
afterwards. A failure fails the Job, which raises `KubeJobFailed`.

```sh
kubectl -n longhorn-system create job --from=cronjob/backup-restore-test restore-test-manual
kubectl -n longhorn-system logs -f job/restore-test-manual
```

The Immich library target downloads the whole library, so a run takes a
while and needs that much free space on the node.

## Weekly digest

`kubernetes/weekly-digest.nix` posts one embed to the quiet channel on Sunday
at 18:00: the alerts of the week, disk growth, backup ages, drive health,
restarts and pending Renovate updates, with anything that deserves a look
listed first. Post one now with:

```sh
kubectl -n victoria-metrics create job --from=cronjob/weekly-digest digest-manual
```
