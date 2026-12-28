{ config, pkgs, ... }:
let
  # node-exporter's textfile collector reads this one directory. The temporary
  # names do not end in .prom, so it never reads a half-written file.
  metricsDirectory = "/var/lib/homelab-display-metrics";

  publishResult = pkgs.writeShellApplication {
    name = "auto-upgrade-publish-result";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      # systemd sets SERVICE_RESULT for ExecStopPost.
      success=0
      if [ "$SERVICE_RESULT" = success ]; then success=1; fi
      mkdir -p ${metricsDirectory}
      cat >${metricsDirectory}/.auto-upgrade.tmp <<EOF
      # HELP homelab_auto_upgrade_success Whether the last nightly upgrade succeeded (1) or not (0).
      # TYPE homelab_auto_upgrade_success gauge
      homelab_auto_upgrade_success $success
      # HELP homelab_auto_upgrade_finished_seconds When the last nightly upgrade finished.
      # TYPE homelab_auto_upgrade_finished_seconds gauge
      homelab_auto_upgrade_finished_seconds $(date +%s)
      EOF
      chmod 0644 ${metricsDirectory}/.auto-upgrade.tmp
      mv ${metricsDirectory}/.auto-upgrade.tmp ${metricsDirectory}/auto-upgrade.prom
    '';
  };

  publishRebootRequired = pkgs.writeShellApplication {
    name = "publish-reboot-required";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      booted=$(readlink /run/booted-system/kernel /run/booted-system/kernel-modules)
      current=$(readlink /run/current-system/kernel /run/current-system/kernel-modules)
      required=0
      if [ "$booted" != "$current" ]; then required=1; fi
      mkdir -p ${metricsDirectory}
      cat >${metricsDirectory}/.reboot-required.tmp <<EOF
      # HELP homelab_reboot_required Whether the running kernel differs from the deployed one.
      # TYPE homelab_reboot_required gauge
      homelab_reboot_required $required
      EOF
      chmod 0644 ${metricsDirectory}/.reboot-required.tmp
      mv ${metricsDirectory}/.reboot-required.tmp ${metricsDirectory}/reboot-required.prom
    '';
  };
in
{
  # Deploys merged main every night, with the committed lock file: the host
  # never updates inputs itself. See docs/auto-upgrade.md.
  system.autoUpgrade = {
    enable = true;
    flake = "github:teevik/homelab#${config.networking.hostName}";
    upgrade = false;
    # After the 02:00 UTC Longhorn backups, before the 04:00 UTC restore test.
    dates = "03:00 UTC";
    # Don't deploy right after a power cut.
    persistent = false;
    # Rebooting the only node is `just reboot`, which drains Longhorn first.
    allowReboot = false;
  };
  systemd.services.nixos-upgrade.serviceConfig.ExecStopPost =
    "${publishResult}/bin/auto-upgrade-publish-result";

  systemd.services.homelab-reboot-required = {
    description = "Report whether a deployed kernel is waiting for a reboot";
    wantedBy = [ "multi-user.target" ];
    startAt = "hourly";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${publishRebootRequired}/bin/publish-reboot-required";
    };
  };

  # The host now builds for itself. llm-agents doesn't follow our nixpkgs, so
  # codex and T3 Code are only cached by numtide.
  nix.settings = {
    substituters = [ "https://cache.numtide.com" ];
    trusted-public-keys = [
      "niks3.numtide.com-1:DTx8wZduET09hRmMtKdQDxNNthLQETkc/yaX7M4qK0g="
    ];
  };

  # A kernel and initrd take about 42 MB of the 500 MB /boot. Unattended
  # deploys must not fill it; older generations stay in the system profile.
  boot.loader.systemd-boot.configurationLimit = 8;
}
