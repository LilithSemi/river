{
  lib,
  stdenvNoCC,
  zig,
}:

stdenvNoCC.mkDerivation {
  pname = "riverctl";
  version = "0.1.0-unstable";

  src = lib.fileset.toSource {
    root = ../../packages/riverctl;
    fileset = lib.fileset.unions [
      ../../packages/riverctl/build.zig
      ../../packages/riverctl/build.zig.zon
      ../../packages/riverctl/src
    ];
  };

  nativeBuildInputs = [ zig.hook ];

  doCheck = true;

  meta = {
    description = "Host tool for the River Control Protocol";
    license = lib.licenses.asl20;
    mainProgram = "riverctl";
    platforms = lib.platforms.linux;
  };
}
