# Generated from the Dell Wyse 5070 netboot environment before installation.
{extraStorageRoot}: {
  config,
  lib,
  modulesPath,
  pkgs,
  ...
}: {
  imports = [
    (modulesPath + "/installer/scan/not-detected.nix")
  ];

  boot.initrd.availableKernelModules = ["ahci" "xhci_pci" "usbhid" "sdhci_pci"];
  boot.initrd.kernelModules = [];
  boot.kernelModules = ["kvm-intel"];
  boot.extraModulePackages = [];

  fileSystems."/" = {
    device = "/dev/disk/by-label/nixos";
    fsType = "ext4";
  };

  fileSystems."/boot" = {
    device = "/dev/disk/by-label/BOOT";
    fsType = "vfat";
    options = ["fmask=0077" "dmask=0077"];
  };

  # General-purpose external storage
  fileSystems.${extraStorageRoot} = {
    device = "/dev/disk/by-label/extra-usb";
    fsType = "ext4";
    options = ["nofail" "noatime" "x-systemd.device-timeout=10"];
  };

  swapDevices = [];

  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";
  # The system only has a Realtek wired NIC and a Gemini Lake iGPU. The full
  # redistributable firmware bundle is ~850 MiB; preserve the GPU's DMC and
  # optional GuC/HuC firmware without retaining every other device's blobs.
  hardware.enableRedistributableFirmware = false;
  hardware.cpu.intel.updateMicrocode = true;
  hardware.firmware = [
    (pkgs.runCommand "krypton-geminilake-firmware" {} ''
      mkdir -p $out/lib/firmware/i915
      cp -L ${pkgs.linux-firmware}/lib/firmware/i915/glk_* $out/lib/firmware/i915/
    '')
  ];

  # Gemini Lake iGPU (8086:3185)
  hardware.graphics = {
    enable = true;
    extraPackages = [pkgs.intel-media-driver];
  };
}
