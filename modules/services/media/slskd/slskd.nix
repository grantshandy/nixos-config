# slskd: Soulseek service, library metrics, and upload dashboard.
{config, ...}: let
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
}
