# Package changes for the finix image. They apply to the riscv64 packages only,
# so that build host tools still come from the binary cache.
finixOverlay: final: prev:
let
  # The skaware builder passes the pkg-config name with no target prefix, and a
  # cross build has only the prefixed name.
  crossPkgConfig =
    pkg:
    pkg.overrideAttrs (old: {
      configureFlags = old.configureFlags ++ [
        "--with-pkgconfig=${prev.stdenv.cc.targetPrefix}pkg-config"
      ];
    });
in
prev.lib.optionalAttrs prev.stdenv.hostPlatform.isRiscV (
  finixOverlay final prev
  // {
    # The execlineb wrapper build has the same bare name in its commands.
    execline = (crossPkgConfig prev.execline).overrideAttrs (old: {
      postInstall = builtins.replaceStrings [ "$(pkg-config " ] [ "$($PKG_CONFIG " ] old.postInstall;
    });
    mdevd = crossPkgConfig prev.mdevd;
    # The valgrind configure runs a test program, which a cross build cannot do.
    libdrm = prev.libdrm.override { withValgrind = false; };
    # meson finds the linker and objcopy with no target prefix, and builds a
    # selftest for the build machine. The local riscv64 linker script does not
    # match the gnu-efi 4 crt0, so keep the system one (fwupd-efi issue 232).
    fwupd-efi = prev.fwupd-efi.overrideAttrs (old: {
      depsBuildBuild = (old.depsBuildBuild or [ ]) ++ [ prev.buildPackages.stdenv.cc ];
      postPatch = (old.postPatch or "") + ''
        substituteInPlace meson.build \
          --replace-fail "find_program(cc.get_linker_id())" "find_program('${prev.stdenv.cc.targetPrefix}' + cc.get_linker_id())" \
          --replace-fail "find_program('objcopy')" "find_program('${prev.stdenv.cc.targetPrefix}objcopy')"
        substituteInPlace efi/meson.build \
          --replace-fail "efi_ldsdir = join_paths(meson.current_source_dir(), 'lds')" "" \
          --replace-fail "arch_lds = 'elf_@0@@1@_efi.lds'.format(gnu_efi_arch, lds_os)" "" \
          --replace-fail "'-fexceptions'," "'-fno-exceptions',"
      '';
    });
  }
)
