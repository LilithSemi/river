{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hardware.river;

  # Compile the ACPI DSDT that genip emitted into the IP package (one `.asl`)
  # into an AML blob for Weir to embed via `-Daml`.
  aml =
    pkgs.runCommand "river.aml"
      {
        nativeBuildInputs = [ pkgs.acpica-tools ];
      }
      ''
        iasl -p ./river ${cfg.ipPackage}/*.asl
        mv ./river.aml $out
      '';

  # Compile the device tree source that genip emitted into the IP package (one
  # `.dts`) into a DTB for Weir to embed via `-Ddtb`.
  dtb =
    pkgs.runCommand "river.dtb"
      {
        nativeBuildInputs = [ pkgs.dtc ];
      }
      ''
        dtc -I dts -O dtb -o $out ${cfg.ipPackage}/*.dts
      '';

  weirFirmware = pkgs.weir.overrideAttrs (
    f: p: {
      zigBuildFlags = (p.zigBuildFlags or [ ]) ++ [
        "-Daml=${aml}"
        "-Ddtb=${dtb}"
      ];
    }
  );
in
{
  options.hardware.river = {
    enable = lib.mkEnableOption "River hardware support";
    ipPackage = lib.mkOption {
      description = ''
        The IP package for the configuration of River.
      '';
      type = lib.types.package;
    };
    builtinModules = lib.mkOption {
      description = ''
        The harbor-kmod modules that the kernel image has built in. They are
        removed from the module package, so modprobe does not load them twice.
      '';
      type = lib.types.listOf lib.types.str;
      default = [ ];
    };
  };

  config = lib.mkIf cfg.enable {
    # nixpkgs merges one certificate for each external module into the module
    # tree. harbor-kmod installs its modules by hand and makes no certificate,
    # so sign the modules here after the strip step.
    boot.extraModulePackages = [
      (config.boot.kernelPackages.harbor-kmod.overrideAttrs (old: {
        postFixup = (old.postFixup or "") + ''
          ${lib.concatMapStrings (name: ''
            find $out/lib/modules -name '${name}.ko*' -delete
          '') cfg.builtinModules}
          for module in $out/lib/modules/*/extra/harbor/*.ko; do
            ${lib.getExe pkgs.buildPackages.kmodigest} "$module"
          done
        '';
      }))
    ];

    system.build.river-firmware = weirFirmware;
  };
}
