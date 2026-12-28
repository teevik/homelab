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
              image = "docker.io/dungfu/twitch-drops-miner:latest@sha256:0f30e4243f80288470153c9d40bbc4f8ef48347b775d265667d1b5119cccaede";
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
              #
              # The watch loop can also die (e.g. uvloop "File descriptor N is
              # used by transport", from leaked sockets) without the app
              # terminating: the process stays up, logs connect retries for a
              # while, then goes silent and never mines again. So also restart
              # if, since this container started, "Exception in _watch_loop
              # task" was logged with no progress line after it. console.log
              # persists across restarts and its timestamps carry no date, so
              # the first probe records the current line count in /tmp (fresh
              # per container) and later probes only read lines past it.
              #
              # A request can also hang without any exception (2026-12-25: the
              # hourly inventory reload left an unconnected socket and never
              # finished), so restart when the log stops moving too. Idle, the
              # app re-checks campaigns hourly and logs "No active campaigns"
              # each time, so 3h past that line means a reload hung. Otherwise a
              # healthy run has gone at most ~8h between lines (one long stream),
              # so fail past 12h. Both use the newer of console.log and
              # lock.file, so a stale log from before this container started
              # (e.g. while it waits at a login prompt) doesn't count.
              livenessProbe = {
                exec.command = [
                  "sh"
                  "-c"
                  ''
                    log=/TwitchDropsMiner/config/console.log
                    base=/tmp/liveness-log-offset
                    [ -f "$log" ] || exit 0
                    if [ "$log" -nt /TwitchDropsMiner/lock.file ] && tail -n 3 "$log" | head -n 1 | grep -q "Application Terminated"; then
                      exit 1
                    fi
                    last=$log
                    [ "$log" -nt /TwitchDropsMiner/lock.file ] || last=/TwitchDropsMiner/lock.file
                    if [ "$last" = "$log" ] && tail -n 1 "$log" | grep -q "No active campaigns" && [ -n "$(find "$log" -mmin +180)" ]; then
                      exit 1
                    fi
                    if [ -n "$(find "$last" -mmin +720)" ]; then
                      exit 1
                    fi
                    lines=$(wc -l < "$log")
                    if [ ! -f "$base" ] || [ "$lines" -lt "$(cat "$base")" ]; then
                      echo "$lines" > "$base" || exit 0
                    fi
                    tail -n +"$(( $(cat "$base") + 1 ))" "$log" | awk '
                      /Exception in _watch_loop task/ { bad = 1 }
                      /Watching:|Claimed drop:|goes ONLINE/ { bad = 0 }
                      END { exit bad }
                    '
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
