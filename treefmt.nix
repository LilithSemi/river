{ pkgs, ... }:
{
  projectRootFile = "flake.nix";

  programs = {
    dart-format.enable = true;
    nixfmt.enable = true;
  };

  # The check runs with no .dart_tool, so give dart format the language
  # version of the workspace.
  settings.formatter.dart-format.options = [ "--language-version=3.11" ];
}
