# A small benchmark for the SD card images. It uses the shell and the tools
# of the image, because a second copy of them costs memory on a small board.
{ pkgs }:
pkgs.writeTextFile {
  name = "river-bench";
  executable = true;
  destination = "/bin/river-bench";
  text = builtins.readFile ./river-bench.sh;
}
