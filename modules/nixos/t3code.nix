{
  config,
  inputs,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.homelab.t3code;
  user = config.users.users.${cfg.user};

  # node-exporter's textfile collector reads this one directory; see
  # kubernetes/victoriametrics.nix. Its alert rules notify through ntfy.
  metricsDirectory = "/var/lib/homelab-display-metrics";
  metricsFile = "t3code-providers.prom";

  # Asks the agent CLIs the server runs whether they are logged in. T3 only
  # shows a lapsed login inside a thread on this host, so this alerts instead.
  # Both CLIs exit 0 when logged in and 1 when not; a hang or crash also
  # counts as logged out, since T3 could not start a session either.
  checkProviderAuth = pkgs.writeShellApplication {
    name = "t3code-check-provider-auth";
    runtimeInputs = cfg.package.providerPackages ++ [
      pkgs.coreutils
      pkgs.jq
    ];
    text = ''
      claude=0 codex=0
      claude_status=$(timeout 60 claude auth status 2>/dev/null) && claude=1
      timeout 60 codex login status >/dev/null 2>&1 && codex=1
      claude_expires=$(jq -r '.loginExpiresAt // empty' <<<"$claude_status" 2>/dev/null || true)
      if [ -n "$claude_expires" ]; then
        claude_expires=$(date -d "$claude_expires" +%s 2>/dev/null || true)
      fi

      {
        echo '# HELP t3code_provider_authenticated Whether the agent CLI reports a login (1) or not (0).'
        echo '# TYPE t3code_provider_authenticated gauge'
        echo "t3code_provider_authenticated{provider=\"claude\"} $claude"
        echo "t3code_provider_authenticated{provider=\"codex\"} $codex"
        if [ -n "$claude_expires" ]; then
          echo '# HELP t3code_provider_login_expires_seconds When the agent CLI login expires.'
          echo '# TYPE t3code_provider_login_expires_seconds gauge'
          echo "t3code_provider_login_expires_seconds{provider=\"claude\"} $claude_expires"
        fi
        echo '# HELP t3code_provider_auth_checked_seconds When the logins were last checked.'
        echo '# TYPE t3code_provider_auth_checked_seconds gauge'
        echo "t3code_provider_auth_checked_seconds $(date +%s)"
      } >"$RUNTIME_DIRECTORY/${metricsFile}"
    '';
  };

  # Runs as root: the collector directory is root's. The temporary name does
  # not end in .prom, so the collector never reads a half-written file.
  publishProviderAuth = pkgs.writeShellScript "t3code-publish-provider-auth" ''
    ${pkgs.coreutils}/bin/install -D -m 0644 "$RUNTIME_DIRECTORY/${metricsFile}" ${metricsDirectory}/.${metricsFile}.tmp
    ${pkgs.coreutils}/bin/mv ${metricsDirectory}/.${metricsFile}.tmp ${metricsDirectory}/${metricsFile}
  '';
in
{
  options.homelab.t3code = {
    enable = lib.mkEnableOption "the T3 Code server, published on the tailnet";
    package = lib.mkOption {
      type = lib.types.package;
      default = inputs.llm-agents.packages.${pkgs.stdenv.hostPlatform.system}.t3code;
      description = "T3 Code build; its wrapper puts the agent CLIs on PATH.";
    };
    user = lib.mkOption {
      type = lib.types.str;
      default = "teevik";
      description = "Account the server and its agents run as.";
    };
    port = lib.mkOption {
      type = lib.types.port;
      default = 3773;
      description = "Loopback port Tailscale Serve proxies to.";
    };
    githubTokenSecret = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = ''
        SOPS secret holding a GitHub token for the agents' `gh` and HTTPS
        pushes. Only the server's environment gets it, not login shells.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    # T3 publishes itself with `tailscale serve`; operators may change serve
    # config without root. The account already has passwordless sudo.
    services.tailscale.extraSetFlags = [ "--operator=${cfg.user}" ];

    # The same agent builds the wrapper uses, so `claude login` and
    # `codex login` work over SSH.
    environment.systemPackages = [
      cfg.package
      pkgs.gh
      pkgs.git
    ]
    ++ cfg.package.providerPackages;

    # Agents commit as the account owner; HTTPS pushes authenticate through gh,
    # which reads GH_TOKEN from the server's environment.
    programs.git = {
      enable = true;
      config = {
        user = {
          name = "teevik";
          email = "teemu.vikoren@gmail.com";
        };
        credential."https://github.com".helper = "!${lib.getExe pkgs.gh} auth git-credential";
      };
    };

    sops = lib.mkIf (cfg.githubTokenSecret != null) {
      secrets.${cfg.githubTokenSecret} = { };
      templates."t3code-github.env" = {
        owner = cfg.user;
        content = "GH_TOKEN=${config.sops.placeholder.${cfg.githubTokenSecret}}";
      };
    };

    systemd.services.t3code = {
      description = "T3 Code server";
      wantedBy = [ "multi-user.target" ];
      after = [
        "network-online.target"
        "tailscaled.service"
        "tailscaled-set.service"
      ];
      wants = [ "network-online.target" ];

      # Agents get the same tools as a login shell: system and per-user
      # profiles, setuid wrappers, Nix, git and the Tailscale CLI for Serve.
      path = [
        "/run/wrappers"
        "/etc/profiles/per-user/${cfg.user}"
        "/run/current-system/sw"
        config.nix.package
        config.services.tailscale.package
        pkgs.gh
        pkgs.git
        pkgs.openssh
        pkgs.bashInteractive
        pkgs.coreutils
      ];

      environment = {
        HOME = user.home;
        T3CODE_HOME = "${user.home}/.t3";
        T3CODE_TELEMETRY_ENABLED = "false";
      };

      serviceConfig = {
        User = cfg.user;
        Group = user.group;
        WorkingDirectory = user.home;
        EnvironmentFile = lib.mkIf (
          cfg.githubTokenSecret != null
        ) config.sops.templates."t3code-github.env".path;
        ExecStart = lib.escapeShellArgs [
          (lib.getExe cfg.package)
          "serve"
          "--host"
          "127.0.0.1"
          "--port"
          (toString cfg.port)
          "--tailscale-serve"
          user.home
        ];
        # Leave agent processes their own cleanup window on stop.
        KillMode = "mixed";
        Restart = "always";
        RestartSec = "5s";
      };
    };

    # Feeds the T3CodeProvider* alerts in kubernetes/victoriametrics.nix.
    systemd.services.t3code-provider-auth = {
      description = "Check the T3 Code agent CLI logins";
      startAt = "*:0/5";
      environment.HOME = user.home;
      serviceConfig = {
        Type = "oneshot";
        User = cfg.user;
        Group = user.group;
        RuntimeDirectory = "t3code-provider-auth";
        ExecStart = lib.getExe checkProviderAuth;
        ExecStartPost = "+${publishProviderAuth}";
      };
    };
  };
}
