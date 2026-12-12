# finix makes the setuid wrappers at boot with four programs for each wrapper,
# and on a River core that costs about 40 seconds. This module copies the
# wrapper binaries from the store in one step and sets the owners and modes
# once for each distinct value. The result is the same as the finix script.
finix:
args@{
  config,
  lib,
  pkgs,
  ...
}:
let
  orig = import "${finix}/modules/security/wrappers/default.nix" args;
  task = orig.config.finit.tasks.suid-sgid-wrappers;
  parent = dirOf config.security.wrapperDir;

  # Reads the finix script and writes the wrapper binaries and a boot script.
  # A wrapper line of that script has one of these forms:
  #   cp SOURCE "$wrapperDir/NAME"
  #   chown OWNER "$wrapperDir/NAME"
  #   chmod "MODE" "$wrapperDir/NAME"
  # The chmod 0000 lines go to one command for all wrappers.
  fast = pkgs.buildPackages.runCommand "suid-sgid-wrappers-fast" { } ''
    mkdir -p $out/wrappers
    src=${task.command}
    grep -q 'security-wrapper' $src
    # A wrapper with capabilities needs setcap, which this copy does not do.
    ! grep -q setcap $src
    while read -r cmd a b; do
      name=''${b#\"\$wrapperDir/}
      name=''${name%\"}
      case "$cmd $a" in
      "cp "*) cp "$a" "$out/wrappers/$name" ;;
      "chown "*) echo "$a $name" >> owners ;;
      "chmod 0000") ;;
      "chmod \""*) echo "''${a//\"/} $name" >> modes ;;
      esac
    done < <(grep '"\$wrapperDir/' $src)
    d=${parent}/wrappers.boot
    {
      echo '#!${pkgs.runtimeShell}'
      echo 'set -e'
      echo '[ -e ${config.security.wrapperDir} ] && exit 0'
      echo 'chmod 755 ${parent}'
      echo "cp -r $out/wrappers $d"
      echo "chmod 0000 $d/*"
      sort owners | awk -v d=$d '{ f[$1] = f[$1] " " d "/" $2 } END { for (o in f) print "chown " o f[o] }'
      sort modes | awk -v d=$d '{ f[$1] = f[$1] " " d "/" $2 } END { for (m in f) print "chmod " m f[m] }'
      echo "chmod a+rx $d"
      echo "ln -s $d ${config.security.wrapperDir}"
    } > $out/boot.sh
    chmod +x $out/boot.sh
  '';
in
{
  disabledModules = [ "${finix}/modules/security/wrappers" ];
  inherit (orig) options;
  config = orig.config // {
    finit.tasks.suid-sgid-wrappers = task // {
      command = "${fast}/boot.sh";
      # The wrappers stay in a tmpfs, so one run at boot is sufficient.
      runlevel = "S";
    };
  };
}
