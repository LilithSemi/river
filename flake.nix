{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs";
    flake-parts = {
      url = "github:hercules-ci/flake-parts";
      inputs.nixpkgs-lib.follows = "nixpkgs";
    };
    flakever.url = "github:numinit/flakever";
    treefmt-nix = {
      url = "github:numtide/treefmt-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    asix = {
      url = "git+https://git.lilithsemi.com/LilithSemi/asix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    openxc7.url = "github:openXC7/toolchain-nix";
    finix.url = "github:finix-community/finix";
    puredarwin = {
      url = "git+https://github.com/PureDarwin/PureDarwin?shallow=1&submodules=1";
      # PureDarwin gives these two as paths in its own tree, and a lock
      # resolves them in this tree, so CI cannot find them.
      inputs.corecrypto-src = {
        url = "github:Vali0004/corecrypto/4188956490b8a85cf5163ffc22c0e58b12f519b5";
        flake = false;
      };
      inputs.pd-sb-key = {
        url = "github:PureDarwin/PureDarwin/88ed6a6069b28f8f06aabf3e61f2d757389d65d1?dir=nix/secureboot/no-key";
        flake = false;
      };
    };
    weir = {
      url = "git+https://git.lilithsemi.com/LilithSemi/weir";
      inputs = {
        nixpkgs.follows = "nixpkgs";
        flake-parts.follows = "flake-parts";
        flakever.follows = "flakever";
        treefmt-nix.follows = "treefmt-nix";
      };
    };
    harbor = {
      url = "git+https://git.lilithsemi.com/LilithSemi/harbor?ref=feat/update-rohd";
      inputs = {
        nixpkgs.follows = "nixpkgs";
        pure-darwin.follows = "puredarwin";
        flakever.follows = "flakever";
        treefmt-nix.follows = "treefmt-nix";
      };
    };
    # The Geyser kmod source for the kernel. The rev is the Geyser pin of
    # packages/river_hdl/pubspec.yaml.
    geyser = {
      url = "git+https://git.lilithsemi.com/LilithSemi/geyser?rev=8928f85a40cc51701e0ae2183dfbada3553f16af";
      flake = false;
    };
    mixos = {
      url = "git+https://codeberg.org/jmbaur/mixos";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      flake-parts,
      flakever,
      treefmt-nix,
      weir,
      harbor,
      ...
    }@inputs:
    let
      pubspecVersion =
        let
          matched = builtins.match ".*\nversion: ([^\n]+)\n.*" (builtins.readFile ./pubspec.yaml);
        in
        if matched == null then throw "pubspec.yaml has no version" else builtins.head matched;
      flakeverConfig = flakever.lib.mkFlakever {
        inherit inputs;

        digits = [
          0
          1
          0
        ];
      };
      # The Dart pin and the kernel source pin of Geyser must be one revision.
      geyserPin =
        (builtins.fromJSON (builtins.readFile ./pubspec.lock.json)).packages.geyser.description.resolved-ref;
    in
    assert inputs.geyser.rev == geyserPin
      || throw "the geyser input is ${inputs.geyser.rev} and pubspec.lock.json pins ${geyserPin}";
    flake-parts.lib.mkFlake { inherit inputs; } {
      imports = [
        inputs.flake-parts.flakeModules.easyOverlay
        inputs.treefmt-nix.flakeModule
      ];

      flake = {
        # Only a version that ends in -unstable gets the date and revision. A
        # release version comes out as written.
        versionTemplate =
          if builtins.match ".*-unstable" pubspecVersion != null then
            "${pubspecVersion}-<lastModifiedDate>-<rev>"
          else
            pubspecVersion;
        nixosModules.default = ./nix/module.nix;
      };

      systems = [
        "aarch64-linux"
        "aarch64-darwin"
      ];

      perSystem =
        {
          system,
          pkgs,
          inputs',
          ...
        }:
        let
          inherit (pkgs) lib;

          inherit (pkgs) buildDartApplication;

          riscv-formal-src = pkgs.fetchFromGitHub {
            owner = "YosysHQ";
            repo = "riscv-formal";
            rev = "c992aa61fdfe0846c5ed90324c596202a1c69b76";
            hash = "sha256-Si+kYB1RsscguKu0WcUxrp/haupWxe5kWTq/8ARktyU=";
          };

          inherit (import ./nix/common-dart.nix lib)
            pubspecLock
            gitHashes
            ;

          buildDartTest =
            args:
            (buildDartApplication (
              args
              // {
                pname = "${args.pname}-tests";

                nativeBuildInputs = (args.nativeBuildInputs or [ ]) ++ [
                  pkgs.lcov
                ];

                buildPhase = ''
                  runHook preBuild
                  mkdir -p $out $out/coverage

                  dart --old_gen_heap_size=40960 --packages=.dart_tool/package_config.json --pause-isolates-on-exit --disable-service-auth-codes --enable-vm-service=8181 $(packagePath test)/bin/test.dart $packageRoot --file-reporter=json:$out/report.json -r expanded &

                  packageRun coverage -e collect_coverage --wait-paused --uri=http://127.0.0.1:8181/ -o $out/coverage/report.json --resume-isolates --scope-output=${args.pname}
                  packageRun coverage -e format_coverage --packages=.dart_tool/package_config.json --lcov -i $out/coverage/report.json -o $out/coverage/lcov.info

                  if [[ -s $out/coverage/lcov.info ]]; then
                    genhtml -o $out/coverage/html $out/coverage/lcov.info
                  fi

                  runHook postBuild
                '';

                dontInstall = true;
              }
            )).overrideAttrs
              { outputs = [ "out" ]; };
        in
        {
          _module.args.pkgs = import inputs.nixpkgs {
            inherit system;
            overlays = [
              inputs.asix.overlays.default
              inputs.weir.overlays.default
              inputs.harbor.overlays.default
              self.overlays.default
            ];
          };

          treefmt.programs = {
            dart-format.enable = true;
            nixfmt.enable = true;
          };

          # PDKs (sky130-pdk, gf180mcu-pdk) come from asix's overlay, applied
          # above in _module.args.pkgs.
          overlayAttrs = {
            flakever = flakeverConfig;
            river-hdl = pkgs.callPackage ./pkgs/river-hdl {
              # openXC7 Xilinx toolchain: mkFpga uses it for spartan7 targets.
              # The chipdb/nextpnr/prjxray come from the flake's per-system
              # packages; the python deps for prjxray's fasm2frames come from
              # openXC7's own pinned nixpkgs (a consistent 3.12 set).
              openxc7 = inputs'.openxc7.packages;
              openxc7Nixpkgs = inputs.openxc7.inputs.nixpkgs.legacyPackages.${system};
            };
          };

          checks = {
            formatting = (inputs.treefmt-nix.lib.evalModule pkgs ./treefmt.nix).config.build.check self;
          }
          // lib.mapAttrs' (name: lib.nameValuePair "${name}-tests") (
            lib.genAttrs
              [
                "bintools"
                "river"
                "river_adl"
                "river_emulator"
                "river_hdl"
              ]
              (
                pname:
                buildDartTest {
                  inherit
                    pname
                    pubspecLock
                    gitHashes
                    ;
                  inherit (pkgs.flakever) version;

                  src = ./.;
                  packageRoot = "packages/${pname}";
                }
              )
          );

          packages =
            let
              devices = import ./devices.nix {
                inherit (pkgs) river-hdl;
                sky130-pdk = pkgs.sky130-pdk or null;
                gf180mcu-pdk = pkgs.gf180mcu-pdk or null;
                asix = pkgs.asix or null;
              };

              fpgaVendors = [
                "ecp5"
                "ice40"
                "spartan7"
              ];
              asicVendors = [
                "sky130"
                "gf180mcu"
              ];

              targetVendor =
                ip:
                let
                  parts = lib.splitString ":" (ip.target or "");
                in
                if parts != [ ] then builtins.head parts else null;

              isFpga = ip: builtins.elem (targetVendor ip) fpgaVendors;
              isAsic = ip: builtins.elem (targetVendor ip) asicVendors;

              # NixOS-capable: stock riscv64 userspace is rv64gc (lp64d), so the
              # SoC needs a hardware-FPU core. The in-order rc1-f "full" core and
              # the out-of-order rc1-ma "macro" (rc1-f-class ISA, OoO) both have
              # F/D; creek's rc1-s / stream's rc1-n SIGILL in userspace.
              nixosCores = [
                "rc1-f"
                "rc1-ma"
              ];
              isNixosCapable = ip: lib.any (c: builtins.elem c nixosCores) (ip.cores or [ ]);

              # A GPT+ESP+ext4 SD image of a NixOS system for this SoC, boot-through
              # Weir (see nix/nixos-sdcard.nix). Cross-compiled to riscv64 from the
              # build host. The hardware.river module supplies the firmware + the
              # harbor-kmod driver package.
              mkNixosSdcard =
                name: ip:
                (inputs.nixpkgs.lib.nixosSystem {
                  modules = [
                    ./nix/module.nix
                    ./nix/nixos-sdcard.nix
                    {
                      hardware.river = {
                        enable = true;
                        ipPackage = ip;
                      };
                      nixpkgs.hostPlatform = "riscv64-linux";
                      nixpkgs.buildPlatform = system;
                      # module.nix needs the Weir firmware + harbor-kmod driver.
                      nixpkgs.overlays = [
                        inputs.harbor.overlays.default
                        inputs.weir.overlays.default
                      ];
                    }
                  ];
                }).config.system.build.image;

              # The same SD image layout with a finix userspace: finit is PID 1
              # and there is no systemd in the root file system (see
              # nix/finix-sdcard.nix). finix takes a package set as an option.
              mkFinixSdcard =
                name: ip:
                (inputs.finix.lib.finixSystem {
                  inherit (inputs.nixpkgs) lib;
                  modules = [
                    ./nix/module.nix
                    ./nix/finix-sdcard.nix
                    {
                      _module.args = {
                        inherit (inputs) geyser harbor;
                      };
                    }
                    inputs.finix.nixosModules.mdevd
                    (import ./nix/finix-etc.nix inputs.finix)
                    (import ./nix/finix-wrappers.nix inputs.finix)
                    {
                      hardware.river = {
                        enable = true;
                        ipPackage = ip;
                      };
                      networking.hostName = name;
                      nixpkgs.pkgs = import inputs.nixpkgs {
                        localSystem = system;
                        crossSystem = "riscv64-linux";
                        overlays = [
                          inputs.harbor.overlays.default
                          inputs.weir.overlays.default
                          (import ./nix/finix-overlay.nix inputs.finix.overlays.without-systemd)
                        ];
                      };
                    }
                  ];
                }).config.system.build.image;

              # The same SD image with a MixOS userspace (see
              # nix/mixos-sdcard.nix). MixOS runs from its initrd, so the image
              # has only the ESP.
              mkMixosSdcard =
                name:
                (inputs.mixos.lib.mixosSystem {
                  modules = [
                    (import ./nix/mixos-sdcard.nix { inherit name; })
                    {
                      nixpkgs.pkgs = import inputs.nixpkgs {
                        localSystem = system;
                        crossSystem = "riscv64-linux";
                        overlays = [
                          inputs.harbor.overlays.default
                          # A static busybox keeps glibc out of the initrd. Static
                          # glibc code has store paths in its strings, so remove
                          # all references from the binary.
                          (final: prev: {
                            busybox =
                              if final.stdenv.hostPlatform.isRiscV then
                                (prev.busybox.override { enableStatic = true; }).overrideAttrs (old: {
                                  nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ [ final.buildPackages.nukeReferences ];
                                  postFixup = (old.postFixup or "") + ''
                                    nuke-refs $out/bin/busybox
                                  '';
                                })
                              else
                                prev.busybox;
                          })
                        ];
                      };
                    }
                  ];
                }).config.system.build.image;

              mkPuredarwinKc = import ./nix/puredarwin-kc.nix {
                inherit pkgs system;
                puredarwin = inputs.puredarwin;
                harborKexts = inputs.harbor.packages.${system}.harbor-kexts-riscv64;
              };

              # PureDarwin riscv64 on the same SD card boot chain. Weir boots
              # the xnu-loader Image.
              mkPuredarwinSdcard =
                name: ip:
                import ./nix/puredarwin-sdcard.nix {
                  inherit pkgs;
                  baseImage = inputs.puredarwin.packages.${system}.image-riscv64-virt-minimal;
                  loader = inputs.puredarwin.inputs.xnu-loader.packages.${system}.kernel-riscv64;
                  initrd = import ./nix/puredarwin-initrd.nix {
                    inherit pkgs;
                    kc = mkPuredarwinKc;
                    bootArgs = "-v debug=0x14e serial=3 keepsyms=1 wdt=-1 fill=0 -s boot-uuid=6F1C2B8E-4D3A-4E5F-9A7B-1C2D3E4F5A6B";
                  };
                };

              mkAsic = import ./pkgs/river-asic { inherit (pkgs) asix; };

              mkDatasheet = pkgs.callPackage ./nix/datasheet.nix { };

              mkDevicePackages =
                name: cfg:
                let
                  inherit (cfg) ip;
                in
                {
                  "${name}" = ip;
                  "${name}-datasheet" = mkDatasheet name ip;
                }
                // lib.optionalAttrs (isFpga ip && !lib.hasSuffix "-vivado" name) {
                  "${name}-bitstream" = pkgs.river-hdl.mkFpga {
                    inherit ip;
                    placer = cfg.placer or "heap";
                    seed = cfg.seed or 2;
                    routerSettings = cfg.routerSettings or { };
                  };
                }
                // lib.optionalAttrs (isFpga ip && isNixosCapable ip) {
                  "${name}-mixos-sdcard" = mkMixosSdcard name;
                  "${name}-nixos-sdcard" = mkNixosSdcard name ip;
                  "${name}-finix-sdcard" = mkFinixSdcard name ip;
                  "${name}-puredarwin-sdcard" = mkPuredarwinSdcard name ip;
                }
                // lib.optionalAttrs (isAsic ip) {
                  "${name}-asic" = mkAsic (
                    {
                      inherit ip;
                      inherit (cfg) topCell pdk clockPeriodNs;
                    }
                    // lib.optionalAttrs (cfg ? clockPort) { inherit (cfg) clockPort; }
                    // lib.optionalAttrs (cfg ? fab) { inherit (cfg) fab fabSlot; }
                  );
                };
            in
            {
              default = pkgs.river-hdl;
              hdl = pkgs.river-hdl;
              riverctl = pkgs.callPackage ./pkgs/riverctl { };
              emulator = buildDartApplication {
                pname = "river-emulator";
                inherit pubspecLock gitHashes;
                inherit (pkgs.flakever) version;

                src = ./.;
                packageRoot = "packages/river_emulator";

                dartEntryPoints."bin/river-emulator" = "packages/river_emulator/bin/river_emulator.dart";

                preBuild = ''
                  mkdir -p bin
                '';
              };

              # The HDL simulator, exposing the core over an OpenOCD
              # remote_bitbang JTAG server (`--remote-bitbang`) so Heimdall can
              # drive the real RTL the same way it drives silicon. `jtag-probe`
              # is a lightweight bitbang client for smoke-testing the server.
              sim = buildDartApplication {
                pname = "river-sim";
                inherit pubspecLock gitHashes;
                inherit (pkgs.flakever) version;

                src = ./.;
                packageRoot = "packages/river_hdl";

                dartEntryPoints = {
                  "bin/river-sim" = "packages/river_hdl/bin/river_sim.dart";
                };

                preBuild = ''
                  mkdir -p bin
                '';
              };

              inherit riscv-formal-src;
            }
            // lib.foldl' (acc: name: acc // mkDevicePackages name devices.${name}) { } (
              builtins.attrNames devices
            );

          devShells.default = pkgs.mkShell {
            packages = with pkgs; [
              yq
              dart
              yosys
              nextpnr
              surfer
              # Logic-analyzer capture for the DSLogic U3Pro32 (tier-3 DDR LA).
              # sigrok-cli = headless/scriptable on aarch64; pulseview = GUI.
              # DSLogic uses libsigrok's dreamsourcelab-dslogic driver.
              sigrok-cli
              pulseview
              pkgsCross.riscv32-embedded.stdenv.cc
              pkgsCross.riscv64-embedded.stdenv.cc
            ];
          };

          # Formal verification tools. RISCV_FORMAL points at the pinned checks.
          devShells.formal = pkgs.mkShell {
            packages = with pkgs; [
              dart
              yosys
              sby
              bitwuzla
              yices
              spike
              sail-riscv
              mcy
              python3
              gnumake
              pkgsCross.riscv64-embedded.stdenv.cc
            ];
            RISCV_FORMAL = "${riscv-formal-src}";
          };

          legacyPackages = pkgs;
        };
    };
}
