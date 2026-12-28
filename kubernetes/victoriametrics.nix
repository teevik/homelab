{ charts, ... }:
let
  # Alerts go through the forwarder in kubernetes/alertmanager-discord.nix,
  # which holds the Discord webhook URLs and keeps one embed per alert group.
  discordReceiver = name: {
    name = "discord-${name}";
    webhook_configs = [
      {
        url = "http://alertmanager-discord:8000/hook/${name}";
        send_resolved = true;
      }
    ];
  };
in
{
  applications.victoria-metrics = {
    namespace = "victoria-metrics";
    createNamespace = true;

    # Server-side apply avoids the 262144 byte annotation limit,
    # allowing large resources like the node-exporter-full dashboard.
    syncPolicy.syncOptions.serverSideApply = true;

    helm.releases.vm = {
      chart = charts.victoriametrics.victoria-metrics-k8s-stack;

      values = {
        # Pin VictoriaMetrics image version
        # renovate: datasource=docker depName=victoriametrics/victoria-metrics
        vmsingle.spec.image.tag = "v1.157.0@sha256:322a7a92fdcc269280e9c38af94c83bc76827a31b792acbc60e44394e7f29c20";
        # renovate: datasource=docker depName=victoriametrics/vmagent
        vmagent.spec.image.tag = "v1.157.0@sha256:cd0b125ac86821cbd6a020fc048908b2fc138d2ac121485c621a40ee63c93070";
        # renovate: datasource=docker depName=victoriametrics/vmalert
        vmalert.spec.image.tag = "v1.157.0@sha256:c550cfc345a1f3e130a3c78b3f5a910122448c66b3008d9a29eaa0559e9a23dd";

        # k3s bundles controller-manager, scheduler, and etcd into the main
        # k3s process — there are no separate pods to scrape, so disable these
        # to avoid KubeControllerManagerDown, KubeSchedulerDown,
        # ScrapePoolHasNoTargets, and RecordingRulesNoData alerts.
        kubeControllerManager.enabled = false;
        kubeScheduler.enabled = false;
        kubeEtcd.enabled = false;

        # The sync job manages rules independently of scrape components.
        # Keep rules for absent k3s control-plane targets disabled as well.
        defaultRules.groups = {
          "kube-scheduler.rules".enabled = false;
          "kubernetes-system-controller-manager".enabled = false;
          "kubernetes-system-scheduler".enabled = false;
        };

        # RecordingRulesNoData flags any recording rule with no output for 30m.
        # count:up0 (count of *down* targets) and the bare/Node/Job-owned
        # pod_owner rules are legitimately empty on a healthy single-node
        # cluster, so the alert is a permanent false positive here.
        defaultRules.rules.RecordingRulesNoData.enabled = false;

        # Expose the Longhorn backup opt-in label on PVCs so dashboards can
        # judge "not backed up" only for volumes that are meant to be.
        "kube-state-metrics".metricLabelsAllowlist = [
          "persistentvolumeclaims=[recurring-job-group.longhorn.io/backup]"
        ];

        # The ASUS WMI hwmon driver exposes duplicate pwm_enable metrics. Keep
        # the chart's filesystem exclusions when overriding its extraArgs list.
        "prometheus-node-exporter".extraArgs = [
          "--collector.filesystem.mount-points-exclude=^/(dev|proc|sys|var/lib/docker/.+|var/lib/kubelet/.+)($|/)"
          "--collector.filesystem.fs-types-exclude=^(autofs|binfmt_misc|bpf|cgroup2?|configfs|debugfs|devpts|devtmpfs|fusectl|hugetlbfs|iso9660|mqueue|nsfs|overlay|proc|procfs|pstore|rpc_pipefs|securityfs|selinuxfs|squashfs|erofs|sysfs|tracefs)$"
          "--collector.hwmon.chip-exclude=^platform_asus_nb_wmi$"
          "--collector.textfile.directory=/host/root/var/lib/homelab-display-metrics"
        ];

        # Give vmagent enough CPU headroom to avoid CPUThrottlingHigh alerts
        vmagent.spec.resources = {
          requests = {
            cpu = "100m";
            memory = "200Mi";
          };
          limits = {
            cpu = "500m";
            memory = "500Mi";
          };
        };

        # Single-node VMSingle with Longhorn storage. Data is dropped a whole
        # month at a time, so up to four monthly partitions exist at once; at
        # ~5.5Gi a month (late 2026) that outgrew the previous 20Gi volume.
        vmsingle.spec = {
          retentionPeriod = "3";
          storage = {
            storageClassName = "longhorn";
            accessModes = [ "ReadWriteOnce" ];
            resources.requests.storage = "40Gi";
          };
        };

        # --- VictoriaLogs ---
        # vlsingle stores logs; vlagent runs as a DaemonSet (k8sCollector mode,
        # the chart default) tailing /var/log/pods and pushing to vlsingle. The
        # chart adds the Grafana datasource, dashboards, and alert rules itself.
        # Tag only, no digest: the chart copies this value verbatim into the
        # app.kubernetes.io/version label and a digest breaks the 63-char limit
        # (renovate.json5 disables pinDigests for this image accordingly).
        # renovate: datasource=docker depName=victoriametrics/victoria-logs
        vlsingle.spec.image.tag = "v1.55.0";
        # renovate: datasource=docker depName=victoriametrics/victoria-logs
        vlagent.spec.image.tag = "v1.55.0";

        vlsingle.enabled = true;
        vlsingle.spec = {
          retentionPeriod = "30d";
          # Hard cap below the PVC size so retention can never fill the volume
          extraArgs."retention.maxDiskSpaceUsageBytes" = "8GiB";
          storage = {
            storageClassName = "longhorn";
            accessModes = [ "ReadWriteOnce" ];
            resources.requests.storage = "10Gi";
          };
          # VictoriaLogs sizes its caches to 60% of the cgroup limit and idles
          # near 800Mi; 1Gi OOM-killed it during vlagent's initial backfill.
          resources = {
            requests = {
              cpu = "100m";
              memory = "512Mi";
            };
            limits.memory = "2Gi";
          };
        };

        # With logs enabled the chart puts an internal vmauth in front of vmalert
        # so LogsQL rules reach vlsingle and PromQL rules reach vmsingle.
        # renovate: datasource=docker depName=victoriametrics/vmauth
        internal.vmauth.spec.image.tag =
          "v1.157.0@sha256:f2691155bd12c39153ec26439e5d1b145f3bedc326d6b4c72965b06220f1c092";

        vlagent.enabled = true;
        vlagent.spec.resources = {
          requests = {
            cpu = "50m";
            memory = "128Mi";
          };
          # Headroom for buffered backlog while vlsingle is restarting
          limits.memory = "1Gi";
        };

        # Disable admission webhook to avoid TLS certs being regenerated on every build
        # (Helm's `lookup` function doesn't work with offline rendering)
        victoria-metrics-operator.admissionWebhooks.enabled = false;

        # The k8s-stack parent chart turns on the operator's pre-delete cleanup
        # hook (a Job that runs `kubectl delete <every VM kind> --all`). Helm's
        # pre-delete phase has no Argo CD equivalent, so Argo neither runs nor
        # prunes it — but the Job still lands in manifests/ and fires if the
        # tree is ever applied by hand (2026-08-30: wiped every VM CR, including
        # the VictoriaLogs volume). Nothing here is ever helm-uninstalled.
        victoria-metrics-operator.crds.cleanup.enabled = false;

        # Required for the victoriametrics-{metrics,logs}-datasource types in Grafana
        grafana.plugins = [
          "victoriametrics-metrics-datasource"
          "victoriametrics-logs-datasource"
        ];

        # Pin the Grafana image like the VM images above; the chart's appVersion
        # is otherwise unpinned and invisible to Renovate.
        # renovate: datasource=docker depName=docker.io/grafana/grafana
        grafana.image.tag = "13.3.2@sha256:81556409ba48b2b922e0adb69a2511337d8ba7578f11962eefa6149a2d815101";

        grafana.resources = {
          requests = {
            cpu = "50m";
            memory = "256Mi";
          };
          limits.memory = "1Gi";
        };
        grafana.sidecar.resources = {
          requests = {
            cpu = "10m";
            memory = "64Mi";
          };
          limits.memory = "256Mi";
        };

        # The datasource sidecar writes its file after Grafana has already
        # started, so provisioning relied on a reload POST that fails whenever
        # the admin password in SQLite drifts from the secret. Run the sidecar
        # once as an init container so datasources are present at boot.
        grafana.sidecar.datasources.initDatasources = true;
        # The init container inherits watchMethod; WATCH never exits and wedges
        # the pod in Init. LIST syncs once and exits (datasources only change
        # with the chart, which rolls the pod anyway).
        grafana.sidecar.datasources.watchMethod = "LIST";

        # Dashboards whose ConfigMap carries a `grafana_folder` annotation land
        # in that folder; unannotated ones (the home dashboard) stay at the root.
        grafana.sidecar.dashboards.folderAnnotation = "grafana_folder";
        # Per-service dashboards live in their own namespaces (longhorn, argocd);
        # the sidecar defaults to its own namespace only.
        grafana.sidecar.dashboards.searchNamespace = "ALL";
        grafana.sidecar.dashboards.provider.foldersFromFilesStructure = true;
        defaultDashboards.annotations.grafana_folder = "Cluster";

        # Skip chart dashboards that can't show anything on a single Linux k3s node.
        defaultDashboards.dashboards = {
          k8s-resources-multicluster.enabled = false;
          k8s-resources-windows-cluster.enabled = false;
          k8s-resources-windows-namespace.enabled = false;
          k8s-resources-windows-pod.enabled = false;
          k8s-windows-cluster-rsrc-use.enabled = false;
          k8s-windows-node-rsrc-use.enabled = false;
          nodes-aix.enabled = false;
          nodes-darwin.enabled = false;
          prometheus.enabled = false;
          prometheus-remote-write.enabled = false;
        };

        # Let Grafana-managed alert rules (if any are ever created) flow through
        # the same Alertmanager -> Discord path instead of Grafana's built-in one.
        defaultDatasources.alertmanager.datasources = [
          {
            name = "Alertmanager";
            access = "proxy";
            uid = "Alertmanager";
            jsonData = {
              implementation = "prometheus";
              handleGrafanaManagedAlerts = true;
            };
          }
        ];

        grafana."grafana.ini" = {
          dashboards.default_home_dashboard_path = "/var/lib/grafana/dashboards/default/homelab-overview.json";
          # Tailnet address; used for share links and alert links.
          server.root_url = "http://grafana.tail84b6c.ts.net";
          # No phoning home from the homelab.
          analytics = {
            reporting_enabled = false;
            check_for_updates = false;
            check_for_plugin_updates = false;
            feedback_links_enabled = false;
          };
          news.news_feed_enabled = false;
        };

        # Persist Grafana's SQLite database so sessions and settings survive pod restarts
        grafana.persistence = {
          enabled = true;
          storageClassName = "longhorn";
          size = "2Gi";
        };

        # Admin credentials come from the sops-provisioned grafana-admin secret
        # (modules/nixos/kubernetes.nix) instead of a value in git.
        grafana.admin = {
          existingSecret = "grafana-admin";
          userKey = "admin-user";
          passwordKey = "admin-password";
        };

        # Route alerts to two Discord channels instead of the chart's default
        # blackhole receiver: critical alerts to one meant to notify, the rest
        # to one meant to be muted and browsed. Two always-firing alerts never
        # reach a channel:
        #   - Watchdog is the dead-man switch. Every few minutes it goes to
        #     the forwarder, which pings healthchecks.io; when the node, the
        #     network or any part of the alert path dies the pings stop and
        #     healthchecks.io notifies Discord from outside.
        #   - InfoInhibitor: kube-prometheus's info-severity inhibitor.
        alertmanager.config = {
          route = {
            receiver = "discord-low";
            # One group per alert name, so a failing notification only
            # retries its own group instead of every active alert.
            group_by = [ "alertname" ];
            # Remind once a day about an alert that is still firing.
            repeat_interval = "24h";
            routes = [
              {
                matchers = [ ''alertname="Watchdog"'' ];
                receiver = "heartbeat";
                group_wait = "0s";
                group_interval = "1m";
                # The healthchecks.io check expects a ping every 10 minutes.
                repeat_interval = "5m";
              }
              {
                matchers = [ ''alertname="InfoInhibitor"'' ];
                receiver = "blackhole";
              }
              {
                matchers = [ ''severity="critical"'' ];
                receiver = "discord-critical";
              }
            ];
          };
          receivers = [
            (discordReceiver "critical")
            (discordReceiver "low")
            {
              name = "heartbeat";
              webhook_configs = [
                {
                  url = "http://alertmanager-discord:8000/hook/heartbeat";
                  send_resolved = false;
                }
              ];
            }
            { name = "blackhole"; }
          ];
        };
      };
    };

    yamls = [
      (builtins.toJSON {
        apiVersion = "operator.victoriametrics.com/v1beta1";
        kind = "VMRule";
        metadata = {
          name = "homelab-display-policy";
          namespace = "victoria-metrics";
        };
        spec.groups = [
          {
            name = "homelab-display-policy";
            rules = [
              {
                alert = "HomelabDisplayControlFailed";
                # Match the CRD default so admission does not create Argo drift.
                record = "";
                expr = "homelab_display_policy_failure == 1";
                for = "1m";
                labels.severity = "warning";
                annotations.summary = "Laptop display policy could not apply device controls";
                annotations.description = "Inspect homelab-display-policy.service and /run/homelab-display-policy/status.json over SSH; do not wake the panel to report this fault.";
              }
              {
                alert = "HomelabDisplayControllerUnavailable";
                record = "";
                expr = "time() - homelab_display_policy_reconciled_seconds > 30 or absent(homelab_display_policy_reconciled_seconds)";
                for = "1m";
                labels.severity = "warning";
                annotations.summary = "Laptop display controller stopped reconciling";
              }
            ];
          }
        ];
      })
      # Written by t3code-provider-auth.service (modules/nixos/t3code.nix).
      (builtins.toJSON {
        apiVersion = "operator.victoriametrics.com/v1beta1";
        kind = "VMRule";
        metadata = {
          name = "t3code-provider-auth";
          namespace = "victoria-metrics";
        };
        spec.groups = [
          {
            name = "t3code-provider-auth";
            rules = [
              {
                alert = "T3CodeProviderLoggedOut";
                record = "";
                expr = "t3code_provider_authenticated == 0";
                for = "10m";
                labels.severity = "warning";
                annotations.summary = "T3 Code on homelab: {{ $labels.provider }} is logged out";
                annotations.description = "Log in over SSH (`claude auth login` or `codex login`), then use Refresh provider status in T3's Settings > Providers for homelab.";
              }
              {
                alert = "T3CodeProviderLoginExpiring";
                record = "";
                expr = "t3code_provider_login_expires_seconds - time() < 3 * 86400";
                for = "10m";
                labels.severity = "warning";
                annotations.summary = "T3 Code on homelab: {{ $labels.provider }} login expires in {{ $value | humanizeDuration }}";
                annotations.description = "Log in again over SSH before it lapses (`claude auth login`).";
              }
              {
                alert = "T3CodeProviderCheckStale";
                record = "";
                expr = "time() - t3code_provider_auth_checked_seconds > 1800 or absent(t3code_provider_auth_checked_seconds)";
                for = "10m";
                labels.severity = "warning";
                annotations.summary = "T3 Code login check stopped reporting";
                annotations.description = "Inspect t3code-provider-auth.service on homelab.";
              }
            ];
          }
        ];
      })
      # Written by modules/nixos/auto-upgrade.nix; see docs/auto-upgrade.md.
      (builtins.toJSON {
        apiVersion = "operator.victoriametrics.com/v1beta1";
        kind = "VMRule";
        metadata = {
          name = "host-upgrade";
          namespace = "victoria-metrics";
        };
        spec.groups = [
          {
            name = "host-upgrade";
            rules = [
              {
                alert = "HostUpgradeFailed";
                record = "";
                expr = "homelab_auto_upgrade_success == 0";
                for = "5m";
                labels.severity = "warning";
                annotations.summary = "The nightly NixOS upgrade of homelab failed";
                annotations.description = "Read `journalctl -u nixos-upgrade` on homelab.";
              }
              {
                alert = "HostUpgradeStale";
                record = "";
                expr = "time() - homelab_auto_upgrade_finished_seconds > 1.5 * 86400 or absent(homelab_auto_upgrade_finished_seconds)";
                for = "1d";
                labels.severity = "warning";
                annotations.summary = "homelab has stopped upgrading itself";
                annotations.description = "Inspect nixos-upgrade.timer and nixos-upgrade.service on homelab.";
              }
              {
                alert = "HostRebootPending";
                record = "";
                expr = "min_over_time(homelab_reboot_required[7d]) == 1";
                for = "1h";
                labels.severity = "warning";
                annotations.summary = "homelab has waited a week for a reboot into its new kernel";
                annotations.description = "Run `just reboot` when an outage is fine.";
              }
            ];
          }
        ];
      })
    ];

    # Custom homelab overview dashboard
    resources.configMaps.homelab-overview = {
      metadata.labels.grafana_dashboard = "1";
      data."homelab-overview.json" = builtins.readFile ./dashboards/homelab-overview.json;
    };

    # Tailscale LoadBalancer to expose Grafana
    resources.services.grafana-tailscale = {
      metadata.annotations = {
        "tailscale.com/proxy-group" = "ingress";
        "tailscale.com/hostname" = "grafana";
      };
      spec = {
        type = "LoadBalancer";
        loadBalancerClass = "tailscale";
        selector = {
          "app.kubernetes.io/name" = "grafana";
          "app.kubernetes.io/instance" = "vm";
        };
        ports.http = {
          port = 80;
          targetPort = 3000;
        };
      };
    };
  };
}
