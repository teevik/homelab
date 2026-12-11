{ lib, ... }:
let
  rule = alert: for: expr: annotations: {
    inherit
      alert
      expr
      annotations
      ;
    "for" = for;
    # Match the CRD default so admission does not create Argo drift.
    record = "";
    labels.severity = "warning";
  };

  # Namespaces whose pods log steadily, with how long they may stay silent.
  # Every one of them logged in each six-hour window of a normal week
  # (December 2026); cloudflare-tunnel and glance log too rarely to judge.
  silenceWindows = {
    amp = "6h";
    argocd = "6h";
    immich = "6h";
    kodekamp = "6h";
    kube-system = "6h";
    longhorn-system = "6h";
    reclip = "6h";
    registry = "6h";
    tailscale = "6h";
    # A handful of lines per six hours when no stream is being watched.
    twitchdropsminer = "24h";
    victoria-metrics = "6h";
  };
in
{
  # Alerts for work that has quietly stopped while every pod still looks
  # healthy: the failure the usual "pod is down" rules cannot see.
  applications.victoria-metrics.yamls = [
    (builtins.toJSON {
      apiVersion = "operator.victoriametrics.com/v1beta1";
      kind = "VMRule";
      metadata = {
        name = "stuck-work";
        namespace = "victoria-metrics";
      };
      spec.groups = [
        {
          name = "stuck-work";
          rules = [
            (rule "LonghornBackupOverdue" "30m"
              ''time() - kube_cronjob_status_last_successful_time{namespace="longhorn-system", cronjob="daily-backup"} > 36 * 3600''
              {
                summary = "No Longhorn backup run has succeeded for {{ $value | humanizeDuration }}";
                description = "The daily-backup job copies the opted-in volumes to S3 at 02:00 UTC. Look at its last Job in longhorn-system and at the Backup page of the Longhorn UI.";
              }
            )
            # kubernetes/backup-restore-test.nix
            (rule "BackupRestoreTestOverdue" "1h"
              ''time() - kube_cronjob_status_last_successful_time{namespace="longhorn-system", cronjob="backup-restore-test"} > 40 * 86400''
              {
                summary = "No backup has been restored successfully for {{ $value | humanizeDuration }}";
                description = "The monthly backup-restore-test job restores the newest backups into scratch volumes. Read the log of its last Job in longhorn-system; until it passes, the backups are unproven.";
              }
            )
            # Immich reports one gauge per job queue. A queue that never
            # empties in twelve hours is working on a job that cannot finish.
            (rule "ImmichQueueStuck" "30m"
              ''label_replace(min_over_time({__name__=~"immich_queues_.+_active"}[12h]) keep_metric_names, "queue", "$1", "__name__", "immich_queues_(.+)_active") > 0''
              {
                summary = "Immich's {{ $labels.queue }} queue has been busy for 12 hours without a pause";
                description = "A job is probably hung. Open Administration > Jobs in Immich; restarting the immich-server pod clears a stuck worker.";
              }
            )
          ];
        }
        {
          # LogsQL, evaluated against VictoriaLogs.
          name = "silent-apps";
          type = "vlogs";
          interval = "15m";
          rules = lib.mapAttrsToList (
            namespace: window:
            rule "AppSilent" "30m"
              ''_time:${window} {kubernetes.pod_namespace="${namespace}"} | stats count() as logs | filter logs:=0''
              {
                summary = "Nothing in ${namespace} has logged for ${window}";
                description = "Its pods normally log steadily, so they may be running but stuck. Check what they are doing; if the app is only quiet, widen its window in kubernetes/stuck-alerts.nix.";
              }
            // {
              labels = {
                severity = "warning";
                inherit namespace;
              };
            }
          ) silenceWindows;
        }
      ];
    })
  ];
}
