# fastfetch with no optional libraries. The full build pulls desktop stacks
# such as EFL and libadwaita into the cross build of the SD card images.
{ pkgs }:
pkgs.fastfetch-unwrapped.overrideAttrs {
  buildInputs = [ pkgs.yyjson ];
}
