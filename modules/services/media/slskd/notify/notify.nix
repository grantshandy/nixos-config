{config, ...}: let
  media = config.fleet.media;
  victoriaMetricsUrl = config.fleet.monitoring.victoriaMetricsUrl;

  notifyStateDirectory = "slskd-notify";
  notifySpoolDir = "/var/lib/${notifyStateDirectory}";
  ntfyPort = 2586;
  ntfyTopic = "slskd-uploads";
  ntfyUrl = "http://${media.host}.ts.${config.fleet.identity.homelab.dns}:${toString ntfyPort}";
  notifyIdleSeconds = 45;
in {
  fleet.aspects = {
    slskd-notify-server.hosts = [media.host];
    slskd-notify-client.tags = ["desktop"];
  };

  flake.modules.nixos.slskd-notify-server = {
    lib,
    pkgs,
    ...
  }: let
    notifyEnvironment = {
      NOTIFY_SPOOL_DIR = notifySpoolDir;
      MEDIA_HOST = media.host;
      VICTORIA_METRICS_URL = victoriaMetricsUrl;
      NOTIFY_IDLE_SECONDS = toString notifyIdleSeconds;
      NTFY_TOPIC = ntfyTopic;
      NTFY_URL = ntfyUrl;
      RECORD_UPLOAD_METRIC = lib.getExe recordUploadMetric;
    };

    recordUploadMetric = pkgs.writeShellApplication {
      name = "slskd-record-upload-metric";
      runtimeInputs = with pkgs; [coreutils curl jq util-linux];
      text = builtins.readFile ./record-upload-metric.sh;
    };

    uploadHook = pkgs.writeShellApplication {
      name = "slskd-upload-notify-hook";
      runtimeInputs = with pkgs; [coreutils jq util-linux];
      text = builtins.readFile ./upload-notify-hook.sh;
    };

    webhookReceiver = pkgs.writers.writePython3Bin "slskd-upload-notify-receiver" {} (
      builtins.readFile ./notify-receiver.py
    );

    flushUploads = pkgs.writeShellApplication {
      name = "slskd-upload-notify-flush";
      runtimeInputs = with pkgs; [coreutils curl jq util-linux];
      text = builtins.readFile ./upload-notify-flush.sh;
    };
  in {
    assertions = [
      {
        assertion = config.fleet.hosts.${media.host}.tailscale.enable;
        message = "slskd upload notifications require Tailscale on '${media.host}'.";
      }
    ];

    networking.firewall.interfaces.tailscale0.allowedTCPPorts = [ntfyPort];

    users.users.slskd = {
      isSystemUser = true;
      group = "slskd";
    };
    users.groups.slskd = {};

    systemd.services.slskd-upload-notify-receiver = {
      description = "Receive slskd upload webhooks from the microVM";
      wantedBy = ["multi-user.target"];
      environment = notifyEnvironment;
      serviceConfig = {
        User = "slskd";
        Group = "slskd";
        StateDirectory = [notifyStateDirectory];
        ExecStart = "${lib.getExe webhookReceiver} ${lib.getExe uploadHook}";
        Restart = "on-failure";
      };
    };

    # Re-pushes the current cumulative counts on a timer (with no new upload
    # to record) so the series in VictoriaMetrics never goes more than a few
    # minutes stale. Without this, an instant query run between uploads can
    # fall outside Prometheus/VictoriaMetrics' default lookback window and
    # come back empty, since a push only otherwise happens when a file
    # actually completes uploading.
    systemd.services.slskd-upload-metrics-heartbeat = {
      description = "Push current slskd upload metrics into VictoriaMetrics";
      wantedBy = ["multi-user.target"];
      wants = ["network-online.target"];
      after = ["systemd-tmpfiles-setup.service" "network-online.target"];
      environment = notifyEnvironment;
      serviceConfig = {
        Type = "oneshot";
        User = "slskd";
        Group = "slskd";
        StateDirectory = [notifyStateDirectory];
        ExecStart = lib.getExe recordUploadMetric;
      };
    };

    systemd.timers.slskd-upload-metrics-heartbeat = {
      description = "Periodically push current slskd upload metrics into VictoriaMetrics";
      wantedBy = ["timers.target"];
      timerConfig = {
        OnBootSec = "1min";
        OnUnitActiveSec = "3min";
        Persistent = true;
      };
    };

    systemd.services.slskd-notify-flush = {
      description = "Publish completed slskd upload batches to ntfy";
      after = ["ntfy-sh.service"];
      wants = ["ntfy-sh.service"];
      environment = notifyEnvironment;
      serviceConfig = {
        Type = "oneshot";
        User = "slskd";
        Group = "slskd";
        StateDirectory = [notifyStateDirectory];
        ExecStart = lib.getExe flushUploads;
      };
    };

    systemd.timers.slskd-notify-flush = {
      description = "Periodically publish completed slskd upload batches";
      wantedBy = ["timers.target"];
      timerConfig = {
        OnBootSec = "1min";
        OnUnitActiveSec = "15s";
        AccuracySec = "1s";
        Persistent = true;
      };
    };

    services.ntfy-sh = {
      enable = true;
      settings = {
        base-url = ntfyUrl;
        listen-http = "0.0.0.0:${toString ntfyPort}";
        cache-file = "/var/lib/ntfy-sh/cache.db";
        cache-duration = "7d";
        web-root = "disable";
      };
    };
  };

  flake.modules.nixos.slskd-notify-client = {
    config,
    lib,
    pkgs,
    ...
  }: let
    subscriber = pkgs.writers.writePython3Bin "slskd-upload-notify-subscribe-python" {} (
      builtins.readFile ./notify-subscribe.py
    );
  in {
    assertions = [
      {
        assertion = config.services.displayManager.enable;
        message = "The slskd notification client needs a display manager.";
      }
    ];

    systemd.user.services.slskd-notify = {
      description = "Show slskd upload notifications from ${media.host}";
      wantedBy = ["graphical-session.target"];
      partOf = ["graphical-session.target"];
      after = ["graphical-session.target"];
      serviceConfig = {
        ExecStart = "${lib.getExe subscriber} ${lib.escapeShellArg "${ntfyUrl}/${ntfyTopic}/json"}";
        Environment = "PATH=${lib.makeBinPath [pkgs.libnotify]}";
        Restart = "always";
        RestartSec = 10;
      };
    };
  };
}
