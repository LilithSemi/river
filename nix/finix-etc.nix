# The /etc setup of finix starts several programs for each entry, and on a
# River core that costs minutes. The image has /etc built in, so the setup runs
# only when /etc/static points at a different tree.
finix:
args@{
  config,
  lib,
  pkgs,
  ...
}:
let
  orig = import "${finix}/modules/environment/etc/default.nix" args;
  setup = orig.config.system.activation.scripts.etc;
  etc = lib.head (builtins.match ".* ([^ ]+-etc/etc)[[:space:]]*" setup.text);
in
{
  disabledModules = [ "${finix}/modules/environment/etc" ];
  inherit (orig) options;
  config = orig.config // {
    system.activation.scripts.etc = setup // {
      text = ''
        if [ ! /etc/static -ef ${etc} ]; then
        ${setup.text}
        fi
      '';
    };
  };
}
