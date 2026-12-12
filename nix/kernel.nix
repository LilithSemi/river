# Kernel settings that all Linux images for a River SoC share.
{ lib }:
let
  # Force a kernel option off, overriding the NixOS common-config default, and
  # tolerate kconfig keeping it on if something still selects it (so a stray
  # dependency never fails the build).
  off = lib.mkForce (lib.kernel.option lib.kernel.no);
in
{
  # This board boots to a serial root login off the SD and does nothing else, so
  # strip the kernel to that. Disable the big subsystems it has no hardware or use
  # for: display, sound, USB, wireless/Bluetooth, media, virtualisation, RDMA. The
  # RISC-V core + PLIC/CLINT timer + ns16550a serial + SPI + MMC/SD + ext4 +
  # initramfs (kept by the modules below and the in-tree defaults) still build.
  # NET core stays (systemd needs AF_UNIX/loopback); only the driver bloat goes.
  structuredExtraConfig = {
    DRM = off;
    # The firmware framebuffer of a board with a display, as /dev/fb0. It
    # comes from a simple-framebuffer node of the device tree or from the
    # graphics output protocol of the firmware. The console stays on the
    # serial port.
    FB = lib.mkForce lib.kernel.yes;
    FB_SIMPLE = lib.mkForce lib.kernel.yes;
    # The LED class, for the user LEDs of a board.
    NEW_LEDS = lib.mkForce lib.kernel.yes;
    LEDS_CLASS = lib.mkForce lib.kernel.yes;
    LEDS_CLASS_MULTICOLOR = lib.mkForce lib.kernel.yes;
    # A restart through a register that the device tree names.
    POWER_RESET = lib.mkForce lib.kernel.yes;
    POWER_RESET_SYSCON = lib.mkForce lib.kernel.yes;
    MFD_SYSCON = lib.mkForce lib.kernel.yes;
    # Reads and writes of device registers from a shell, for board work.
    DEVMEM = lib.mkForce lib.kernel.yes;
    STRICT_DEVMEM = lib.mkForce lib.kernel.no;
    FB_EFI = lib.mkForce (lib.kernel.option lib.kernel.yes);
    SYSFB_SIMPLEFB = lib.mkForce (lib.kernel.option lib.kernel.yes);
    SOUND = off; # no audio hardware
    USB_SUPPORT = off; # no USB on the delta bring-up
    WLAN = off; # no radios
    BT = off;
    NFC = off;
    MEDIA_SUPPORT = off; # no capture/tuner hardware
    VIRTUALIZATION = off; # not a hypervisor or KVM guest
    INFINIBAND = off; # no RDMA fabric
    CAN = off; # niche buses this board lacks
    HAMRADIO = off;
    # Drop DWARF debug info: it bloats every module (and the vmlinux), which
    # inflates the initrd and the on-SD closure. No effect on the stripped
    # Image, but a big cut to /lib/modules. Switch the debug-info CHOICE to
    # "none" (DEBUG_INFO is selected by it, so setting DEBUG_INFO=n alone
    # would be forced back on).
    DEBUG_INFO_NONE = lib.mkForce lib.kernel.yes;
    # nixpkgs sets DEBUG_INFO and a second entry of the same choice. Clear
    # the two settings, or the configuration step stops on a conflict.
    DEBUG_INFO_DWARF_TOOLCHAIN_DEFAULT = off;
    DEBUG_INFO = off;
    # River RC1 cores do NO unaligned access in hardware: every misaligned
    # load/store/AMO traps and is emulated (Weir in M-mode). The default
    # RISCV_PROBE_UNALIGNED_ACCESS benchmarks unaligned speed at boot by
    # hammering unaligned copies (check_unaligned_access), which on this core
    # is thousands of trap-and-emulate round trips and takes HOURS. Assume
    # emulated and skip the boot probe entirely.
    RISCV_EMULATED_UNALIGNED_ACCESS = lib.mkForce lib.kernel.yes;
    RISCV_PROBE_UNALIGNED_ACCESS = off;
    # Timer tick rate. The default 250 Hz gives the whole timer path 4 ms.
    # On this core that is far too little: the path is an interrupt entry, an
    # SBI round trip into M-mode firmware and back, timer processing,
    # softirqs and irqtime accounting, on an in-order core with no branch
    # prediction and a 256-byte L1 D-cache. Measured on hardware at 20 MHz,
    # mtimecmp fell 16 ms behind mtime and the kernel livelocked in a timer
    # interrupt storm, servicing ticks and never making forward progress.
    # 100 Hz gives 10 ms, which is 2.5x the budget for no hardware change.
    HZ_250 = off;
    HZ_100 = lib.mkForce lib.kernel.yes;
    HZ = lib.mkForce (lib.kernel.freeform "100");
    # Full dynticks does considerably more work per tick than NO_HZ_IDLE and
    # targets many-core low-latency systems. This is a single hart.
    NO_HZ_FULL = off;
    NO_HZ_IDLE = lib.mkForce lib.kernel.yes;

    # Boot work this board does not use. Each of these runs for minutes on
    # this core and holds PID 1, which the soft lockup and hung task
    # detectors then report.
    # Tracing builds an entry for every trace event at boot.
    FTRACE = off;
    KPROBES = off;
    UPROBE_EVENTS = off;
    # NixOS checks a signature on each module. The check needs the hash and
    # ECDSA code in the kernel image, so those options keep their defaults.
    # The security modules that NixOS turns on by default.
    SECURITY_LANDLOCK = off;
    SECURITY_YAMA = off;
    SECURITY_APPARMOR = off;
    SECURITY_SELINUX = off;
    IMA = off;
    KFENCE = off;
    # Buses and subsystems with no hardware behind them here.
    SCSI = off;
    ATA = off;
    IOMMU_SUPPORT = off;
    ETHERNET = off;
    MPTCP = off;
    XDP_SOCKETS = off;
    HUGETLBFS = off;
    TRANSPARENT_HUGEPAGE = off;
    NUMA = off;
    NET_9P = off;
    # The root is ext4 on the SD card and stage 1 loads only the host driver.
    MMC_BLOCK = lib.mkForce lib.kernel.yes;
    # As a module this holds the block driver to a module too.
    RPMB = off;
    EXT4_FS = lib.mkForce lib.kernel.yes;
    AUDIT = off;
    VT = off;

    # Each of these makes hundreds of device or sysfs nodes at boot.
    LEGACY_PTYS = off;
    SLUB_DEBUG = off;
    BLK_DEV_LOOP_MIN_COUNT = lib.mkForce (lib.kernel.freeform "0");
    SERIAL_8250_NR_UARTS = lib.mkForce (lib.kernel.freeform "1");
    SERIAL_8250_RUNTIME_UARTS = lib.mkForce (lib.kernel.freeform "1");

    # Hardening that adds work to each allocation, system call or stack
    # frame. This core cannot pay for it.
    INIT_ON_ALLOC_DEFAULT_ON = off;
    INIT_STACK_ALL_ZERO = off;
    INIT_STACK_NONE = lib.mkForce lib.kernel.yes;
    PAGE_POISONING = off;
    MEM_ALLOC_PROFILING = off;
    SLAB_FREELIST_HARDENED = off;
    SLAB_FREELIST_RANDOM = off;
    SHUFFLE_PAGE_ALLOCATOR = off;
    RANDOMIZE_KSTACK_OFFSET = off;
    HARDENED_USERCOPY = off;
    RCU_TRACE = off;
    # The firmware has no entropy source, so the kernel address would not
    # change, and the relocation pass at boot still runs.
    RANDOMIZE_BASE = off;

    # A console and a login through the firmware. It works when the UART
    # driver does not bind.
    NONPORTABLE = lib.mkForce lib.kernel.yes;
    HVC_RISCV_SBI = lib.mkForce lib.kernel.yes;

    # The boot flash is an MTD device. The character device is part of the
    # MTD core, and this parser reads the partitions from the device tree.
    MTD = lib.mkForce lib.kernel.yes;
    MTD_OF_PARTS = lib.mkForce lib.kernel.yes;
  };

  # More settings for a board with tens of megabytes of memory. They trade
  # speed and debug data for a kernel that fits.
  leanExtraConfig = {
    # The log buffer and its records are 5 MiB at the nixpkgs size.
    LOG_BUF_SHIFT = lib.mkForce (lib.kernel.freeform "14");
    KALLSYMS = off;
    # Space for one 260 byte certificate for each module. nixpkgs keeps room
    # for 12000 modules, which is 3 MiB of the image.
    SYSTEM_EXTRA_CERTIFICATE_SIZE = lib.mkForce (lib.kernel.freeform (toString (4096 * 260)));
    PRINTK_INDEX = off;
    IKCONFIG = off;
    DYNAMIC_DEBUG = off;
    DEBUG_BUGVERBOSE = off;
    CC_OPTIMIZE_FOR_PERFORMANCE = off;
    CC_OPTIMIZE_FOR_SIZE = lib.mkForce lib.kernel.yes;
    # One hart.
    SMP = off;
    # The firmware also gives the kernel a device tree, so a small board
    # boots from that and leaves out ACPI and the PCI code that ACPI needs.
    ACPI = off;
    PCI = off;
    # Subsystems that a busybox system on an SD card does not use.
    BPF_SYSCALL = off;
    CGROUPS = off;
    IPV6 = off;
    NETFILTER = off;
    NET_SCHED = off;
    XFRM_USER = off;
    BRIDGE = off;
    PERF_EVENTS = off;
    PROFILING = off;
    IO_URING = off;
    AIO = off;
    SWAP = off;
    HIBERNATION = off;
    KEXEC = off;
    KEXEC_FILE = off;
    CRASH_DUMP = off;
    BLK_DEV_INTEGRITY = off;
    BLK_DEV_MD = off;
    MD = off;
    INPUT = off;
    HID = off;
    SECURITY = off;
    # The sparse memory model allocates a 16 MiB table at boot for the
    # physical address range that Sv57 allows.
    SPARSEMEM_MANUAL = off;
    FLATMEM_MANUAL = lib.mkForce lib.kernel.yes;
    # With strict permissions each kernel section starts on a 2 MiB
    # boundary, which adds 8 MiB of gaps to the image.
    STRICT_KERNEL_RWX = off;
    STRICT_MODULE_RWX = off;
    # Drivers for the SoC families of other vendors.
    ARCH_ANDES = off;
    ARCH_ANLOGIC = off;
    ARCH_CANAAN = off;
    ARCH_ESWIN = off;
    ARCH_MICROCHIP = off;
    ARCH_SIFIVE = off;
    ARCH_SOPHGO = off;
    ARCH_SPACEMIT = off;
    ARCH_STARFIVE = off;
    ARCH_SUNXI = off;
    ARCH_TENSTORRENT = off;
    ARCH_THEAD = off;
    ARCH_ULTRARISC = off;
    ARCH_VIRT = off;
    # The Harbor flash port driver needs the MTD core only.
    MTD_BLOCK = off;
    MTD_SPI_NOR = off;
    REGULATOR = off;
    THERMAL = off;
    SUSPEND = off;
    PHYLIB = off;
    NETDEVICES = off;
    NFS_FS = off;
    NFSD = off;
    # MixOS compresses its store image with the first of LZMA, Zstandard
    # and DEFLATE that the kernel has. LZMA costs the most time for each
    # page that a program reads.
    EROFS_FS_ZIP_LZMA = off;
    KSM = off;
    QUOTA = off;
    PM_DEVFREQ = off;
    BLK_DEV_THROTTLING = off;
    ZSWAP = off;
    ZRAM = off;
  };

  # The UART is the only console. A second console on the firmware would read
  # from the same port and take characters from the shell. The early console
  # covers the time before the driver starts.
  kernelParams = [
    "earlycon=sbi"
    "console=ttyS0,115200n8"
    # The watermark boost holds back 4 MiB after one fragmentation event. A
    # board with 32 MiB then fails allocations with memory still free.
    "sysctl.vm.watermark_boost_factor=0"
  ];
}
