# A MixOS system for a River SoC that boots from an SD card through Weir.
#
# The boot chain is the same as in nix/nixos-sdcard.nix: Weir loads
# \EFI\BOOT\BOOTRISCV64.EFI from the GPT ESP. That file is systemd-boot, which
# loads the kernel and the MixOS initrd from the same ESP. The store is an
# erofs image in the second partition, so only the init program and three
# modules are held in memory.
#
# This is a MixOS module, not a NixOS module. The flake sets nixpkgs.pkgs to a
# package set that cross-compiles to riscv64 and has the Harbor overlay.
{ name }:
{
  config,
  options,
  lib,
  pkgs,
  ...
}:
let
  riverKernel = import ./kernel.nix { inherit lib; };

  inherit (config.boot.kernelPackages) kernel;

  efiArch = "riscv64";
  sdbootEfi = "${pkgs.systemd}/lib/systemd/boot/efi/systemd-boot${efiArch}.efi";

  loaderEntry = pkgs.writeText "mixos.conf" ''
    title MixOS
    linux /EFI/mixos/kernel.efi
    initrd /EFI/mixos/initrd
    options ${lib.concatStringsSep " " riverKernel.kernelParams} mixos.store=/dev/mmcblk0p2
  '';
  loaderConf = pkgs.writeText "loader.conf" ''
    default mixos
    timeout 3
  '';

  # The MixOS initrd has the store image in it and is compressed with xz. The
  # store is in a partition here, and xz is the slowest format for the kernel
  # to unpack. The LZ4 and LZO readers of the kernel need 16 MiB of buffers.
  initrd =
    pkgs.runCommand "mixos-initrd-no-store"
      {
        nativeBuildInputs = with pkgs.buildPackages; [
          xz
          cpio
          gzip
        ];
      }
      ''
        mkdir root
        xz -dc ${config.system.build.initrd}/initrd | (cd root && cpio -id --quiet)
        rm root/mixos.erofs
        (cd root && find . -print0 | sort -z | cpio --quiet -o -H newc -R +0:+0 --reproducible --null) \
          | gzip -9n > $out
      '';

  espFiles = {
    "/EFI/BOOT/BOOTRISCV64.EFI" = sdbootEfi;
    "/EFI/systemd/systemd-boot${efiArch}.efi" = sdbootEfi;
    "/EFI/mixos/kernel.efi" = "${kernel}/${kernel.target}";
    "/EFI/mixos/initrd" = initrd;
    "/loader/loader.conf" = loaderConf;
    "/loader/entries/mixos.conf" = loaderEntry;
  };

  # The ESP has the same size as in the NixOS image, because Weir is known to
  # read a FAT volume of that size.
  repartDefinitions = pkgs.linkFarm "mixos-repart" {
    "10-esp.conf" = pkgs.writeText "esp.conf" ''
      [Partition]
      Type=esp
      Format=vfat
      SizeMinBytes=256M
      ${lib.concatStrings (lib.mapAttrsToList (dest: source: "CopyFiles=${source}:${dest}\n") espFiles)}
    '';
    "20-store.conf" = pkgs.writeText "store.conf" ''
      [Partition]
      Type=linux-generic
      Label=mixos-store
      CopyBlocks=${config.system.build.erofs}
    '';
  };

  # All modules of the kernel and of the out-of-tree drivers, with a new
  # dependency index. pkgs.aggregateModules is not used, because it needs a
  # signing certificate for each out-of-tree module and harbor-kmod has none.
  allModules = pkgs.buildEnv {
    name = "kernel-modules";
    paths = [ (lib.getOutput "modules" kernel) ] ++ config.boot.extraModulePackages;
    pathsToLink = [ "/lib/modules" ];
    postBuild = ''
      find $out/lib/modules/${kernel.modDirVersion}/ -name 'modules*' \
        -not -name 'modules.builtin*' -not -name 'modules.order' -delete
      ${lib.getExe' pkgs.buildPackages.kmod "depmod"} -b $out -a ${kernel.modDirVersion}
    '';
  };
in
{
  boot.kernelPatches = [
    {
      name = "delta-minimal";
      patch = null;
      structuredExtraConfig = riverKernel.structuredExtraConfig // riverKernel.leanExtraConfig;
    }
  ];

  # The init program of MixOS mounts the store from the partition that
  # mixos.store names.
  mixos.package = options.mixos.package.default.overrideAttrs (old: {
    patches = (old.patches or [ ]) ++ [ ./mixos-store-partition.patch ];
    # The init program stays in memory. The safe build is 2.8 MiB.
    zigBuildFlags = map (
      flag: if flag == "-Doptimize=safe" then "-Doptimize=small" else flag
    ) old.zigBuildFlags;
  });

  # The store is on the SD card, so the host driver is in the kernel image.
  # The source is the same file that harbor-kmod builds as a module.
  boot.kernelPackages = pkgs.linuxPackages_7_3.extend (
    _final: prev: {
      kernel = prev.kernel.overrideAttrs (old: {
        postPatch = (old.postPatch or "") + ''
          cp ${pkgs.linuxPackages_7_3.harbor-kmod.src}/sdio/harbor_sdio.c drivers/mmc/host/
          echo 'obj-$(CONFIG_MMC) += harbor_sdio.o' >> drivers/mmc/host/Makefile
        '';
      });
    }
  );

  # The Harbor SPI and SDIO controller drivers are out-of-tree.
  boot.extraModulePackages = [ config.boot.kernelPackages.harbor-kmod ];

  # MixOS puts the full module tree of the kernel into the initrd. The initrd
  # stays in memory, so keep only the modules that this board can use: the
  # MixOS store mount, the SD card drivers, the boot flash driver and the file
  # systems of an SD card.
  system.build.kernelModules = lib.mkForce (
    pkgs.makeModulesClosure {
      kernel = allModules;
      firmware = pkgs.emptyDirectory;
      # An older harbor-kmod does not have each Harbor module of this list.
      allowMissing = true;
      rootModules = [
        "loop"
        "erofs"
        "overlay"
        "harbor_spi"
        "harbor_sdio"
        "harbor_spi_flash"
        "harbor_led"
        "harbor_wdt"
        "mmc_spi"
        "mmc_block"
        "ext4"
        "vfat"
        # FAT needs a code page table and a character set table to mount.
        "nls_cp437"
        "nls_iso8859-1"
      ];
    }
  );

  # Nothing feeds the watchdog yet, and the image has no use for scheduled
  # jobs.
  boot.watchdog.enable = false;
  services.crond.enable = false;

  etc."hostname".source = pkgs.writeText "hostname" "${name}\n";

  packages = import ./benchmarks.nix { inherit pkgs; } ++ [
    (import ./fastfetch.nix { inherit pkgs; })
  ];

  groups.root.id = 0;
  users.root = {
    uid = 0;
    gid = 0;
    home = "/root";
    shell = "/bin/sh";
  };

  # A root shell on the console of the kernel, which is the serial port or
  # the firmware console.
  init.shell = {
    action = "respawn";
    tty = "console";
    process = "/bin/sh -l";
  };

  # A GPT image with one partition, the ESP. systemd-repart builds it on the
  # build host without a VM, as image.repart does for the NixOS image.
  system.build.image =
    pkgs.runCommand "${name}-mixos-sdcard"
      {
        nativeBuildInputs = with pkgs.buildPackages; [
          systemd
          util-linux
          fakeroot
          dosfstools
          mtools
        ];
      }
      ''
        mkdir -p $out
        # The firmware reads FAT with 512 byte sectors. Without this the
        # tool takes the sector size from the build file system.
        export SYSTEMD_REPART_MKFS_OPTIONS_VFAT="-S 512"
        unshare --map-root-user fakeroot systemd-repart \
          --dry-run=no \
          --sector-size=512 \
          --empty=create \
          --size=auto \
          --seed=6d69786f-7300-4000-8000-726976657200 \
          --definitions=${repartDefinitions} \
          $out/${name}-mixos-sdcard.raw
      '';
}
