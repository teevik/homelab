{ ... }:
let
  script = builtins.readFile ./backup-restore-test/restore-test.sh;

  # kubectl, jq and bash for the job; the checker pod only needs its shell.
  # renovate: datasource=docker depName=docker.io/alpine/k8s
  image = "docker.io/alpine/k8s:1.37.3@sha256:13dc944ef9f90986517337e9145e0f25457a825ff2b5c285e06252542326e5aa";

  # The data that cannot be recreated. Each backup must contain `paths`
  # (relative to the volume root) and at least `minFiles` files.
  targets = [
    {
      namespace = "immich";
      claim = "immich-postgresql-data";
      paths = [
        "pgdata/PG_VERSION"
        "pgdata/base"
        "pgdata/global/pg_control"
      ];
      minFiles = 500;
    }
    {
      namespace = "immich";
      claim = "immich-library";
      paths = [
        "upload"
        "thumbs"
      ];
      minFiles = 1000;
    }
  ];
in
{
  # A backup that has never been restored is a hope, not a backup. Once a
  # month this restores the newest S3 backups into scratch volumes and checks
  # their contents; see restore-test.sh. BackupRestoreTestOverdue
  # (kubernetes/stuck-alerts.nix) fires when no run has passed for 40 days.
  #
  # Run it by hand with:
  #   kubectl -n longhorn-system create job --from=cronjob/backup-restore-test restore-test-manual
  applications.longhorn.resources = {
    configMaps.backup-restore-test.data = {
      "restore-test.sh" = script;
      "targets.json" = builtins.toJSON targets;
    };

    serviceAccounts.backup-restore-test = { };

    roles.backup-restore-test.rules = [
      {
        apiGroups = [ "longhorn.io" ];
        resources = [ "volumes" ];
        verbs = [
          "get"
          "list"
          # `kubectl delete --wait` watches the object go away
          "watch"
          "create"
          "patch"
          "delete"
        ];
      }
      {
        apiGroups = [ "longhorn.io" ];
        resources = [ "backups" ];
        verbs = [
          "get"
          "list"
        ];
      }
      {
        apiGroups = [ "" ];
        resources = [
          "persistentvolumeclaims"
          "pods"
        ];
        verbs = [
          "get"
          "list"
          "watch"
          "create"
          "patch"
          "delete"
        ];
      }
      {
        apiGroups = [ "" ];
        resources = [ "pods/log" ];
        verbs = [ "get" ];
      }
    ];
    roleBindings.backup-restore-test = {
      roleRef = {
        apiGroup = "rbac.authorization.k8s.io";
        kind = "Role";
        name = "backup-restore-test";
      };
      subjects = [
        {
          kind = "ServiceAccount";
          name = "backup-restore-test";
          namespace = "longhorn-system";
        }
      ];
    };

    # PersistentVolumes are cluster-scoped.
    clusterRoles.backup-restore-test.rules = [
      {
        apiGroups = [ "" ];
        resources = [ "persistentvolumes" ];
        verbs = [
          "get"
          "list"
          "watch"
          "create"
          "patch"
          "delete"
        ];
      }
    ];
    clusterRoleBindings.backup-restore-test = {
      roleRef = {
        apiGroup = "rbac.authorization.k8s.io";
        kind = "ClusterRole";
        name = "backup-restore-test";
      };
      subjects = [
        {
          kind = "ServiceAccount";
          name = "backup-restore-test";
          namespace = "longhorn-system";
        }
      ];
    };

    cronJobs.backup-restore-test.spec = {
      # 04:00 UTC on the 1st, two hours after the nightly backup starts.
      schedule = "0 4 1 * *";
      concurrencyPolicy = "Forbid";
      successfulJobsHistoryLimit = 1;
      failedJobsHistoryLimit = 1;
      jobTemplate.spec = {
        backoffLimit = 0;
        activeDeadlineSeconds = 6 * 3600;
        # A failed Job keeps KubeJobFailed firing; let it expire after a week.
        ttlSecondsAfterFinished = 7 * 86400;
        template = {
          metadata.annotations."checksum/script" = builtins.hashString "sha256" script;
          spec = {
            serviceAccountName = "backup-restore-test";
            restartPolicy = "Never";
            securityContext = {
              runAsNonRoot = true;
              runAsUser = 65534;
              runAsGroup = 65534;
            };
            containers.restore-test = {
              inherit image;
              command = [
                "bash"
                "/app/restore-test.sh"
              ];
              env = {
                TARGETS_FILE.value = "/app/targets.json";
                CHECK_IMAGE.value = image;
                # kubectl keeps its discovery cache here
                HOME.value = "/tmp";
              };
              volumeMounts = {
                "/app" = {
                  name = "app";
                  readOnly = true;
                };
                "/tmp".name = "tmp";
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
                  memory = "64Mi";
                };
                limits.memory = "256Mi";
              };
            };
            volumes = {
              app.configMap.name = "backup-restore-test";
              tmp.emptyDir = { };
            };
          };
        };
      };
    };
  };
}
