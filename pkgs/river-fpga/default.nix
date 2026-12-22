# Takes a river-ip derivation and runs FPGA synthesis + place-and-route.
#
# Usage:
#   mkFpga { ip = self'.packages.creek-v1; }
#   mkFpga { ip = self'.packages.creek-v1-arty; seed = 3; }
#
# Two flows, picked from the IP target vendor:
#   - iCE40 / ECP5: yosys + nextpnr + icestorm/trellis (nixpkgs tools).
#   - spartan7 (Xilinx 7-series): the openXC7 flow (nextpnr-xilinx + prjxray).
#     The generated Makefile drives synth -> pnr -> pack; this derivation
#     feeds it the chipdb, prjxray-db and part, plus the python path that
#     prjxray's fasm2frames script imports.
#
# Produces: synth JSON, PnR output, bitstream
{
  lib,
  stdenvNoCC,
  yosys,
  nextpnr,
  icestorm,
  trellis,
  # The complete openXC7 toolchain: Himbächel Xilinx nextpnr, matching
  # per-family chip databases, and the prjxray pack tools.
  openxc7 ? null,
  openxc7Nixpkgs ? null,
}:

lib.extendMkDerivation {
  constructDrv = stdenvNoCC.mkDerivation;

  excludeDrvArgNames = [
    "ip"
    "placer"
    "seed"
    "routerSettings"
  ];

  extendDrvArgs =
    finalAttrs:
    {
      ip,
      name ? "river-fpga-${ip.socName}",
      # nextpnr-xilinx placer. Heap is normally best, while SA avoids the
      # analytical placer/legalizer path that can stall on some dense designs.
      placer ? "heap",
      # nextpnr-xilinx placer seed. creek is dense on the xc7s50, so the route
      # is seed-sensitive; bump this if a build fails to route.
      seed ? 2,
      # Resume a placed checkpoint with these router2 settings. The import
      # otherwise restores settings over the command-line values.
      routerSettings ? { },
      ...
    }@args:

    let
      targetParts = lib.splitString ":" (ip.target or "");
      vendor = if targetParts != [ ] then builtins.head targetParts else null;
      # openXC7 Xilinx 7-series flow.
      isOpenXc7 = vendor == "spartan7";
      device = builtins.elemAt targetParts 1; # e.g. xc7s50
      package = builtins.elemAt targetParts 2; # e.g. csga324
      part = "${device}${package}";
      speedField = lib.findFirst (lib.hasPrefix "speed=") null (lib.drop 3 targetParts);
      speed = if speedField == null then "1" else lib.removePrefix "speed=" speedField;
      familyByPrefix = {
        xc7s = "spartan7";
        xc7a = "artix7";
        xc7k = "kintex7";
        xc7z = "zynq7";
      };
      family =
        familyByPrefix.${builtins.substring 0 4 device}
          or (throw "river-fpga: no openXC7 chipdb family for device ${device}");
      routerSettingsFile = builtins.toFile "router-settings.json" (builtins.toJSON routerSettings);

      # Toolchain pieces are all from one openXC7 revision so the Himbächel
      # chipdb schema and router stay in lockstep.
      chipdb = "${openxc7.nextpnr-xilinx-chipdb.${family}}/${part}.bin";
      # Keep the packer and hard-cell placement fixes used by the validated
      # Delta build. The ODDR fix removes an inactive set/reset net before
      # mapping both logical ports onto the single physical SR input.
      xilinxNextpnr = openxc7.nextpnr.overrideAttrs (old: {
        patches = (old.patches or [ ]) ++ [
          ./nextpnr-xilinx-oddr-sr.patch
          ./nextpnr-sa-self-bound-bel.patch
        ];
      });
      # The prjxray-db in the nextpnr tree is older and has no per-drive rows
      # for HP bank LVCMOS outputs, which this nextpnr writes.
      xrayDb = "${openxc7.prjxray-db}";
      pyPkgs = openxc7Nixpkgs.python312Packages;
      # prjxray's fasm2frames is a bare python script. Reproduce the openXC7
      # devShell PYTHONPATH so its fasm/prjxray/textx imports resolve.
      # `fasm.parser` unconditionally does `import pyximport; pyximport.install()`
      # (to JIT the fast antlr parser, falling back to the pure-python textx
      # parser already listed below), so Cython must be on the path or the import
      # aborts before the fallback.
      fasmPythonPath = lib.concatStringsSep ":" [
        "${openxc7.fasm}/lib/python3.12/site-packages"
        "${openxc7.prjxray}/usr/share/python3"
        "${pyPkgs.cython}/lib/python3.12/site-packages"
        "${pyPkgs.textx}/lib/python3.12/site-packages"
        "${pyPkgs.arpeggio}/lib/python3.12/site-packages"
        "${pyPkgs.pyyaml}/lib/python3.12/site-packages"
        "${pyPkgs.intervaltree}/lib/python3.12/site-packages"
        "${pyPkgs.sortedcontainers}/lib/python3.12/site-packages"
        "${pyPkgs.simplejson}/lib/python3.12/site-packages"
      ];

      latticeTools = [
        yosys
        nextpnr
        icestorm # icepack
        trellis # ecppack
      ];
      xilinxTools = [
        yosys
        xilinxNextpnr
        openxc7.prjxray # fasm2frames + xc7frames2bit
        openxc7Nixpkgs.python312
      ];
    in

    builtins.removeAttrs args [
      "ip"
      "placer"
      "seed"
      "routerSettings"
    ]
    // {
      inherit name;

      dontUnpack = true;
      dontConfigure = true;

      nativeBuildInputs =
        (args.nativeBuildInputs or [ ]) ++ (if isOpenXc7 then xilinxTools else latticeTools);

      buildPhase = ''
        runHook preBuild

        # Copy IP output to writable directory
        cp -r ${ip}/* .
        chmod -R u+w .

        ${
          if isOpenXc7 then
            ''
              export PYTHONPATH="${fasmPythonPath}''${PYTHONPATH:+:$PYTHONPATH}"
              # The Himbächel build has no embedded Python. Keep Harbor's
              # generated timing margin by converting its clock hook to SDC.
              clockFlags=""
              if [ -f support/nextpnr/clocks.py ]; then
                python ${./clocks-to-sdc.py} support/nextpnr/clocks.py > support/nextpnr/clocks.sdc
                clockFlags="--sdc support/nextpnr/clocks.sdc"
              fi
              ${lib.optionalString (routerSettings != { }) ''
                make ${ip.socName}.json
                nextpnr-himbaechel --device ${part}-${speed} --chipdb ${chipdb} \
                  -o xdc=${ip.socName}.xdc --json ${ip.socName}.json \
                  --placer ${placer} --seed ${toString seed} --threads 8 \
                  $clockFlags --no-route --write placed.json
                python ${./router-settings.py} placed.json ${routerSettingsFile} route-input.json
                nextpnr-himbaechel --device ${part}-${speed} --chipdb ${chipdb} \
                  --json route-input.json --no-pack --no-place \
                  --threads 8 --seed ${toString seed} $clockFlags \
                  --write ${ip.socName}_routed.json \
                  --report ${ip.socName}_timing.json -o fasm=${ip.socName}.fasm
              ''}
              make all \
                CHIPDB=${chipdb} \
                XRAY_DB=${xrayDb} \
                PART=${part}-${speed} \
                PLACER=${placer} \
                SEED=${toString seed} \
                PNRFLAGS="--chipdb ${chipdb} --report ${ip.socName}_timing.json $clockFlags" \
                PREPACK= \
                PREPLACE= \
                PREROUTE=
            ''
          else
            ''
              make all \
                ${lib.optionalString (args ? seed) "SEED=${toString seed}"} \
                ${lib.optionalString (args ? placer) "PNRFLAGS='--placer ${placer}'"}
            ''
        }

        runHook postBuild
      '';

      installPhase = ''
        runHook preInstall

        mkdir -p $out
        cp -r rtl $out/
        cp *.json $out/ 2>/dev/null || true
        cp *.asc $out/ 2>/dev/null || true
        cp *.config $out/ 2>/dev/null || true
        cp *.fasm $out/ 2>/dev/null || true
        cp *.bin $out/ 2>/dev/null || true
        cp *.bit $out/ 2>/dev/null || true
        cp *.dts $out/ 2>/dev/null || true
        cp *.dot $out/ 2>/dev/null || true
        cp *.pcf $out/ 2>/dev/null || true
        cp *.lpf $out/ 2>/dev/null || true
        cp *.xdc $out/ 2>/dev/null || true
        if [ -f support/nextpnr/clocks.sdc ]; then
          cp support/nextpnr/clocks.sdc $out/
        fi

        runHook postInstall
      '';

      passthru = {
        inherit ip;
        inherit (ip) socName;
      }
      // (args.passthru or { });
    };
}
