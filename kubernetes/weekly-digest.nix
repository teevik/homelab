{ ... }:
let
  script = builtins.readFile ./weekly-digest/digest.py;
  serviceAccount = {
    kind = "ServiceAccount";
    name = "weekly-digest";
    namespace = "victoria-metrics";
  };
in
{
  # One message a week in the quiet Discord channel with the slow trends that
  # never raise an alert until they are urgent; see digest.py.
  applications.victoria-metrics.resources = {
    configMaps.weekly-digest.data."digest.py" = script;

    serviceAccounts.weekly-digest = { };

    cronJobs.weekly-digest.spec = {
      schedule = "0 18 * * 0";
      timeZone = "Europe/Oslo";
      concurrencyPolicy = "Forbid";
      successfulJobsHistoryLimit = 1;
      failedJobsHistoryLimit = 1;
      jobTemplate.spec = {
        backoffLimit = 2;
        # A failed Job keeps KubeJobFailed firing; let it expire.
        ttlSecondsAfterFinished = 3 * 86400;
        template = {
          metadata.annotations."checksum/script" = builtins.hashString "sha256" script;
          spec = {
            serviceAccountName = "weekly-digest";
            restartPolicy = "Never";
            securityContext = {
              runAsNonRoot = true;
              runAsUser = 1000;
              runAsGroup = 1000;
            };
            containers.digest = {
              # Standard library only, like the alert forwarder.
              # renovate: datasource=docker depName=docker.io/library/python
              image = "docker.io/library/python:3.14.11-alpine@sha256:7007885d2bc011d23525c64a6215967566b740c187a0a4e40acbee8d988ad624";
              command = [
                "python"
                "/app/digest.py"
              ];
              # Open pull requests and the last Renovate run come from
              # GitHub's public API; the repository is public.
              env.GITHUB_REPO.value = "teevik/homelab";
              volumeMounts = {
                "/app" = {
                  name = "app";
                  readOnly = true;
                };
                "/secrets" = {
                  name = "webhook";
                  readOnly = true;
                };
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
              app.configMap.name = "weekly-digest";
              # Only the quiet channel's webhook URL
              # (modules/nixos/kubernetes.nix).
              webhook.secret = {
                secretName = "alertmanager-discord";
                items = [
                  {
                    key = "low";
                    path = "low";
                  }
                ];
              };
            };
          };
        };
      };
    };
  };

  # The digest reads each volume's last backup time from Longhorn.
  applications.longhorn.resources = {
    roles.weekly-digest.rules = [
      {
        apiGroups = [ "longhorn.io" ];
        resources = [ "volumes" ];
        verbs = [
          "get"
          "list"
        ];
      }
    ];
    roleBindings.weekly-digest = {
      roleRef = {
        apiGroup = "rbac.authorization.k8s.io";
        kind = "Role";
        name = "weekly-digest";
      };
      subjects = [ serviceAccount ];
    };
  };
}
