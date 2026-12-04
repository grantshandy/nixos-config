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
    recordUploadMetric = pkgs.writeShellApplication {
      name = "slskd-record-upload-metric";
      runtimeInputs = with pkgs; [coreutils curl jq util-linux];
      text = ''
        bytes="''${1:-}"
        state="${notifySpoolDir}/upload-metrics.json"
        lock="${notifySpoolDir}/upload-metrics.lock"

        if [[ -n "$bytes" ]]; then
          [[ "$bytes" =~ ^[0-9]+$ ]]
        fi
        exec 9>"$lock"
        flock 9

        if [[ -s "$state" ]]; then
          current="$(cat "$state")"
        else
          current='{"files":0,"bytes":0}'
        fi

        if [[ -n "$bytes" ]]; then
          next="$(jq --argjson bytes "$bytes" \
            '.files = ((.files // 0) + 1) | .bytes = ((.bytes // 0) + $bytes)' \
            <<<"$current")"
        else
          next="$current"
        fi

        state_tmp="$(mktemp --tmpdir=${notifySpoolDir} .upload-metrics.json.XXXXXX)"
        printf '%s\n' "$next" > "$state_tmp"
        mv --force "$state_tmp" "$state"

        # Pushed straight into VictoriaMetrics so the event shows up on the
        # dashboard immediately, instead of waiting for the next scrape. A
        # transient failure here (e.g. VictoriaMetrics not reachable yet
        # during a rolling deploy) is logged but not fatal -- the local
        # upload-metrics.json state above is already durable, and the next
        # successful push carries the correct cumulative totals forward.
        if ! printf '%s\n' \
          "slskd_upload_files_total{host=\"${media.host}\"} $(jq --raw-output .files <<<"$next")" \
          "slskd_upload_bytes_total{host=\"${media.host}\"} $(jq --raw-output .bytes <<<"$next")" \
          | curl --silent --show-error --fail --max-time 5 \
              --data-binary @- \
              "${victoriaMetricsUrl}/api/v1/import/prometheus"
        then
          echo "warning: failed to push slskd upload metrics to VictoriaMetrics" >&2
        fi
      '';
    };

    uploadHook = pkgs.writeShellApplication {
      name = "slskd-upload-notify-hook";
      runtimeInputs = with pkgs; [coreutils jq util-linux];
      text = ''
        logger --tag slskd-upload-notify "received UploadFileComplete event"

        line="$(${lib.getExe pkgs.jq} -e -c '
          . as $event
          | ($event.transfer.filename // $event.remoteFilename // $event.localFilename)
          | gsub("\\\\"; "/")
          | split("/") as $parts
          | ($parts[-1] | sub("\\.[^.]+$"; "")) as $song
          | ($parts[0:-1]) as $dirs
          | ($dirs[-1] // "Unknown album") as $leaf
          | {
              user: $event.transfer.username,
              song: $song,
              album: (
                if ($leaf | test("^(cd|dis[ck])[ _-]?[0-9]+$"; "i"))
                then ($dirs[-2] // $leaf)
                else $leaf
                end
              ),
              bytes: ($event.transfer.bytesTransferred // $event.transfer.size)
            }
        ' <<<"$SLSKD_SCRIPT_DATA")"

        key="$(printf '%s\0%s' \
          "$(printf '%s' "$line" | jq -r .user)" \
          "$(printf '%s' "$line" | jq -r .album)" \
          | sha256sum | cut -c1-20)"
        printf '%s\n' "$line" >> "${notifySpoolDir}/$key.jsonl"
        logger --tag slskd-upload-notify -- "spooled $key: $(printf '%s' "$line" | jq -r '"\(.song) from \(.album) — \(.bytes) bytes to \(.user)"')"

        if ! ${lib.getExe recordUploadMetric} "$(printf '%s' "$line" | jq --raw-output .bytes)"; then
          logger --tag slskd-upload-notify --priority warning "failed to update upload metrics"
        fi
      '';
    };

    webhookReceiver = pkgs.writers.writePython3Bin "slskd-upload-notify-receiver" {} (
      builtins.readFile ./slskd-upload-notify-receiver.py
    );

    flushUploads = pkgs.writeShellApplication {
      name = "slskd-upload-notify-flush";
      runtimeInputs = with pkgs; [coreutils curl jq util-linux];
      text = ''
        cd ${notifySpoolDir}
        now="$(date +%s)"

        for file in *.jsonl; do
          [[ -e "$file" ]] || continue
          (( now - $(stat -c %Y "$file") >= ${toString notifyIdleSeconds} )) || continue

          sending="$file.sending"
          mv "$file" "$sending"
          logger --tag slskd-upload-notify -- "publishing batch $sending after ${toString notifyIdleSeconds}s idle"

          if jq -s --arg topic ${lib.escapeShellArg ntfyTopic} '
            def human_size:
              if . >= 1073741824 then
                "\((. / 107374182.4 | round) / 10) GiB"
              elif . >= 1048576 then
                "\((. / 104857.6 | round) / 10) MiB"
              elif . >= 1024 then
                "\((. / 102.4 | round) / 10) KiB"
              else
                "\(.) B"
              end;
            (map(.bytes) | add) as $bytes
            | {
                topic: $topic,
                title: (
                  if length == 1
                  then "Uploaded \(.[0].song)"
                  else "Uploaded \(.[0].album)"
                  end
                ),
                message: (
                  if length == 1
                  then "Album: \(.[0].album) • \($bytes | human_size) sent to \(.[0].user)"
                  else "\(length) files • \($bytes | human_size) sent to \(.[0].user)"
                  end
                ),
                tags: ["arrow_up", "musical_note"]
              }
          ' "$sending" \
            | curl --fail --silent --show-error \
                --header 'Content-Type: application/json' \
                --data-binary @- \
                ${lib.escapeShellArg ntfyUrl}
          then
            logger --tag slskd-upload-notify -- "published batch $sending"
            rm "$sending"
          else
            # Keep failed deliveries in the spool for the next timer tick.
            cat "$sending" >> "$file"
            rm "$sending"
            exit 1
          fi
        done
      '';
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
      builtins.readFile ./slskd-upload-notify-subscribe.py
    );

    desktopSubscriber = pkgs.writeShellApplication {
      name = "slskd-upload-notify-subscribe";
      runtimeInputs = [pkgs.libnotify];
      text = ''
        exec ${lib.getExe subscriber} ${lib.escapeShellArg "${ntfyUrl}/${ntfyTopic}/json"}
      '';
    };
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
        ExecStart = lib.getExe desktopSubscriber;
        Restart = "always";
        RestartSec = 10;
      };
    };
  };
}
