# Kernel and stage 1 settings for the SD card images that use NixOS options.
# NixOS and finix import this file. The kernel settings are in kernel.nix,
# which the MixOS image reads directly.
{ lib, pkgs, ... }:
let
  riverKernel = import ./kernel.nix { inherit lib; };
in
{
  environment.systemPackages = import ./benchmarks.nix { inherit pkgs; };

  boot.kernelPatches = [
    {
      name = "delta-minimal";
      patch = null;
      inherit (riverKernel) structuredExtraConfig;
    }
  ];

  boot.kernelParams = riverKernel.kernelParams;

  # Stage 1 must reach the SD card to mount root. The Harbor drivers come from
  # harbor-kmod, the rest is in the kernel tree.
  boot.initrd.kernelModules = [
    "harbor_spi"
    "harbor_sdio"
    "mmc_spi"
    "mmc_block"
    "ext4"
  ];
  boot.initrd.availableKernelModules = [
    "harbor_spi"
    "harbor_sdio"
    "mmc_spi"
    "mmc_block"
  ];
}
