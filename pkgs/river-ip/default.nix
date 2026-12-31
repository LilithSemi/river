{
  lib,
  stdenvNoCC,
  mkShell,
  yosys,
  nextpnr,
  surfer,
  river-hdl,
}:

lib.extendMkDerivation {
  constructDrv = stdenvNoCC.mkDerivation;

  excludeDrvArgNames = [
    "socName"
    "cores"
    "interconnect"
    "clockFreq"
    "clocks"
    "oscFreq"
    "memories"
    "devices"
    "target"
    "pdkRoot"
    "pins"
    "pads"
    "padIoPairSignals"
    "fabSlot"
    "revision"
  ];

  extendDrvArgs =
    finalAttrs:
    {
      name ? "river-ip-${socName}",
      version ? river-hdl.version,
      socName ? "river_soc",
      cores ? [ "rc1-s" ],
      interconnect ? "wishbone",
      clockFreq ? 48000000,
      clocks ? { },
      # The board's physical oscillator; the clock generator synthesizes
      # clockFreq from it, so a wrong value scales every clock on the chip.
      oscFreq ? 12000000,
      memories ? [ ],
      devices ? [ ],
      target ? null,
      # Optional Harbor board name (e.g. "arty-s7-50"): supplies the board's
      # connector catalog so a `spi:...:iface=pmod@ja` device resolves its pins.
      board ? null,
      pdkRoot ? null,
      pins ? [ ],
      # ASIC pad table entries (name:kind:edge:position[:width]) and the fab slot.
      pads ? [ ],
      fabSlot ? null,
      # Signal pads on a pad ring side for each more I/O supply pair.
      padIoPairSignals ? null,
      # Chip revision in the rc1-n impId and the RCP chip ID word.
      revision ? null,
      bootProgram ? null,
      ...
    }@args:

    assert lib.assertMsg (builtins.all (
      c:
      builtins.elem c [
        "rc1-n"
        "rc1-mi"
        "rc1-s"
        "rc1-ma"
        "rc1-f"
      ]
    ) cores) "river-ip: cores must each be one of [rc1-n, rc1-mi, rc1-s, rc1-ma, rc1-f]";
    assert lib.assertMsg (builtins.elem interconnect [
      "wishbone"
      "axi"
      "tilelink"
    ]) "river-ip: interconnect must be one of [wishbone, axi, tilelink], got ${interconnect}";
    assert lib.assertMsg (!(clocks ? sys)) "river-ip: set the system clock with clockFreq";
    assert lib.assertMsg (
      clocks == { } || clocks ? bus
    ) "river-ip: clocks needs a bus entry, it replaces clockFreq";

    let
      cliArgs = lib.cli.toCommandLineShellGNU { } (
        {
          name = socName;
          inherit interconnect;
          osc-freq = oscFreq;
        }
        // lib.optionalAttrs (clocks == { }) { clock-freq = clockFreq; }
      );

      coreFlags = lib.concatMapStringsSep " " (c: "--core ${c}") cores;
      clockFlag =
        n:
        let
          c = clocks.${n};
          parts =
            if builtins.isAttrs c then
              (
                if c ? freq then
                  [ "freq=${toString c.freq}" ]
                else
                  [ "from=${c.from}" ]
                  ++ lib.optional (c ? mul) "mul=${toString c.mul}"
                  ++ lib.optional (c ? div) "div=${toString c.div}"
              )
              ++ lib.optional (c.gate or false) "gate"
              ++ lib.optional (c.alwaysOn or false) "always-on"
            else
              [ "freq=${toString c}" ];
        in
        "--clock " + lib.escapeShellArg "${n}:${lib.concatStringsSep "," parts}";
      clockFlags = lib.concatMapStringsSep " " clockFlag (builtins.attrNames clocks);
      # Memory regions are devices in the genip device grammar
      # [name=]type:addr:size[:key=val,...], passed first and each via --device.
      memoryFlags = lib.concatMapStringsSep " " (m: "--device ${lib.escapeShellArg m}") memories;
      deviceFlags = lib.concatMapStringsSep " " (d: "--device ${lib.escapeShellArg d}") devices;
      targetFlag = lib.optionalString (target != null) "--target ${target}";
      boardFlag = lib.optionalString (board != null) "--board ${board}";
      pdkRootFlag = lib.optionalString (pdkRoot != null) "--pdk-root ${pdkRoot}";
      # Quote each pin: a spec may carry a space-separated IOSTANDARD/attr
      # (e.g. "clk=R2 SSTL135"), which must reach genip as ONE --pin argument.
      pinFlags = lib.concatMapStringsSep " " (p: "--pin '${p}'") pins;
      padFlags = lib.concatMapStringsSep " " (p: "--pad ${lib.escapeShellArg p}") pads;
      fabSlotFlag = lib.optionalString (fabSlot != null) "--fab-slot ${lib.escapeShellArg fabSlot}";
      padIoPairFlag = lib.optionalString (
        padIoPairSignals != null
      ) "--pad-io-pair-signals ${toString padIoPairSignals}";
      revisionFlag = lib.optionalString (revision != null) "--revision ${toString revision}";
      bootProgramFlag = lib.optionalString (bootProgram != null) "--boot-program ${bootProgram}";
    in
    builtins.removeAttrs args [
      "socName"
      "cores"
      "interconnect"
      "clockFreq"
      "clocks"
      "oscFreq"
      "memories"
      "devices"
      "target"
      "board"
      "pdkRoot"
      "pins"
      "pads"
      "padIoPairSignals"
      "fabSlot"
      "revision"
      "bootProgram"
    ]
    // {
      inherit name version;

      dontUnpack = true;
      dontConfigure = true;

      nativeBuildInputs = (args.nativeBuildInputs or [ ]) ++ [
        river-hdl
      ];

      buildPhase = ''
        runHook preBuild
        river-genip ${cliArgs} ${coreFlags} ${clockFlags} ${memoryFlags} ${deviceFlags} ${targetFlag} ${boardFlag} ${pdkRootFlag} ${pinFlags} ${padFlags} ${padIoPairFlag} ${fabSlotFlag} ${revisionFlag} ${bootProgramFlag} --build-version ${lib.escapeShellArg version} --build-path "$out" --output "$out"
        runHook postBuild
      '';

      dontInstall = true;

      passthru = {
        inherit
          socName
          cores
          interconnect
          clockFreq
          clocks
          memories
          devices
          target
          pins
          ;
        shell = mkShell {
          name = "river-${socName}-shell";
          packages = [
            river-hdl
            yosys
            nextpnr
            surfer
          ];
        };
      }
      // (args.passthru or { });
    };
}
