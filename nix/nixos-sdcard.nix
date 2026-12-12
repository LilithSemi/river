# A NixOS system for a River SoC that boots from an SD card through Weir.
#
# Weir is the platform UEFI firmware: it looks for a GPT ESP and loads
# \EFI\BOOT\BOOTRISCV64.EFI. We put systemd-boot there, which then boots NixOS
# (kernel + initrd + loader entry off the same ESP), and the initrd mounts the
# ext4 root from the SD (harbor_spi + mmc_spi).
#
# The image comes from the NixOS `image.repart` module: build-host systemd-repart
# under fakeroot assembles a GPT image with no VM and no target execution, so it
# cross-compiles to riscv64 from an x86_64/aarch64 host with no qemu/binfmt. GPT
# matters here - Weir does gpt.findEsp() and, failing that, reads the WHOLE disk
# at LBA 0 as one FAT. It never scans MBR partitions, so the MBR layout from
# sd-image.nix would be invisible to it.
#
# The flake sets hardware.river.ipPackage, nixpkgs.hostPlatform (riscv64-linux)
# and nixpkgs.buildPlatform (the build host, for cross).
{
  config,
  lib,
  pkgs,
  modulesPath,
  ...
}:
let
  # systemd-boot EFI binary for the target arch, and the EFI removable-media
  # fallback name Weir's boot manager loads.
  efiArch = "riscv64";
  sdbootEfi = "${pkgs.systemd}/lib/systemd/boot/efi/systemd-boot${efiArch}.efi";

  kernelPath = "${config.system.build.kernel}/${config.system.boot.loader.kernelFile}";
  toplevel = config.system.build.toplevel;

  rootPartLabel = "nixos";

  # The systemd-boot loader entry. init= points at stage 2 of this generation.
  loaderEntry = pkgs.writeText "nixos.conf" ''
    title NixOS
    linux /EFI/nixos/kernel.efi
    options init=${toplevel}/init ${lib.concatStringsSep " " config.boot.kernelParams}
  '';
  loaderConf = pkgs.writeText "loader.conf" ''
    default nixos
    timeout 3
  '';
in
{
  imports = [
    ./sdcard-kernel.nix
    # minimal, not base: base is the installer/rescue profile (testdisk, vim,
    # pciutils, usbutils, nvme-cli, cryptsetup, w3m, ...) and enables btrfs/zfs/
    # xfs/ntfs/cifs support, dragging in those tools AND kernel modules. minimal
    # strips all of it: empty default packages, docs off, extra services off.
    "${modulesPath}/profiles/minimal.nix"
    "${modulesPath}/image/repart.nix"
  ];

  # Serial console on the ns16550a; no framebuffer on this SoC.
  #
  # Raise the device-unit timeout. serial-getty@ttyS0 waits for
  # dev-ttyS0.device, which systemd plugs when udev processes the tty. On this
  # slow SoC (and under emulation) udev can take longer than the 90 s default to
  # reach the port behind the other coldplug events, so the getty fails its
  # dependency and no login appears. 5 minutes gives udev room to catch up.
  boot.kernelParams = [
    "systemd.default_device_timeout_sec=300"
    "root=PARTLABEL=${rootPartLabel}"
    "rootfstype=ext4"
    "rootwait"
    # The ESP is not mounted after boot, so nothing checks it.
    "systemd.gpt_auto=0"
  ];
  boot.consoleLogLevel = lib.mkDefault 7;

  # We lay systemd-boot down as image contents (see image.repart below), so no
  # activation-time bootloader installer runs.
  boot.loader.grub.enable = false;

  # The initrd unpacks for tens of minutes on this core, so there is none.
  # The kernel mounts the root partition and starts stage 2.
  boot.initrd.enable = false;
  # With no initrd the SD host driver must be in the kernel image. The source
  # is the same file that harbor-kmod builds as a module.
  boot.kernelPackages = pkgs.linuxPackages.extend (
    _final: prev: {
      kernel = prev.kernel.overrideAttrs (old: {
        postPatch = (old.postPatch or "") + ''
          cp ${pkgs.linuxPackages.harbor-kmod.src}/sdio/harbor_sdio.c drivers/mmc/host/
          echo 'obj-$(CONFIG_MMC) += harbor_sdio.o' >> drivers/mmc/host/Makefile
        '';
      });
    }
  );
  boot.blacklistedKernelModules = [ "harbor_sdio" ];

  # systemd stops its generators after the default timeout, and 90 seconds is
  # too short on this core. This is a build option of systemd.
  systemd.package = pkgs.systemd.overrideAttrs (old: {
    mesonFlags = old.mesonFlags ++ [ (lib.mesonOption "default-timeout-sec" "900") ];
  });

  fileSystems."/" = {
    noCheck = true;
    device = "/dev/disk/by-partlabel/${rootPartLabel}";
    fsType = "ext4";
  };

  # Keep the closure small for a 256 MiB board bring-up.
  documentation.enable = lib.mkDefault false;
  # The installer tools pull in bcachefs-tools, which does not cross compile
  # to riscv64, and this image is never used to install.
  system.disableInstallerTools = true;

  services.lvm.enable = false;
  boot.bcache.enable = false;
  # The console is the serial port. No keymap and no console font.
  console.enable = false;
  documentation.nixos.enable = lib.mkDefault false;
  system.stateVersion = lib.mkDefault "24.11";

  # Services that cost many instructions at boot and do nothing on a board
  # with a serial console and no network device.
  networking.firewall.enable = false;
  networking.useDHCP = false;
  services.timesyncd.enable = false;
  systemd.oomd.enable = false;
  services.nscd.enable = false;
  system.nssModules = lib.mkForce [ ];
  # A login session starts a second systemd for the user.
  security.pam.services.login.startSession = lib.mkForce false;

  # A root login on the serial console so we can see it came up.
  users.users.root.initialPassword = lib.mkDefault "root";
  services.getty.autologinUser = lib.mkDefault "root";

  # GPT image: a FAT ESP (systemd-boot + kernel + initrd + entry) and an ext4
  # root holding the system closure. `Type = "linux-generic"` (not "root") keeps
  # the partition type arch-neutral - "root" would tag it for the BUILD host's
  # arch when cross-compiling. Root is found by its GPT partition label.
  image.repart = {
    # A Nix store is many small files and links. The default inode count
    # for a file system this small runs out.
    mkfsOptions.ext4 = [ "-i 4096" ];
    enable = true;
    name = "${config.system.name}-nixos-sdcard";
    partitions = {
      "esp" = {
        contents = {
          "/EFI/BOOT/BOOTRISCV64.EFI".source = sdbootEfi;
          "/EFI/systemd/systemd-boot${efiArch}.efi".source = sdbootEfi;
          "/EFI/nixos/kernel.efi".source = kernelPath;
          "/loader/loader.conf".source = loaderConf;
          "/loader/entries/nixos.conf".source = loaderEntry;
        };
        repartConfig = {
          Type = "esp";
          Format = "vfat";
          SizeMinBytes = "256M";
        };
      };
      "root" = {
        storePaths = [ toplevel ];
        repartConfig = {
          Type = "linux-generic";
          Format = "ext4";
          Label = rootPartLabel;
          Minimize = "guess";
        };
      };
    };
  };
}
