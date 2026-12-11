{ ... }:
let
  backupLabels = {
    "recurring-job.longhorn.io/source" = "enabled";
    "recurring-job-group.longhorn.io/backup" = "enabled";
    "recurring-job-group.longhorn.io/snapshot" = "enabled";
  };
in
{
  applications.twitchdropsminer = {
    namespace = "twitchdropsminer";
    createNamespace = true;

    resources = {
      persistentVolumeClaims.twitchdropsminer-config = {
        metadata.labels = backupLabels;
        spec = {
          storageClassName = "longhorn";
          accessModes = [ "ReadWriteOnce" ];
          resources.requests.storage = "1Gi";
        };
      };

      persistentVolumeClaims.twitchdropsminer-cache.spec = {
        storageClassName = "longhorn";
        accessModes = [ "ReadWriteOnce" ];
        resources.requests.storage = "1Gi";
      };

      deployments.twitchdropsminer.spec = {
        replicas = 1;
        strategy.type = "Recreate";
        selector.matchLabels.app = "twitchdropsminer";
        template = {
          metadata.labels.app = "twitchdropsminer";
          spec = {
            securityContext = {
              fsGroup = 568;
              fsGroupChangePolicy = "OnRootMismatch";
            };
            containers.twitchdropsminer = {
              # renovate: datasource=docker depName=dungfu/twitch-drops-miner
              image = "docker.io/dungfu/twitch-drops-miner:latest@sha256:a4c1f98e3678d1ae07817d042ba884f8d3ac240ca70964db9c0576953f0742f0";
              ports.http.containerPort = 5800;
              env = {
                DARK_MODE.value = "1";
                TZ.value = "Europe/Oslo";
              };
              # After a fatal error the app keeps its web UI up and waits for
              # "user interaction" instead of exiting, so the pod stays Ready
              # while doing nothing. It appends to the persistent console.log
              # and stops writing once terminated, leaving a fixed three-line
              # banner ("Application Terminated." / "Close the window..." /
              # "Attention: ..."). Restart if that banner ends the log and was
              # written since this container started (lock.file is created at
              # startup, so a banner left over from a previous run doesn't
              # count). "Attention" alone also precedes login prompts, so only
              # "Application Terminated." in that position is matched.
              livenessProbe = {
                exec.command = [
                  "sh"
                  "-c"
                  ''
                    log=/TwitchDropsMiner/config/console.log
                    ! { [ "$log" -nt /TwitchDropsMiner/lock.file ] && tail -n 3 "$log" | head -n 1 | grep -q "Application Terminated"; }
                  ''
                ];
                initialDelaySeconds = 60;
                periodSeconds = 60;
                timeoutSeconds = 5;
                failureThreshold = 2;
              };
              securityContext = {
                runAsNonRoot = true;
                runAsUser = 568;
                runAsGroup = 568;
                allowPrivilegeEscalation = false;
              };
              volumeMounts = {
                "/TwitchDropsMiner/config".name = "config";
                "/TwitchDropsMiner/cache".name = "cache";
              };
            };
            volumes = {
              config.persistentVolumeClaim.claimName = "twitchdropsminer-config";
              cache.persistentVolumeClaim.claimName = "twitchdropsminer-cache";
            };
          };
        };
      };

      services.twitchdropsminer = {
        metadata.annotations = {
          "tailscale.com/proxy-group" = "ingress";
          "tailscale.com/hostname" = "twitchdropsminer";
        };
        spec = {
          type = "LoadBalancer";
          loadBalancerClass = "tailscale";
          selector.app = "twitchdropsminer";
          ports.http = {
            port = 80;
            targetPort = 5800;
          };
        };
      };
    };
  };
}
