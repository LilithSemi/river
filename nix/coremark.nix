# CoreMark for the SD card images. It finds its own iteration count for a
# run of 10 seconds or more.
{ pkgs }:
pkgs.stdenv.mkDerivation {
  pname = "coremark";
  version = "1.01-unstable-2026";

  src = pkgs.fetchFromGitHub {
    owner = "eembc";
    repo = "coremark";
    rev = "1f483d5b8316753a742cbf5590caf5bd0a4e4777";
    hash = "sha256-QNYMReTx9w+kwTWxizj34McZNE2sbIqJRmUcYn48+T0=";
  };

  # The makefile also runs the program, which a cross build cannot do.
  buildPhase = ''
    runHook preBuild
    make PORT_DIR=linux CC=$CC ITERATIONS=0 XCFLAGS="-DPERFORMANCE_RUN=1" compile
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    install -Dm755 coremark.exe $out/bin/coremark-bin
    # With no argument the program times a short run to find its iteration
    # count. A first run of one iteration brings the program into memory, so
    # that run times the processor and not the storage.
    {
      echo '#!/bin/sh'
      echo 'if [ $# -eq 0 ]; then '"$out"'/bin/coremark-bin 0 0 0x66 1 > /dev/null; fi'
      echo 'exec '"$out"'/bin/coremark-bin "$@"'
    } > $out/bin/coremark
    chmod 755 $out/bin/coremark
    runHook postInstall
  '';
}
