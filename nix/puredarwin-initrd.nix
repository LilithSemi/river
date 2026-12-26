# xnu-loader reads the kernel collection and the boot-args from its initrd.
{
  pkgs,
  kc,
  bootArgs,
}:
pkgs.runCommand "puredarwin-river-initrd" { nativeBuildInputs = [ pkgs.cpio ]; } ''
  mkdir -p root/EFI/BOOT "$out"
  cp ${kc}/kernel root/EFI/BOOT/kernel
  printf '%s' ${pkgs.lib.escapeShellArg bootArgs} > root/EFI/BOOT/boot-args.txt
  (cd root && find EFI | sort | cpio -o -H newc --reproducible --quiet) > "$out/initrd.cpio"
''
