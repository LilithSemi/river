# Returns a kernelPatch that adds the Geyser driver as drivers/misc/geyser,
# with the steps of the Geyser kmod README. The patch is made against the
# drivers/misc/Kconfig and drivers/misc/Makefile of src. The driver needs
# the LED class options of kernel.nix.
{
  lib,
  runCommand,
}:
{ geyser, src }:
{
  name = "geyser-driver";
  patch = runCommand "geyser-driver.patch" { } ''
    mkdir -p a/drivers/misc
    tar -xf ${src} -C a --strip-components=1 --wildcards \
      '*/drivers/misc/Kconfig' '*/drivers/misc/Makefile'
    chmod -R u+w a
    cp -r a b
    mkdir b/drivers/misc/geyser
    cp ${geyser}/kmod/{Kconfig,Makefile,*.c,*.h} b/drivers/misc/geyser/
    # The source line goes before the last endmenu of the file.
    awk -v n="$(grep -c '^endmenu' b/drivers/misc/Kconfig)" '
      /^endmenu/ && ++seen == n { print "source \"drivers/misc/geyser/Kconfig\"" }
      { print }
    ' a/drivers/misc/Kconfig >b/drivers/misc/Kconfig
    echo 'obj-$(CONFIG_GEYSER) += geyser/' >>b/drivers/misc/Makefile
    find a b -exec touch -h -d @1 {} +
    diff -urN a b >$out && exit 1
    [ $? -eq 1 ]
  '';
  structuredExtraConfig = {
    GEYSER = lib.kernel.yes;
    GEYSER_PLATFORM = lib.kernel.yes;
  };
}
