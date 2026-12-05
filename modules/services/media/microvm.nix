# Shared media guest. Service modules contribute their own state, shares, ports
# and applications through fleet.microvms.radon-media.modules. Relative volume
# images live under the host's microvm.stateDir/radon-media, not the media pool.
{config, ...}: let
  media = config.fleet.media;
  vm = config.fleet.microvms.radon-media;
in {
  fleet.microvms.radon-media = {
    host = media.host;
    modules = [
      ({...}: {
        system.stateVersion = config.fleet.stateVersion;
        networking.hostName = "radon-media";
        users.groups.media.gid = 998;
        microvm = {
          hypervisor = "qemu";
          mem = 1536;
          vcpu = 2;
          interfaces = [
            {
              type = "user";
              id = "radon-media";
              mac = "02:00:00:00:45:33";
            }
          ];
          shares = [
            {
              proto = "virtiofs";
              tag = "store";
              source = "/nix/store";
              mountPoint = "/nix/.ro-store";
              readOnly = true;
            }
          ];
        };
      })
    ];
  };

  fleet.aspects.media-microvm.hosts = [media.host];
  flake.modules.nixos.media-microvm = {config, ...}: {
    # The device may be hot-plugged; never let QEMU or virtiofsd export
    # directories below an unmounted media pool.
    systemd.services.${vm.service} = {
      wantedBy = [config.mediaPool.deviceUnit];
      requires = [vm.installUnit];
      after = [config.mediaPool.mountUnit vm.installUnit];
      bindsTo = [config.mediaPool.mountUnit];
    };
    systemd.services.${vm.virtiofsService} = {
      after = [config.mediaPool.mountUnit];
      bindsTo = [config.mediaPool.mountUnit];
    };
  };
}
