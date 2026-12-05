# Navidrome, serving the library Lidarr curates.
{config, ...}: let
  port = 4533;
  backgroundPort = 4534;
  vmPort = 4535;
  media = config.fleet.media;
  service = config.fleet.services.Navidrome;
  vm = config.fleet.microvms.radon-media;
  wallpaperDir = config.fleet.wallpapers.directory;
  backgroundPath = "login-background";
in {
  fleet.services.Navidrome = {
    inherit port;

    host = media.host;
    title = "Music";
    description = "Navidrome music library";
    path = "/music/";
    auth = "none";
    # The host proxy reaches the guest through a loopback-only QEMU forward.
    localProxy.port = vmPort;
    localProxy.extraConfig = ''
      handle ${service.path}${backgroundPath} {
        reverse_proxy 127.0.0.1:${toString backgroundPort}
      }
    '';
  };

  flake.modules.nixos.Navidrome = {
    lib,
    pkgs,
    ...
  }: let
    wallpapers = pkgs.runCommand "navidrome-login-wallpapers" {nativeBuildInputs = [pkgs.imagemagick];} ''
      mkdir -p "$out"

      for source in ${wallpaperDir}/*; do
        case "$source" in
          *.jpg | *.jpeg) decoder=jpeg ;;
          *.png) decoder=png ;;
          *) continue ;;
        esac

        filename="$(basename "$source")"
        magick "$decoder:$source" \
          -auto-orient \
          -strip \
          -resize "1920x1080>" \
          -quality 82 \
          "$out/$filename"
      done
    '';
  in {
    systemd.services.${vm.service} = {
      wants = ["navidrome-backgrounds.service"];
      after = ["navidrome-backgrounds.service"];
      unitConfig.RequiresMountsFor = [media.library media.navidromeData];
    };
    systemd.services.${vm.virtiofsService}.unitConfig.RequiresMountsFor = [media.library media.navidromeData];

    systemd.services.navidrome-backgrounds = {
      description = "Serve random Navidrome login backgrounds";
      environment = {
        NAVIDROME_WALLPAPERS = toString wallpapers;
        NAVIDROME_BACKGROUND_PORT = toString backgroundPort;
      };
      serviceConfig = {
        ExecStart = lib.getExe (pkgs.writers.writePython3Bin "navidrome-background-server" {flakeIgnore = ["E501"];} (builtins.readFile ./background-server.py));
        DynamicUser = true;
        Restart = "on-failure";
        RestartSec = "5s";
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectHome = true;
        ProtectSystem = "strict";
      };
    };
  };

  fleet.microvms.radon-media.modules = [
    ({lib, ...}: {
      networking.firewall.allowedTCPPorts = [port];
      users.users.navidrome.extraGroups = ["media"];
      microvm = {
        forwardPorts = [
          {
            host.address = "127.0.0.1";
            host.port = vmPort;
            guest.port = port;
          }
        ];
        shares = [
          {
            proto = "virtiofs";
            tag = "music";
            source = media.library;
            mountPoint = media.library;
            readOnly = true;
          }
        ];
        volumes = lib.mkBefore [
          {
            image = "navidrome-data.img";
            mountPoint = "/var/lib/navidrome";
            size = 4096;
          }
        ];
      };

      services.navidrome = {
        enable = true;
        openFirewall = false;
        settings = {
          Address = "0.0.0.0";
          Port = port;
          MusicFolder = media.library;
          DataFolder = "/var/lib/navidrome";
          CacheFolder = "/var/lib/navidrome/cache";
          Scanner.PurgeMissing = "always";
          CoverArtPriority = "embedded,cover.*,folder.*,front.*";
          BaseUrl = service.basePath;
          UILoginBackgroundUrl = "/${backgroundPath}";
        };
      };
    })
  ];
}
