# Flake-parts plumbing shared by the whole tree. The "modules" extra declares
# flake.modules.<class>.<aspect> as mergeable deferred modules, which is what
# lets several files contribute to one aspect.
{
  config,
  inputs,
  lib,
  ...
}: {
  imports = [inputs.flake-parts.flakeModules.modules];

  systems = ["x86_64-linux" "aarch64-linux"];

  # Lets the registry be inspected without building a system, e.g.
  #   nix eval .#fleet.services --apply builtins.attrNames
  # Guest modules are Nix functions, so publish only serializable VM metadata.
  # The internal registry still carries the modules used by the host assembler.
  flake.fleet =
    config.fleet
    // {
      microvms =
        lib.mapAttrs (_: vm: {
          inherit (vm) host unit virtiofsUnit service virtiofsService guestGateway;
          moduleCount = lib.length vm.modules;
        })
        config.fleet.microvms;
    };
}
