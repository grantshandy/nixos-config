# Guest definitions live alongside the services that provide them. Hosting a VM
# enrolls its machine in the microvm-host aspect automatically.
{
  config,
  inputs,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  microvms = config.fleet.microvms;
in {
  options.fleet.microvms = mkOption {
    default = {};
    description = "MicroVMs keyed by VM name; guest modules may be contributed by multiple files.";
    type = types.attrsOf (types.submodule ({name, ...}: {
      options = {
        host = mkOption {
          type = types.enum (builtins.attrNames config.fleet.hosts);
          description = "Fleet host that runs this VM.";
        };
        modules = mkOption {
          type = types.listOf types.deferredModule;
          default = [];
          description = "Ordered NixOS modules imported into the guest.";
        };
        service = mkOption {
          type = types.str;
          readOnly = true;
          default = "microvm@${name}";
        };
        unit = mkOption {
          type = types.str;
          readOnly = true;
          default = "microvm@${name}.service";
        };
        installUnit = mkOption {
          type = types.str;
          readOnly = true;
          default = "install-microvm-${name}.service";
        };
        virtiofsService = mkOption {
          type = types.str;
          readOnly = true;
          default = "microvm-virtiofsd@${name}";
        };
        virtiofsUnit = mkOption {
          type = types.str;
          readOnly = true;
          default = "microvm-virtiofsd@${name}.service";
        };
        guestGateway = mkOption {
          type = types.str;
          readOnly = true;
          default = "10.0.2.2";
          description = "Host gateway from a guest using QEMU user-mode networking.";
        };
      };
    }));
  };

  config.fleet.aspects.microvm-host.hosts =
    microvms
    |> lib.mapAttrsToList (_: vm: vm.host)
    |> lib.unique;

  config.flake.modules.nixos.microvm-host = {config, ...}: {
    imports = [inputs.microvm.nixosModules.host];

    microvm.vms =
      microvms
      |> lib.filterAttrs (_: vm: vm.host == config.networking.hostName)
      |> lib.mapAttrs (_: vm: {
        config.imports = vm.modules;
      });
  };
}
