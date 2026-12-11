{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.homelab.alertHandoff;
  t3 = config.homelab.t3code;
  user = config.users.users.${t3.user};

  # Bound to the tailnet address only, so neither the LAN nor pods reach it.
  start = pkgs.writeShellScript "alert-handoff" ''
    BIND=$(tailscale ip -4 | head -n 1)
    export BIND
    exec ${lib.getExe pkgs.python3} ${../../scripts/alert-handoff.py}
  '';
in
{
  options.homelab.alertHandoff = {
    enable = lib.mkEnableOption "the page that starts a T3 Code agent on a firing alert";
    port = lib.mkOption {
      type = lib.types.port;
      default = 3780;
      description = "Tailnet port of the page; the Discord embeds link to it.";
    };
    repository = lib.mkOption {
      type = lib.types.str;
      default = "https://github.com/teevik/homelab.git";
      description = "Repository cloned for the agent to work in.";
    };
    provider = lib.mkOption {
      type = lib.types.str;
      default = "claudeAgent";
      description = "T3 Code provider instance that runs the agent.";
    };
    model = lib.mkOption {
      type = lib.types.str;
      default = "claude-opus-5-5";
      description = "Model slug the agent runs on.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = t3.enable;
        message = "homelab.alertHandoff starts threads on the T3 Code server; enable homelab.t3code.";
      }
    ];

    # Each alert embed in Discord links here; see scripts/alert-handoff.py.
    systemd.services.alert-handoff = {
      description = "Hand a firing alert to a T3 Code agent";
      wantedBy = [ "multi-user.target" ];
      after = [
        "t3code.service"
        "tailscaled.service"
      ];

      path = [
        t3.package
        config.services.tailscale.package
        pkgs.coreutils
        pkgs.git
        pkgs.kubectl
      ];

      environment = {
        HOME = user.home;
        T3CODE_HOME = "${user.home}/.t3";
        KUBECONFIG = "/etc/rancher/k3s/k3s.yaml";
        PORT = toString cfg.port;
        REPO_DIR = "${user.home}/homelab";
        REPO_URL = cfg.repository;
        T3_URL = "https://homelab.tail84b6c.ts.net";
        T3_PROVIDER = cfg.provider;
        T3_MODEL = cfg.model;
        PYTHONUNBUFFERED = "1";
      };

      serviceConfig = {
        User = t3.user;
        Group = user.group;
        ExecStart = start;
        # Tailscale may not have its address yet at boot.
        Restart = "always";
        RestartSec = "10s";
      };
    };
  };
}
