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
  }
)
