# The benchmark programs of the SD card images.
{ pkgs }:
[
  (import ./river-bench.nix { inherit pkgs; })
  (import ./coremark.nix { inherit pkgs; })
  (import ./embench.nix { inherit pkgs; })
]
