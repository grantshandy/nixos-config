# slskd: Soulseek service, library metrics, and upload dashboard.
{
  config,
  lib,
  ...
}: let
  webPort = 5030;
  listenPort = 55125;
  secretDir = "/run/slskd-vm-secret";
  media = config.fleet.media;
  service = config.fleet.services.slskd;
  vm = config.fleet.microvms.radon-media;
  nodeExporterTextfileDir = config.fleet.monitoring.textfileDir;
in {
  fleet.services.slskd = {
    host = media.host;
    description = "Soulseek client";
    path = "/slskd/";
    port = webPort;
    # slskd's own authentication is disabled, so the edge plus Authelia is the
    # only gate; its API clients need their credentials passed through untouched.
    auth = "backend";
    localProxy.port = webPort;
  };

  flake.modules.nixos.slskd = {
    config,
    lib,
    pkgs,
    ...
  }: let
    collectLibrarySize = pkgs.writeShellApplication {
      name = "collect-slskd-library-size";
      runtimeInputs = [pkgs.coreutils];
      text = ''
        bytes="$(du --summarize --block-size=1 ${lib.escapeShellArg media.library} | cut --fields=1)"
        output="${nodeExporterTextfileDir}/slskd-library.prom"
        temporary="$(mktemp --tmpdir=${nodeExporterTextfileDir} .slskd-library.prom.XXXXXX)"

        printf '%s\n' \
          '# HELP slskd_library_bytes Disk space used by the shared Soulseek library.' \
          '# TYPE slskd_library_bytes gauge' \
          "slskd_library_bytes $bytes" \
          > "$temporary"
        chmod 0644 "$temporary"
        mv --force "$temporary" "$output"
      '';
    };
  in {
    systemd.services.collect-slskd-library-size = {
      description = "Export shared Soulseek library size for node_exporter";
      requisite = [config.mediaPool.mountUnit];
      after = [config.mediaPool.mountUnit];
      unitConfig.RequiresMountsFor = [media.library];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe collectLibrarySize;
        DynamicUser = true;
        SupplementaryGroups = ["media" "node-exporter"];
        ReadWritePaths = [nodeExporterTextfileDir];
      };
    };

    systemd.timers.collect-slskd-library-size = {
      description = "Periodically measure the shared Soulseek library size";
      wantedBy = ["timers.target"];
      timerConfig = {
        OnBootSec = "5min";
        OnUnitActiveSec = "6h";
        RandomizedDelaySec = "10min";
        Persistent = true;
      };
    };

    systemd.tmpfiles.rules = [
      "d ${media.slskdDir} 2775 slskd media - -"
    ];

    age.secrets.slskd-environment.file = ../../../../secrets/slskd-environment.age;
    # Export only the decrypted slskd credential to the guest, not /run/agenix.
    systemd.services.slskd-vm-secret = {
      description = "Prepare slskd credential for the media microVM";
      requiredBy = [vm.virtiofsUnit];
      before = [vm.virtiofsUnit];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        install -d -m 0700 ${secretDir}
        install -m 0400 ${config.age.secrets.slskd-environment.path} ${secretDir}/environment
      '';
    };

    networking.firewall.allowedTCPPorts = [listenPort];
    systemd.services.${vm.service} = {
      # Stop the former native daemon before copying its SQLite state or
      # binding the same host ports on the first switch.
      conflicts = ["slskd.service"];
      after = ["slskd.service"];
      unitConfig.RequiresMountsFor = [media.downloads media.incomplete];
    };
    systemd.services.${vm.virtiofsService}.unitConfig.RequiresMountsFor = [
      media.downloads
      media.incomplete
    ];
  };

  fleet.microvms.radon-media.modules = [
    ({...}: {
      microvm = {
        volumes = [
          {
            image = "slskd-data.img";
            mountPoint = "/var/lib/slskd";
            size = 1024;
          }
        ];
        shares = [
          {
            proto = "virtiofs";
            tag = "downloads";
            source = media.downloads;
            mountPoint = media.downloads;
          }
          {
            proto = "virtiofs";
            tag = "incomplete";
            source = media.incomplete;
            mountPoint = media.incomplete;
          }

          {
            proto = "virtiofs";
            tag = "slskd-secret";
            source = secretDir;
            mountPoint = secretDir;
            readOnly = true;
          }
        ];
        forwardPorts = [
          {
            host.address = "127.0.0.1";
            host.port = webPort;
            guest.port = webPort;
          }
          {
            host.address = "0.0.0.0";
            host.port = listenPort;
            guest.port = listenPort;
          }
        ];
      };
      networking.firewall.allowedTCPPorts = [webPort listenPort];
      # Host slskd owns existing downloads as UID 990; media is GID 998.
      users.users.slskd = {
        uid = 990;
        extraGroups = ["media"];
      };

      systemd.services.slskd.serviceConfig.UMask = "0002";
      services.slskd = {
        enable = true;
        environmentFile = "${secretDir}/environment";
        openFirewall = false;
        settings = {
          directories = {
            downloads = media.downloads;
            incomplete = media.incomplete;
          };
          shares = {
            directories = ["[Music]${media.library}"];
            cache.retention = 60;
          };
          global = {
            upload = {
              slots = 5;
              speed_limit = 10240;
            };
            limits.queued = {
              files = 250;
              megabytes = 20480;
            };
          };
          soulseek.listen_port = listenPort;
          web = {
            ip_address = "0.0.0.0";
            port = webPort;
            url_base = service.basePath;
            # Caddy is loopback-only and the edge authenticates requests.
            authentication.disabled = true;
          };
          integrations.webhooks = {
            upload-peer-geo = {
              on = ["UploadFileComplete"];
              call.url = "http://${vm.guestGateway}:5031/";
              timeout = 5000;
              retry.attempts = 3;
            };
            upload-notify = {
              on = ["UploadFileComplete"];
              call.url = "http://${vm.guestGateway}:5032/";
              timeout = 5000;
              retry.attempts = 3;
            };
          };
        };
      };
    })
  ];

  fleet.monitoring.dashboards.slskd = let
    perses = import ../../perses/_lib.nix {inherit lib;};
    inherit (perses) query timeSeries gauge stat thresholds colors group;

    node = "host=\"${media.host}\"";

    # `last_over_time` rather than a bare selector, so these still resolve when
    # the dashboard is queried between upload events and the heartbeat's last
    # push happens to fall outside the default lookback.
    latest = metric: "max(last_over_time(${metric}{${node}}[10m]))";
    window = metric: range: "max(increase(${metric}{${node}}[${range}]))";

    uploaded = range:
      stat {
        name = "Uploaded (${range})";
        queries = [(query {expr = window "slskd_upload_bytes_total" range;})];
        unit = "bytes";
        decimals = 1;
      };
    files = range:
      stat {
        name = "Files (${range})";
        queries = [(query {expr = window "slskd_upload_files_total" range;})];
        unit = "decimal";
        decimals = 0;
      };
  in {
    title = "Soulseek";

    panels = {
      uploaded_24h = uploaded "24h";
      files_24h = files "24h";
      uploaded_7d = uploaded "7d";
      files_7d = files "7d";

      uploaded_total = stat {
        name = "Uploaded (all time)";
        queries = [(query {expr = latest "slskd_upload_bytes_total";})];
        unit = "bytes";
        decimals = 1;
      };

      files_total = stat {
        name = "Files (all time)";
        queries = [(query {expr = latest "slskd_upload_files_total";})];
        unit = "decimal";
        decimals = 0;
      };

      library_size = stat {
        name = "Library size";
        queries = [(query {expr = latest "slskd_library_bytes";})];
        unit = "bytes";
        decimals = 1;
      };

      share = gauge {
        name = "Uploaded share";
        description = "All-time uploaded bytes as a share of the shared library's size, i.e. how much of the library has been sent out at least once over. The gauge caps at 100%; the figure itself can exceed it.";
        queries = [
          (query {
            expr = "100 * ${latest "slskd_upload_bytes_total"} / ${latest "slskd_library_bytes"}";
          })
        ];
        unit = "percent";
        decimals = 1;
        max = 100;
        thresholds = thresholds [
          {
            value = 0;
            color = colors.blue;
          }
          {
            value = 50;
            color = colors.green;
          }
        ];
      };

      upload_rate = timeSeries {
        name = "Upload throughput";
        description = ''
          Outbound traffic on ${media.host}'s physical interface. Scraped
          continuously (unlike the event-driven `slskd_upload_bytes_total`
          push), so the line keeps moving between uploads instead of going
          stale. Excludes tailscale0 the same way the fleet overview's network
          panel does, since slskd's Soulseek peers aren't reached over the
          tailnet.
        '';
        queries = [
          (query {
            expr = "sum(rate(node_network_transmit_bytes_total{${node},device!~\"lo|tailscale0\"}[$__rate_interval]))";
            legend = "${media.host} tx";
          })
        ];
        unit = "bytes/sec";
        min = 0;
      };

      upload_volume = timeSeries {
        name = "Uploaded bytes";
        description = ''
          How much slskd finished sending, as a bar per time bucket rather than
          a rate: an upload completes at an instant, so dividing it by a window
          would report a throughput that was never actually sustained. Zooming
          out widens the buckets, which merges nearby uploads into one bar.
        '';
        queries = [
          (query {
            expr = "increase(slskd_upload_bytes_total{${node}}[$__rate_interval])";
            legend = "uploaded";
          })
        ];
        unit = "bytes";
        min = 0;
        visual.display = "bar";
        querySettings = [
          {
            queryIndex = 0;
            colorMode = "fixed";
            colorValue = colors.orange;
          }
        ];
      };
    };

    layouts = [
      (group {
        title = "Uploads";
        items = [
          {
            panel = "uploaded_24h";
            width = 6;
            height = 5;
          }
          {
            panel = "files_24h";
            width = 6;
            height = 5;
          }
          {
            panel = "uploaded_7d";
            width = 6;
            height = 5;
          }
          {
            panel = "files_7d";
            width = 6;
            height = 5;
          }
          {
            panel = "uploaded_total";
            width = 6;
            height = 5;
          }
          {
            panel = "files_total";
            width = 6;
            height = 5;
          }
          {
            panel = "library_size";
            width = 6;
            height = 5;
          }
          {
            panel = "share";
            width = 6;
            height = 5;
          }
        ];
      })

      (group {
        title = "Upload activity";
        items = [
          {
            panel = "upload_rate";
            width = 12;
            height = 9;
          }
          {
            panel = "upload_volume";
            width = 12;
            height = 9;
          }
        ];
      })
    ];
  };
}
