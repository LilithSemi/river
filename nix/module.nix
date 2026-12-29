{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hardware.river;
  ip = "${cfg.ipPackage}/${cfg.ipPackage.socName}";

  # The IP package also holds an APIC table source, so name the DSDT source.
  aml =
    pkgs.runCommand "river.aml"
      {
        nativeBuildInputs = [ pkgs.acpica-tools ];
      }
      ''
        iasl -p ./river ${ip}.asl
        mv ./river.aml $out
      '';

  dtb =
    pkgs.runCommand "river.dtb"
      {
        nativeBuildInputs = [ pkgs.dtc ];
      }
      ''
        dtc -I dts -O dtb -o $out ${ip}.dts
      '';

  # Weir takes the CPU clock for CPPC from the board info.
  weirFirmware = pkgs.weir.overrideAttrs (
    f: p: {
      zigBuildFlags = (p.zigBuildFlags or [ ]) ++ [
        "-Daml=${aml}"
        "-Ddtb=${dtb}"
        "-Dboard-info=${ip}.board.zon"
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
