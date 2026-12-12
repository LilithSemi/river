# A finix system for a River SoC that boots from an SD card through Weir.
#
# The boot chain is the same as nixos-sdcard.nix: Weir loads systemd-boot from
# the GPT ESP, systemd-boot loads the kernel, and the kernel mounts the ext4
# root by its GPT partition label. There is no initrd. finit is PID 1 and
# mdevd is the device manager.
#
# finix has no image module, so this file assembles the image with build host
# tools only. The flake sets hardware.river.ipPackage and nixpkgs.pkgs.
{
  config,
  lib,
  modules,
  pkgs,
  ...
}:
let
  shared = import ./sdcard-kernel.nix { inherit lib pkgs; };
  fastfetch = import ./fastfetch.nix { inherit pkgs; };

  # Only the EFI boot loader binary goes on the ESP. No systemd code runs after
  # the kernel starts.
  sdboot = pkgs.systemdMinimal.override {
    withEfi = true;
    withBootloader = true;
  };
  sdbootEfi = "${sdboot}/lib/systemd/boot/efi/systemd-bootriscv64.efi";

  kernel = config.boot.kernelPackages.kernel;
  kernelPath = "${kernel}/${kernel.target or pkgs.stdenv.hostPlatform.linux-kernel.target}";
  toplevel = config.system.topLevel;

  # With no initrd, /run is a directory of the root file system when finit
  # starts. The boot cleanup of finit then follows /run/current-system and
  # removes the system closure. Mount /run first.
  earlyInit = pkgs.writeScript "finix-early-init" ''
    #!${pkgs.busybox}/bin/sh
    ${pkgs.busybox}/bin/mkdir -p /run
    ${pkgs.busybox}/bin/mount -t tmpfs -o mode=755,nosuid,nodev tmpfs /run
    exec ${toplevel}/init "$@"
  '';

  rootPartLabel = "finix";
  imageName = "${config.networking.hostName}-finix-sdcard";

  loaderEntry = pkgs.writeText "finix.conf" ''
    title finix
    linux /EFI/finix/kernel.efi
    options init=${earlyInit} ${lib.concatStringsSep " " config.boot.kernelParams}
  '';
  loaderConf = pkgs.writeText "loader.conf" ''
    default finix
    timeout 0
  '';

  rootImage = pkgs.callPackage "${pkgs.path}/nixos/lib/make-ext4-fs.nix" {
    storePaths = [
      toplevel
      earlyInit
    ];
    volumeLabel = rootPartLabel;
    # The same /etc that the activation makes, so the first boot skips it.
    populateImageCommands = ''
      etc=$(grep -o '[^ ]*-etc/etc' ${toplevel}/activate | head -n 1)
      mkdir -p files/etc
      ln -s "$etc" files/etc/static
      (cd "$etc" && find . -mindepth 1) > etc.list
      while IFS= read -r fn; do
        fn=''${fn#./}
        case "$fn" in
        *.mode | *.uid | *.gid) continue ;;
        esac
        if [ -d "$etc/$fn" ] && [ ! -L "$etc/$fn" ]; then
          mkdir -p "files/etc/$fn"
        elif [ -f "$etc/$fn.mode" ]; then
          if [ "$(cat "$etc/$fn.mode")" != direct-symlink ]; then
            echo "no build time /etc for mode $(cat "$etc/$fn.mode") of $fn"
            exit 1
          fi
          ln -s "$(readlink "$etc/$fn")" "files/etc/$fn"
        else
          ln -s "/etc/static/$fn" "files/etc/$fn"
        fi
      done < etc.list
      touch files/etc/NIXOS files/etc/.clean
    '';
  };

  # make-ext4-fs leaves 16 MiB free. Add space for /etc, /var and /root.
  rootSlackMiB = 64;
  espSizeMiB = 256;

  image =
    pkgs.runCommand imageName
      {
        nativeBuildInputs = [
          pkgs.buildPackages.dosfstools
          pkgs.buildPackages.mtools
          pkgs.buildPackages.e2fsprogs
          pkgs.buildPackages.util-linux
        ];
      }
      ''
        esp=esp.img
        truncate -s ${toString espSizeMiB}M $esp
        mkfs.vfat -F 32 -n ESP -i 0x2E24EC82 $esp
        mmd -i $esp ::/EFI ::/EFI/BOOT ::/EFI/finix ::/loader ::/loader/entries
        mcopy -i $esp ${sdbootEfi} ::/EFI/BOOT/BOOTRISCV64.EFI
        mcopy -i $esp ${kernelPath} ::/EFI/finix/kernel.efi
        mcopy -i $esp ${loaderConf} ::/loader/loader.conf
        mcopy -i $esp ${loaderEntry} ::/loader/entries/finix.conf

        root=root.img
        cp ${rootImage} $root
        chmod u+w $root
        truncate -s +${toString rootSlackMiB}M $root
        resize2fs $root

        # Sizes are in 512 byte sectors. Each partition starts on a 1 MiB
        # boundary and 1 MiB stays free at the end for the backup GPT.
        espSectors=$((${toString espSizeMiB} * 2048))
        rootSectors=$(($(stat -c %s $root) / 512))
        rootStart=$((2048 + espSectors))

        mkdir -p $out
        img=$out/${imageName}.raw
        truncate -s $(((rootStart + rootSectors + 2048) * 512)) $img
        sfdisk $img <<EOF
        label: gpt
        label-id: 5A1C0DE0-0000-4000-8000-000000000000
        start=2048, size=$espSectors, type=uefi, uuid=5A1C0DE0-0000-4000-8000-000000000001, name="esp"
        start=$rootStart, size=$rootSectors, type=linux, uuid=5A1C0DE0-0000-4000-8000-000000000002, name="${rootPartLabel}"
        EOF
        dd if=$esp of=$img bs=1M seek=1 conv=notrunc
        dd if=$root of=$img bs=1M seek=$((1 + ${toString espSizeMiB})) conv=notrunc
      '';
in
{
  imports = [
    ./sdcard-kernel.nix
    modules.bash
  ];

  boot.kernelParams = [
    "loglevel=7"
    "root=PARTLABEL=${rootPartLabel}"
    "rootfstype=ext4"
    "rootwait"
    "rw"
  ];

  # The initrd unpacks for more than ten minutes on this core, so the image
  # has none. The SD host driver must then be in the kernel image. The source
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

  # finix adds module lists for PC hardware (AHCI, NVMe, USB HID, dm_mod). The
  # stripped kernel does not have them, and a missing module stops the initrd
  # build. Use only the shared lists.
  boot.initrd.kernelModules = lib.mkForce shared.boot.initrd.kernelModules;
  boot.initrd.availableKernelModules = lib.mkForce shared.boot.initrd.availableKernelModules;
  boot.kernelModules = lib.mkForce [ ];

  fileSystems."/" = {
    device = "/dev/disk/by-partlabel/${rootPartLabel}";
    fsType = "ext4";
  };

  # mdevd makes the /dev/disk/by-partlabel links that the root mount waits for.
  services.mdevd.enable = true;

  # Open a shell on the console if stage 1 cannot mount root. The default is a
  # reboot after 10 seconds, which hides the cause.
  boot.initrd.emergencyAccess = true;

  # A login prompt on the console of the kernel, so no other reader takes its
  # input. The root password is "root", the same as in the NixOS image.
  finit.ttys.console = {
    device = "@console";
    baud = 115200;
    term = "vt100";
    nowait = true;
  };
  users.users.root.password = "$6$riverdelta$pmuK6epwkEgo3m5xdKS91p.OhJGtmqPTpuPhjQ1H5Xek1E3eStMIgq3ibs8j0tShWVGftRcrnpk925W8vUBZ81";
  # The login shell of root is bash, and finix installs it only with this.
  programs.bash.enable = true;

  environment.systemPackages = [ fastfetch ];

  # The shell of finit takes its PATH from this list.
  finit.path = import ./benchmarks.nix { inherit pkgs; } ++ [ fastfetch ];

  system.build.image = image;
}
