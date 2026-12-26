# The PureDarwin virt minimal image with the xnu-loader Image and its initrd in
# the ESP. Weir boots \EFI\BOOT\Image when the ESP has no BOOTRISCV64.EFI.
{
  pkgs,
  baseImage,
  loader,
  initrd,
}:
pkgs.runCommand "puredarwin-sdcard"
  {
    nativeBuildInputs = [
      pkgs.mtools
      pkgs.util-linux
      pkgs.jq
    ];
    passthru = { inherit initrd loader; };
  }
  ''
    mkdir -p "$out"
    img="$out/puredarwin-sdcard.img"
    cp --sparse=always ${baseImage}/puredarwin-riscv64-virt-minimal.img "$img"
    chmod u+w "$img"
    esp=$(sfdisk -J "$img" | jq '.partitiontable.partitions[] | select(.type == "C12A7328-F81F-11D2-BA4B-00A0C93EC93B") | .start')
    test -n "$esp"
    at="$img@@$((esp * 512))"
    mmd -i "$at" -D s ::/EFI ::/EFI/BOOT 2>/dev/null || true
    mdel -i "$at" ::/EFI/BOOT/BOOTRISCV64.EFI 2>/dev/null || true
    mcopy -i "$at" -o ${loader}/boot/xnu-loader.Image ::/EFI/BOOT/Image
    mcopy -i "$at" -o ${initrd}/initrd.cpio ::/EFI/BOOT/initrd
  ''
