# The PDF manual of one SoC, from the Typst pages that genip writes into the
# IP tree.
{
  runCommand,
  typst,
  liberation_ttf,
  dejavu_fonts,
}:
name: ip:
runCommand "${name}-datasheet"
  {
    nativeBuildInputs = [ typst ];
    TYPST_FONT_PATHS = "${liberation_ttf}/share/fonts:${dejavu_fonts}/share/fonts";
  }
  ''
    dts=$(echo ${ip}/*.dts)
    soc=$(basename "$dts" .dts)
    mkdir -p $out
    typst compile --ignore-system-fonts ${ip}/share/doc/$soc.typ $out/${name}.pdf
  ''
