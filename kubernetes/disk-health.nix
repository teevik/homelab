{ ... }:
let
  rule = alert: severity: expr: annotations: {
    inherit alert expr annotations;
    # Match the CRD default so admission does not create Argo drift.
    record = "";
    for = "15m";
    labels.severity = severity;
  };
in
{
  # The node has a single NVMe drive holding the system and every Longhorn
  # volume. smartctl_exporter runs on the host (hosts/homelab/configuration.nix)
  # and these rules warn while the drive can still be replaced calmly.
  applications.victoria-metrics.yamls = [
    ''
      apiVersion: operator.victoriametrics.com/v1beta1
      kind: VMStaticScrape
      metadata:
        name: smartctl
        namespace: victoria-metrics
      spec:
        jobName: smartctl
        targetEndpoints:
          - targets: ["192.168.1.225:9633"]
            path: /metrics
            interval: 60s
            scrapeTimeout: 30s
    ''
    (builtins.toJSON {
      apiVersion = "operator.victoriametrics.com/v1beta1";
      kind = "VMRule";
      metadata = {
        name = "disk-health";
        namespace = "victoria-metrics";
      };
      spec.groups = [
        {
          name = "disk-health";
          rules = [
            (rule "DiskHealthFailing" "critical"
              "smartctl_device_smart_status == 0 or smartctl_device_critical_warning > 0"
              {
                summary = "The drive {{ $labels.device }} reports that it is failing";
                description = "SMART health check failed or the NVMe critical warning flag is set. Check `sudo smartctl -a /dev/{{ $labels.device }}` on homelab, make sure last night's Longhorn backups exist, and plan a replacement.";
              }
            )
            (rule "DiskMediaErrors" "critical" "smartctl_device_media_errors > 0" {
              summary = "The drive {{ $labels.device }} has {{ $value }} media errors";
              description = "The drive could not read or write data it had accepted. Any number above zero means it is losing data; plan a replacement.";
            })
            (rule "DiskSpareLow" "warning"
              "smartctl_device_available_spare <= smartctl_device_available_spare_threshold + 10"
              {
                summary = "The drive {{ $labels.device }} is down to {{ $value }}% spare blocks";
                description = "The drive is running out of blocks to replace worn ones with. It fails its health check at the threshold, 10 points below.";
              }
            )
            (rule "DiskWearHigh" "warning" "smartctl_device_percentage_used >= 80" {
              summary = "The drive {{ $labels.device }} has used {{ $value }}% of its rated life";
              description = "Rated endurance is nearly spent. The drive may keep working well past 100%, but replace it before relying on that.";
            })
            (rule "DiskHealthUnknown" "warning" ''up{job="smartctl"} == 0 or absent(smartctl_device_smart_status)'' {
              summary = "Drive health is not being reported";
              description = "smartctl_exporter on homelab is down or returns no drive. Check prometheus-smartctl-exporter.service.";
            })
          ];
        }
      ];
    })
  ];
}
