{ ... }:
let
  forwarder = builtins.readFile ./alertmanager-discord/forwarder.py;
in
{
  # Sits between Alertmanager and Discord so each alert group is one embed
  # that turns green when it resolves, instead of a "firing" message and a
  # separate "resolved" one. See the docstring in forwarder.py for the rules.
  applications.victoria-metrics.resources = {
    configMaps.alertmanager-discord.data."forwarder.py" = forwarder;

    # Which Discord message belongs to which firing alert group. Losing it
    # only costs an extra message when those alerts resolve, so no backups.
    persistentVolumeClaims.alertmanager-discord-state.spec = {
      storageClassName = "longhorn";
      accessModes = [ "ReadWriteOnce" ];
      resources.requests.storage = "1Gi";
    };

    deployments.alertmanager-discord.spec = {
      replicas = 1;
      strategy.type = "Recreate"; # RWO PVC
      selector.matchLabels.app = "alertmanager-discord";
      template = {
        metadata = {
          labels.app = "alertmanager-discord";
          # The script is only read at startup
          annotations."checksum/forwarder" = builtins.hashString "sha256" forwarder;
        };
        spec = {
          automountServiceAccountToken = false;
          securityContext = {
            runAsNonRoot = true;
            runAsUser = 1000;
            runAsGroup = 1000;
            fsGroup = 1000;
          };
          containers.forwarder = {
            # Standard library only, so the stock image runs the script as is.
            # renovate: datasource=docker depName=docker.io/library/python
            image = "docker.io/library/python:3.14.11-alpine@sha256:7007885d2bc011d23525c64a6215967566b740c187a0a4e40acbee8d988ad624";
            command = [
              "python"
              "/app/forwarder.py"
            ];
            ports.http.containerPort = 8000;
            # Tailnet-only page on the node that starts an agent on an alert
            # (modules/nixos/alert-handoff.nix).
            env.HANDOFF_URL.value = "http://homelab.tail84b6c.ts.net:3780/alert";
            volumeMounts = {
              "/app" = {
                name = "app";
                readOnly = true;
              };
              # Webhook URLs from the sops-provisioned secret
              # (modules/nixos/kubernetes.nix); one file per channel.
              "/secrets" = {
                name = "webhooks";
                readOnly = true;
              };
              "/state".name = "state";
            };
            readinessProbe.httpGet = {
              path = "/healthz";
              port = "http";
            };
            livenessProbe.httpGet = {
              path = "/healthz";
              port = "http";
            };
            securityContext = {
              allowPrivilegeEscalation = false;
              capabilities.drop = [ "ALL" ];
              readOnlyRootFilesystem = true;
              seccompProfile.type = "RuntimeDefault";
            };
            resources = {
              requests = {
                cpu = "10m";
                memory = "32Mi";
              };
              limits.memory = "128Mi";
            };
          };
          volumes = {
            app.configMap.name = "alertmanager-discord";
            webhooks.secret.secretName = "alertmanager-discord";
            state.persistentVolumeClaim.claimName = "alertmanager-discord-state";
          };
        };
      };
    };

    services.alertmanager-discord.spec = {
      selector.app = "alertmanager-discord";
      ports.http = {
        port = 8000;
        targetPort = 8000;
      };
    };
  };
}
