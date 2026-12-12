# The Embench IoT benchmarks as Linux programs, one for each benchmark, and
# the command `embench` that runs them all. Each program prints its name and
# the time of its work in milliseconds.
{ pkgs }:
pkgs.stdenv.mkDerivation {
  pname = "embench-iot";
  version = "2.0-unstable-2026";

  src = pkgs.fetchFromGitHub {
    owner = "embench";
    repo = "embench-iot";
    rev = "09c2ed8c3b7008c95d08b038de4a3f6dc103ed70";
    hash = "sha256-9AbsBIsDm/yyn1kC9nrhFBrrmH93JbSndtZDXuJAyrs=";
  };

  # The scale factor 1 is the work of the reference run divided by its clock
  # in MHz, so a time here compares with the reference time for 1 MHz.
  # Some sources have their own bool type, which C23 does not permit.
  buildPhase = ''
    runHook preBuild
    mkdir board
    cp ${./embench-board.c} board/boardsupport.c
    touch board/boardsupport.h
    for dir in src/*/; do
      name=$(basename $dir)
      $CC -O2 -std=gnu11 -DGLOBAL_SCALE_FACTOR=1 -DWARMUP_HEAT=1 \
        -DEMBENCH_NAME="\"$name\"" -Isupport -Iboard -I$dir \
        $dir*.c support/main.c support/beebsc.c board/boardsupport.c \
        -lm -o embench-$name
    done
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    mkdir -p $out/bin
    install -m755 embench-* $out/bin/
    {
      echo '#!/bin/sh'
      echo '# Runs each Embench program. A line is the name and the milliseconds.'
      echo 'for b in '"$(cd $out/bin && echo embench-*)"'; do'
      echo '  '"$out"'/bin/$b || echo "$b failed its check"'
      echo 'done'
    } > $out/bin/embench
    chmod 755 $out/bin/embench
    runHook postInstall
  '';
}
