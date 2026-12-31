# Declarative SoC definitions.
# Each device has a base config and a set of targets (FPGA or ASIC).
{
  river-hdl,
  sky130-pdk ? null,
  gf180mcu-pdk ? null,
  asix ? null,
}:
let
  creek-v1-base = {
    socName = "creek_v1";
    cores = [ "rc1-s" ];
    interconnect = "wishbone";
    clockFreq = 48000000;
    memories = [
      "flash=flash:0x20000000:16M"
      "dram=sram:0x80000000:128M"
    ];
    devices = [
      "clint=clint:0x02000000"
      "plic=plic:0x04000000"
      "uart=uart:0x10000000"
    ];
  };

  stream-v1-base = {
    socName = "stream_v1";
    cores = [ "rc1-n" ];
    interconnect = "wishbone";
    clockFreq = 12000000;
    revision = 1;
    memories = [
      "flash=flash:0x20000000:16M:ctrl=0x10009000"
      "sram=sram:0x80000000:16K"
    ];
    devices = [
      "clint=clint:0x02000000"
      "plic=plic:0x04000000"
      "uart=uart:0x10000000"
      "gpio=gpio:0x10001000:pins=32"
      "spi1=spi:0x10002000"
      "reset=reset:0x10003000"
      "watchdog=watchdog:0x10004000"
      "i2c=i2c:0x10005000"
      "trng=trng:0x10006000"
      "debug-jtag:rcp=true"
    ];
  };

  # Delta: the SoC family above Creek. It carries the River Core V1 Full core
  # (rc1-f), whose F/D FPU makes it NixOS-capable (a stock rv64gc/lp64d distro
  # needs hardware float, which the creek rc1-s core lacks). Delta sits between
  # Creek and the future Oceanic family. This is scaffold: the base and the first
  # bring-up target below track creek's structure, retuned as the family fills in.
  delta-v1-base = {
    socName = "delta_v1";
    cores = [ "rc1-f" ];
    interconnect = "axi";
    clockFreq = 48000000;
    memories = [
      "flash=flash:0x20000000:16M"
      "dram=sram:0x80000000:128M"
    ];
    devices = [
      "clint=clint:0x02000000"
      "plic=plic:0x04000000"
      "uart=uart:0x10000000"
    ];
  };

  # Estuary: the family above Delta. Version 1 starts as Delta V1 on a faster
  # part, so it takes the Delta base and only renames it.
  estuary-v1-base = delta-v1-base // {
    socName = "estuary_v1";
    interconnect = "axi";
    devices = delta-v1-base.devices ++ [
      "reset=reset:0x10003000"
      "watchdog=watchdog:0x10004000"
    ];
  };

  # Xilinx KC705 (xc7k325t-2 ffg900, 200 MHz differential oscillator). The
  # 1 GB SODIMM reads its SPD over I2C. The bitstream loads over JTAG only.
  estuary-v1-kc705-soc = estuary-v1-base // {
    target = "spartan7:xc7k325t:ffg900:speed=2";
    board = "kc705";
    clockFreq = 100000000;
    oscFreq = 200000000;
    memories = [
      "flash=flash:0x20000000:16M:ctrl=0x10009000"
      "sram=sram:0x08000000:64K"
      "dram=dram:0x80000000:1G:train=hw"
    ];
    # The APLIC in MSI mode and the IMSIC take the place of the PLIC.
    devices =
      builtins.concatMap (
        d:
        if d == "plic=plic:0x04000000" then
          [
            "imsic=imsic:0x28000000:mbase=0x24000000,ports=internal,same-clock=true"
            "aplic=aplic:0x0c000000"
          ]
        else
          [ d ]
      ) estuary-v1-base.devices
      ++ [
        "sdio=sdio:0x10001000:dma=true,samplefall=false"
        "debug-jtag:triggers=4,rcp=true"
        "eth0=ethernet:0x10002000:phy=gmii,tx-clock=eth_tx"
        "display=display:0x10006000:out=adv7511"
        # led[0] shows the adv7511 ready bit. 0x10008000 overlaps the flash
        # write port at 0x10009000, so the window is the next 8 KiB slot.
        "geyser=geyser:0x1000a000:leds=led[1-7]"
      ];
    bootProgram = "xipboot";
    pins = [
      "clk=AD12 DIFF_SSTL15"
      "clk_n=AD11 DIFF_SSTL15"
      "uart_tx=uart@tx:K24 LVCMOS25"
      "uart_rx=uart@rx:M19 LVCMOS25"
      "sdio_sd_clk=AB23 LVCMOS25"
      "sdio_sd_cmd=AB22 LVCMOS25 PULLTYPE=PULLUP"
      "sdio_sd_dat0=AC20 LVCMOS25 PULLTYPE=PULLUP"
      "sdio_sd_dat1=AA23 LVCMOS25 PULLTYPE=PULLUP"
      "sdio_sd_dat2=AA22 LVCMOS25 PULLTYPE=PULLUP"
      "sdio_sd_dat3=AC21 LVCMOS25 PULLTYPE=PULLUP"
      "sdio_sd_cd=AA21 LVCMOS25 PULLTYPE=PULLUP"
    ];
  };
in
{
  creek-v1-orangecrab = {
    ip = river-hdl.mkSoC (
      creek-v1-base
      // {
        target = "ecp5:lfe5u-25f:CSFBGA285";
        # The board gives the flash and dram parts and the flash pads.
        board = "orangecrab-25f";
        clockFreq = 48000000;
        oscFreq = 48000000;
        memories = [
          "flash=flash:0x20000000:16M"
          "sram=sram:0x80000000:64K"
          "dram=dram:0x90000000:128M"
        ];
        bootProgram = "monitor";
        pins = [
          "clk=A9"
          "uart_tx=uart@tx:N17"
          "uart_rx=uart@rx:M18"
          # OrangeCrab RGB LED red channel (gsd_orangecrab.py r0.2 user_led 0,
          # "K4"). Active low: lit means DDR3 calibration failed.
          "ddr_cal_failed=K4"
        ];
      }
    );
  };

  # Digilent Arty S7-50 (xc7s50, csga324, 100MHz osc), Xilinx via the openXC7
  # flow. The DDR3 is the silicon-proven HarborDdr3 stack (the harbor-native
  # ROHD port of UberDDR3): full x16 256MB (MT41K128M16) at 300MHz CK. This PHY
  # runs its own calibration in hardware (train=hw), so the host does not need
  # a training pass. Set train=runtime instead to expose the FSBL knob-ABI
  # window (per controller, optional). Both modes are hardware-proven.
  #
  # FSBL-from-SRAM boot (the DDR bootstrap decouple): a 64K on-chip BRAM at
  # 0x08000000 holds the FSBL stack, .data and .bss (its console struct
  # included), so the FSBL runs, prints and can drive the DDR WITHOUT a working
  # DRAM read first. The maskrom xipboot runs the FSBL in place from flash XIP.
  # The FSBL scratch lives in the SRAM (weir tools/fdt_ld.zig routes it there
  # when the tree has an mmio-sram node), then it copies main Weir into DRAM.
  # DRAM stays at 0x80000000 so Weir and Ferrite link there unchanged.
  #
  # clk MUST be SSTL135: R2 is on the 1.35V DDR bank, so `clk=R2` alone
  # (defaults to LVCMOS33) yields a dead SoC, the clock is never received.
  creek-v1-arty = {
    ip = river-hdl.mkSoC (
      creek-v1-base
      // {
        target = "spartan7:xc7s50:csga324";
        # Board catalog: supplies the Pmod connector pin map so the SD-in-SPI
        # device below resolves `iface=pmod@ja` to the JA header sites. The
        # explicit target/pins above still win, so the DDR-proven build is
        # unchanged.
        board = "arty-s7-50";
        # Driven at 33.33 MHz, the proven rate the deployed firmware targets
        # (project-river-40mhz). The old 25 MHz value was a conservative
        # placeholder that mis-framed the UART and skewed the timebase.
        clockFreq = 33333333;
        oscFreq = 100000000;
        memories = [
          "flash=flash:0x20000000:16M"
          "sram=sram:0x08000000:64K"
          "dram=dram:0x80000000:256M:clockfreq=333333333,train=hw,ctrlgear=1"
        ];
        # PmodSD (SD card in SPI mode) on Pmod JA. `iface=pmod@ja` binds
        # cs/mosi/miso/sck to JA1..JA4 via the board's connector catalog. Weir
        # discovers the harbor,spi node and probes for a card (conduit sd_spi).
        devices = creek-v1-base.devices ++ [
          "spi=spi:0x10001000:iface=pmod@ja,sdcard=true"
          "debug-jtag"
        ];
        bootProgram = "xipboot";
        pins = [
          "clk=R2 SSTL135"
          "uart_tx=uart@tx:R12"
          "uart_rx=uart@rx:V12"
          # Arty S7 RESET button (ck_rst, active-low, shared with the FTDI SRST).
          # Adds an external reset ORed into the power-on reset so a press (or an
          # FTDI reset) restarts the SoC without a full FPGA reconfig.
          "reset_n=C18 LVCMOS33"
        ];
      }
    );
  };

  delta-v1-arty = {
    # Himbächel's static placer legalizes this dense, cluster-heavy design while
    # retaining the hard-cell relationships established by the Xilinx packer.
    placer = "static";
    seed = 3;
    # Hold present congestion pressure steady. Escalation diverges on this
    # design at every rate from 0.01 up. The search box stays unbounded, the
    # tool default: a cap of 12 aborts the route under load and routes slower.
    routerSettings = {
      "router2/estimateWeight" = "1.0";
      "router2/histCongWeight" = "0.300000";
      "router2/initCurrCongWeight" = "5.000000";
      "router2/currCongWeightMult" = "0.000000";
    };
    ip = river-hdl.mkSoC (
      delta-v1-base
      // {
        target = "spartan7:xc7s50:csga324:lut6cost=5:nofsm";
        board = "arty-s7-50";
        # Match the routed/booted 25 MHz Delta build; DDR stays at its
        # independently generated 75 MHz controller clock.
        clockFreq = 25000000;
        oscFreq = 100000000;
        memories = [
          "flash=flash:0x20000000:16M"
          "sram=sram:0x08000000:64K"
          "dram=dram:0x80000000:256M:clockfreq=333333333,train=hw,ctrlgear=1"
        ];
        # Native 4-bit SDIO host with an ADMA engine on the fabric.
        devices = delta-v1-base.devices ++ [
          "sdio=sdio:0x10001000:dma=true,samplefall=true,cd=low"
          "debug-jtag:triggers=4"
        ];
        bootProgram = "xipboot";
        pins = [
          "clk=R2 SSTL135"
          "uart_tx=uart@tx:R12"
          "uart_rx=uart@rx:V12"
          "reset_n=C18 LVCMOS33"
          # Native SDIO on the Arty S7 PmodSD header (iface= is spi-only, so the SD
          # pads bind by explicit pin). LVCMOS33 is the default I/O standard.
          "sdio_sd_clk=N14 LVCMOS33"
          "sdio_sd_cmd=L18 LVCMOS33"
          "sdio_sd_dat0=M14 LVCMOS33"
          "sdio_sd_dat1=M16 LVCMOS33"
          "sdio_sd_dat2=M17 LVCMOS33"
          "sdio_sd_dat3=L17 LVCMOS33"
          "sdio_sd_cd=M18 LVCMOS33"
        ];
      }
    );
  };

  # Digilent Nexys Video with the XC7A200T-1 (SBG484, 100 MHz oscillator). The
  # 512 MiB DDR3 part has no chip select. The SD controller powers the microSD
  # slot through sd_reset, so the card is on from reset.
  delta-v1-nexys-video = {
    ip = river-hdl.mkSoC (
      delta-v1-base
      // {
        target = "spartan7:xc7a200t:sbg484:speed=1:nofsm";
        board = "nexys-video";
        clockFreq = 50000000;
        oscFreq = 100000000;
        memories = [
          "flash=flash:0x20000000:32M:part=s25fl256"
          "sram=sram:0x08000000:64K"
          "dram=dram:0x80000000:512M:train=hw"
        ];
        devices = delta-v1-base.devices ++ [
          "sdio=sdio:0x10001000:dma=true"
          "debug-jtag:triggers=4,rcp=true"
          # TMDS from the FPGA pins to the HDMI TX port, scanned from the DDR3.
          "display=display:0x10006000:out=dvi,memory=dram"
          # The PIC24 USB HID bridge gives a PS/2 keyboard or mouse.
          "ps2=ps2:0x10005000"
          # RTL8211E on RGMII. The PHY adds the clock delays.
          "eth0=ethernet:0x10002000:phy=rgmii,tx-clock=eth_tx"
        ];
        bootProgram = "xipboot";
        pins = [
          "clk=R4 LVCMOS33"
          "reset_n=G4 LVCMOS15"
          "uart_tx=uart@tx:AA19 LVCMOS33"
          "uart_rx=uart@rx:V18 LVCMOS33"
          "sdio_sd_clk=W19 LVCMOS33"
          "sdio_sd_cmd=W20 LVCMOS33"
          "sdio_sd_dat0=V19 LVCMOS33"
          "sdio_sd_dat1=T21 LVCMOS33"
          "sdio_sd_dat2=T20 LVCMOS33"
          "sdio_sd_dat3=U18 LVCMOS33"
          "sdio_sd_cd=T18 LVCMOS33"
        ];
      }
    );
  };

  # Radiona ULX3S with the LFE5U-85F (CABGA381, 25 MHz oscillator). The 32 MiB
  # SDR SDRAM runs on the system clock. Linux is on the SD card, whose slot
  # has no card detect line on this board, so the detect input reads a
  # pulled up pad that is not connected.
  delta-v1-ulx3s = {
    # The heap placer leaves a design that does not route on this part. The
    # static placer routes in ten minutes at 36 MHz against the 25 MHz clock.
    placer = "static";
    seed = 5;
    ip = river-hdl.mkSoC (
      delta-v1-base
      // {
        target = "ecp5:lfe5u-85f:CABGA381:speed=8:nofsm";
        board = "ulx3s-85f";
        interconnect = "axi";
        clockFreq = 25000000;
        oscFreq = 25000000;
        memories = [
          "flash=flash:0x20000000:16M"
          "sram=sram:0x08000000:64K"
          "sdram=sdram:0x80000000:32M"
        ];
        devices = delta-v1-base.devices ++ [
          "sdio=sdio:0x10001000:dma=true,samplefall=true"
        ];
        bootProgram = "xipboot";
        pins = [
          "clk=G2"
          "uart_tx=uart@tx:L4"
          "uart_rx=uart@rx:M1 LVCMOS33 PULLMODE=UP"
          # The PWR button, active low. The pad needs the pull up, an ECP5 pad
          # pulls down by default and that holds the SoC in reset.
          "reset_n=D6 LVCMOS33 PULLMODE=UP"
          "sdio_sd_clk=H2"
          "sdio_sd_cmd=J1 LVCMOS33 PULLMODE=UP"
          "sdio_sd_dat0=J3 LVCMOS33 PULLMODE=UP"
          "sdio_sd_dat1=H1 LVCMOS33 PULLMODE=UP"
          "sdio_sd_dat2=K1 LVCMOS33 PULLMODE=UP"
          "sdio_sd_dat3=K2 LVCMOS33 PULLMODE=UP"
          "sdio_sd_cd=N5 LVCMOS33 PULLMODE=UP"
        ];
      }
    );
  };

  # The KC705 SoC for an openXC7 build.
  estuary-v1-kc705 = {
    placer = "static";
    seed = 2;
    routerSettings = {
      "router2/estimateWeight" = "1.0";
      "router2/histCongWeight" = "0.300000";
      "router2/initCurrCongWeight" = "5.000000";
      "router2/currCongWeightMult" = "0.000000";
    };
    ip = river-hdl.mkSoC estuary-v1-kc705-soc;
  };

  # The KC705 SoC at 100 MHz for a Vivado build. Vivado runs outside Nix, so
  # a preset whose name ends in -vivado gives the IP tree and no
  # bitstream.
  estuary-v1-kc705-vivado = {
    ip = river-hdl.mkSoC (estuary-v1-kc705-soc // { board = "kc705:2:toolchain=vivado"; });
  };

  creek-v1-sky130 = {
    ip = river-hdl.mkSoC (
      creek-v1-base
      // {
        target = "sky130:hd";
        # HarborSram does not tile macros yet, so the ASIC has no RAM.
        memories = [ "flash=flash:0x20000000:16M" ];
        # No PLL on an ASIC, so the clock pad takes the core rate.
        oscFreq = creek-v1-base.clockFreq;
        pdkRoot = "${sky130-pdk}/${sky130-pdk.pdkPath}";
      }
    );
    # asix.mkTapeout metadata: topCell matches the genip SoC name, and the
    # clock period is derived from the device's target frequency.
    topCell = creek-v1-base.socName;
    clockPeriodNs = 1.0e9 / creek-v1-base.clockFreq;
    pdk = sky130-pdk;
  };

  creek-v1-gf180mcu = {
    ip = river-hdl.mkSoC (
      creek-v1-base
      // {
        target = "gf180mcu:3v3";
        oscFreq = creek-v1-base.clockFreq;
        memories = [ "flash=flash:0x20000000:16M" ];
        pdkRoot = "${gf180mcu-pdk}/${gf180mcu-pdk.pdkPath}";
      }
    );
    topCell = creek-v1-base.socName;
    clockPeriodNs = 1.0e9 / creek-v1-base.clockFreq;
    pdk = gf180mcu-pdk;
    fab = asix.fabs.wafer-space.gf180mcuD;
    fabSlot = "1x1";
  };

  # iCESugar v1.5 (iCE40UP5K-SG48, 12MHz). The up5k holds only ~128KB on-chip,
  # so the shared 16M-flash/1M-sram base map does not fit. Override it with a
  # single 64KB on-chip data SRAM and drop the external regions.
  # The full Stream V1 map is about 2x the LUTs of the up5k, so this is a
  # cut down core for bring up and not the Stream V1 map.
  stream-v1-lite-ice40 = {
    ip = river-hdl.mkSoC (
      stream-v1-base
      // {
        socName = "stream_v1_lite";
        target = "ice40:up5k:sg48";
        memories = [ "sram=sram:0x80000000:128K" ];
        # No PLIC: this board has no routed interrupt sources and the unused
        # 32-source arbiter costs ~900 cells of the up5k. The CLINT covers the
        # timer.
        devices = [
          "clint=clint:0x02000000"
          "uart=uart:0x10000000"
        ];
        # Serial boot monitor in the boot ROM (no cache-as-RAM): prints a banner
        # then loads checksummed payloads into the SRAM over the UART.
        bootProgram = "monitor";
        # Board UART (iCELink USB-CDC bridge): FPGA tx=6, rx=4 per the official
        # iCESugar pcf. Pins 14/15 are SPI-flash lines, not the UART.
        pins = [
          "clk=35"
          "uart_tx=uart@tx:6"
          "uart_rx=uart@rx:4"
        ];
      }
    );
  };

  # OrangeCrab r0.2 (LFE5U-25F, csfbga285, 48MHz osc). Pins proven on this
  # board by the NixVegas SoC (clk=A9, uart on feather N17/M18 via an
  # external USB-TTL adapter; the USB-C port is raw, no onboard bridge).
  # Same monitor profile as the iCESugar: rc1-n + 64KB byte-masked EBR SRAM.
  stream-v1-orangecrab = {
    ip = river-hdl.mkSoC (
      stream-v1-base
      // {
        target = "ecp5:lfe5u-25f:CSFBGA285";
        # The board gives the flash and dram parts and the flash pads.
        board = "orangecrab-25f";
        clockFreq = 48000000;
        # The OrangeCrab oscillator is 48MHz (not the 12MHz default): with
        # the default the system PLL multiplies x4 and the whole SoC would
        # run at 192MHz on hardware.
        oscFreq = 48000000;
        # DDR3 (MT41K64M16, 128MB, sim-proven) sits beside the SRAM
        # boot path; promoting it to main RAM at 0x80000000 is a follow-up.
        # The dram region pulls the board's full sdram_* pad constraint set
        # with it.
        memories = [
          "flash=flash:0x20000000:16M"
          "sram=sram:0x80000000:64K"
          "dram=dram:0x90000000:128M"
        ];
        # The full Stream V1 map waits on header pins and the TRNG and RCP
        # on ECP5.
        devices = [
          "clint=clint:0x02000000"
          "plic=plic:0x04000000"
          "uart=uart:0x10000000"
        ];
        bootProgram = "monitor";
        pins = [
          "clk=A9"
          "uart_tx=uart@tx:N17"
          "uart_rx=uart@rx:M18"
          # OrangeCrab RGB LED red channel (gsd_orangecrab.py r0.2 user_led 0,
          # "K4"). Active low: lit means DDR3 calibration failed.
          "ddr_cal_failed=K4"
        ];
      }
    );
  };

  stream-v1-gf180mcu = {
    ip = river-hdl.mkSoC (
      stream-v1-base
      // {
        target = "gf180mcu:3v3";
        pdkRoot = "${gf180mcu-pdk}/${gf180mcu-pdk.pdkPath}";
        bootProgram = "flashboot";
        # Each side has two supply pairs. The gaps at about 1/3 and 2/3 of a
        # side are where the pad plan puts them.
        padIoPairSignals = 16;
        pads = [
          "i2c_scl:bidir:west:0"
          "i2c_sda:bidir:west:1"
          "jtag_tdo:output:west:2"
          "jtag_tdi:input:west:3"
          "jtag_tms:input:west:4"
          "jtag_tck:input:west:5"
          "reset:input:west:8"
          "clk:clock:west:9"
          "gpio_gpio[29]:bidir:west:14:3:dir"
          "gpio_gpio[0]:bidir:east:0:5:dir"
          "gpio_gpio[5]:bidir:east:7:5:dir"
          "gpio_gpio[10]:bidir:east:14:5:dir"
          "spi_clk:output:north:0"
          "spi_cs_n:output:north:1"
          "spi_io:bidir:north:2:4"
          "gpio_gpio[15]:bidir:north:8:4:dir"
          "gpio_gpio[19]:bidir:north:14:3:dir"
          "uart_tx:output:south:0"
          "uart_rx:input:south:1"
          "spi1_sck:output:south:2"
          "spi1_mosi:output:south:3"
          "spi1_miso:input:south:4"
          "spi1_cs:output:south:5"
          "gpio_gpio[22]:bidir:south:8:4:dir"
          "gpio_gpio[26]:bidir:south:14:3:dir"
        ];
        fabSlot = "1x1";
      }
    );
    # A pad ring makes chip_top the flow top. Harbor names the SDC after the SoC.
    topCell = "chip_top";
    clockPort = "clk_PAD";
    clockPeriodNs = 1.0e9 / stream-v1-base.clockFreq;
    pdk = gf180mcu-pdk;
    fab = asix.fabs.wafer-space.gf180mcuD;
    fabSlot = "1x1";
  };
}
