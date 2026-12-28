# The PureDarwin riscv64 boot kernel collection for a River SoC: the virt
# kexts without virtio and PCI, plus the Harbor kexts.
{
  pkgs,
  puredarwin,
  harborKexts,
  system,
  extraKexts ? [ ],
}:
let
  pd = puredarwin.legacyPackages.${system}.kernel;
  kexts = pkgs.symlinkJoin {
    name = "puredarwin-river-kexts";
    paths = [
      pd.kexts-riscv64
      harborKexts
    ];
  };
  # The order is the load order, dependencies first.
  kextNames = [
    "corecrypto.kext"
    "pthread.kext"
    "amfi.kext"
    "Sandbox.kext"
    "PDRiscvPlatformExpert.kext"
    "IOStorageFamily.kext"
    "HarborSdio.kext"
    "IOPCIFamily.kext"
    "IOGraphicsFamily.kext"
    "HarborDisplay.kext"
    "ext4.kext"
    "AppleFileSystemDriver.kext"
    "Ext4FileSystemDriver.kext"
    "msdosfs.kext"
    "IOHIDFamily.kext"
    "IONetworkingFamily.kext"
    "HarborEthernet.kext"
    "PDWatchdog.kext"
    # HarborI2C and HarborSPI wait for the I2C and SPI families on riscv64.
    "HarborGPIO.kext"
    "HarborTemp.kext"
    "HarborWatchdog.kext"
  ]
  ++ extraKexts;
in
pkgs.callPackage "${puredarwin}/nix/pkgs/toolchain/kc-riscv64.nix" {
  kcTools = puredarwin.inputs.kc-tools.packages.${system}.default;
  kernel = pd.kernel-riscv64-virt-debug;
  kernelSource = puredarwin;
  inherit kexts kextNames;
  variant = "river-debug";
}
