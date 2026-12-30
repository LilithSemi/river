import 'package:harbor/harbor.dart';

import 'ctrl_proto.dart';

HarborField _ro(
  String name,
  int bit,
  int width,
  int reset,
  String doc, {
  List<HarborFieldValue> values = const [],
}) => HarborField(
  name,
  bit: bit,
  width: width,
  reset: reset,
  access: HarborAccess.ro,
  source: HarborFieldSource.live,
  description: doc,
  values: values,
);

HarborRegister _const(
  String name,
  int offset,
  int value,
  String doc,
  String fieldDoc,
) => HarborRegister(
  name,
  offset: offset,
  width: 32,
  description: doc,
  fields: [_ro('VALUE', 0, 32, value, fieldDoc)],
);

/// The registers of a [RiverCtrlProto]. Each register is 32 bits wide on
/// every bus width. [chipId] adds CHIPID with that reset value.
HarborRegisterMap riverCtrlProtoRegisters({
  required int coreType,
  required int hartCount,
  required int fifoDepth,
  int? chipId,
}) => HarborRegisterMap(
  name: 'rcp',
  description:
      'River control protocol. Two byte FIFOs of $fifoDepth bytes connect a '
      'JTAG chain to this MMIO page, and a status page tells the host how far '
      'the boot got. Each DR scan of the chain moves 32 bits each way. In the '
      'host word, bit 0 set means bits 8:1 hold a byte for RXDATA, bit 9 sets '
      'MODE.HOLD, bit 10 clears it, bit 11 requests a core reset and bit 12 '
      'requests a SoC reset. In the captured word, bit 0 set means bits 8:1 '
      'hold a byte from TXDATA, bits 18:9 give the free space for the host, '
      'bit 19 is MODE.HOLD and bits 31:20 are 0xC7A. After a reset the FIFOs '
      'refuse data until TCK runs for some cycles. Unused offsets read 0 and '
      'ignore writes.',
  size: RiverCtrlProto.windowBytes,
  registers: [
    _const(
      'MAGIC',
      RiverCtrlProto.regMagic,
      RiverCtrlProto.magic,
      'Device signature. Software reads it to find out if the device is '
          'present.',
      'Always 0x31504352, "RCP1" in ASCII with "R" in bits 7:0.',
    ),
    _const(
      'VERSION',
      RiverCtrlProto.regVersion,
      RiverCtrlProto.version,
      'Protocol version.',
      'The version of the scan word and register layout. This page '
          'describes version ${RiverCtrlProto.version}.',
    ),
    if (chipId != null)
      HarborRegister(
        'CHIPID',
        offset: RiverCtrlProto.regChipId,
        width: 32,
        description:
            'Chip ID. It has the same value as mimpid of the core, so the '
            'host can read it without a halted core. Only a build with a '
            'chip revision has this register. Bits 31:24 read 0.',
        fields: [
          _ro(
            'REVISION',
            0,
            8,
            chipId & 0xFF,
            'Chip revision, from the revision of the build. This build has '
                '${chipId & 0xFF}.',
          ),
          _ro(
            'TIER',
            8,
            8,
            chipId >> 8 & 0xFF,
            'Core tier. This build has ${chipId >> 8 & 0xFF}.',
          ),
          _ro(
            'VERSION',
            16,
            8,
            chipId >> 16 & 0xFF,
            'Core version. This build has ${chipId >> 16 & 0xFF}.',
          ),
        ],
      ),
    const HarborRegister(
      'RXDATA',
      offset: RiverCtrlProto.regRxData,
      width: 32,
      description:
          'The next byte from the host. Read the register once and use both '
          'fields. Bits 31:9 read 0.',
      fields: [
        HarborField(
          'DATA',
          bit: 0,
          width: 8,
          access: HarborAccess.ro,
          source: HarborFieldSource.live,
          hook: HarborHook.read,
          description:
              'The oldest byte in the FIFO from the host. A read with VALID '
              '1 removes the byte. With VALID 0 it reads 0.',
        ),
        HarborField(
          'VALID',
          bit: 8,
          access: HarborAccess.ro,
          source: HarborFieldSource.live,
          description: '1 when DATA holds a byte. 0 when the FIFO is empty.',
        ),
      ],
    ),
    const HarborRegister(
      'TXDATA',
      offset: RiverCtrlProto.regTxData,
      width: 32,
      description:
          'A byte to the host. Bits 31:8 are ignored and the register reads '
          '0.',
      fields: [
        HarborField(
          'DATA',
          bit: 0,
          width: 8,
          access: HarborAccess.wo,
          source: HarborFieldSource.hooked,
          hook: HarborHook.write,
          description:
              'A write puts the byte at the end of the FIFO to the host. When '
              'LEVELS.TX_FREE is 0 the write is lost, so read LEVELS first.',
        ),
      ],
    ),
    HarborRegister(
      'LEVELS',
      offset: RiverCtrlProto.regLevels,
      width: 32,
      description:
          'FIFO levels. A reset sets RX_LEVEL to 0 and TX_FREE to the FIFO '
          'depth. Bits 15:10 and 31:26 read 0.',
      fields: [
        _ro(
          'RX_LEVEL',
          0,
          10,
          0,
          'Count of bytes from the host that the FIFO holds, 0 to '
              '$fifoDepth.',
        ),
        _ro(
          'TX_FREE',
          16,
          10,
          fifoDepth,
          'Count of bytes that TXDATA can take before the FIFO to the host is '
              'full, 0 to $fifoDepth.',
        ),
      ],
    ),
    const HarborRegister(
      'IRQ_EN',
      offset: RiverCtrlProto.regIrqEn,
      width: 32,
      description:
          'Interrupt enables. The interrupt line is high when a bit of IRQ_ST '
          'and the same bit of IRQ_EN are both 1. A reset sets both to 0.',
      fields: [
        HarborField(
          'RX',
          bit: 0,
          description: '1 enables the interrupt for IRQ_ST.RX.',
        ),
        HarborField(
          'TX',
          bit: 1,
          description: '1 enables the interrupt for IRQ_ST.TX.',
        ),
      ],
    ),
    HarborRegister(
      'IRQ_ST',
      offset: RiverCtrlProto.regIrqSt,
      width: 32,
      description:
          'Interrupt causes before the enables. Each bit shows the FIFO state '
          'now, so there is no bit to clear. Empty the FIFO or fill it to '
          'change a bit.',
      fields: [
        _ro(
          'RX',
          0,
          1,
          0,
          '1 when the FIFO from the host holds one or more bytes.',
        ),
        _ro(
          'TX',
          1,
          1,
          1,
          '1 when half or more of the FIFO to the host is free.',
        ),
      ],
    ),
    const HarborRegister(
      'STAGE',
      offset: RiverCtrlProto.regStage,
      width: 32,
      description:
          'Boot stage. The firmware writes it at each step, so the host can '
          'see how far the boot got with riverctl info. The hardware does '
          'not use the value. A core reset request on the chain, a SoC reset '
          'and a power on reset set it to 0. The boot ROM does not write it.',
      fields: [
        HarborField(
          'VALUE',
          bit: 0,
          width: 32,
          description: 'Firmware boot stage.',
          values: [
            HarborFieldValue('OFFLINE', 0, 'No firmware has run yet.'),
            HarborFieldValue(
              'MASKROM',
              1,
              'For the boot ROM. The River boot ROM does not write it now.',
            ),
            HarborFieldValue('FSBL', 2, 'The first stage loader of Weir runs.'),
            HarborFieldValue(
              'PAST_FSBL',
              3,
              'Main Weir runs, after the first stage loader.',
            ),
          ],
        ),
      ],
    ),
    const HarborRegister(
      'MEMSIZE_LO',
      offset: RiverCtrlProto.regMemSizeLo,
      width: 32,
      description:
          'Bits 31:0 of the memory size in bytes. The first stage loader '
          'writes it after it finds the DRAM size. 0 in both words means the '
          'size is unknown. The hardware does not use the value. A reset sets '
          'it to 0.',
      fields: [
        HarborField(
          'VALUE',
          bit: 0,
          width: 32,
          description: 'Bits 31:0 of the size.',
        ),
      ],
    ),
    const HarborRegister(
      'MEMSIZE_HI',
      offset: RiverCtrlProto.regMemSizeHi,
      width: 32,
      description:
          'Bits 63:32 of the memory size in bytes. See MEMSIZE_LO. A reset '
          'sets it to 0.',
      fields: [
        HarborField(
          'VALUE',
          bit: 0,
          width: 32,
          description: 'Bits 63:32 of the size.',
        ),
      ],
    ),
    const HarborRegister(
      'MODE',
      offset: RiverCtrlProto.regMode,
      width: 32,
      description:
          'Boot mode. Only a power on reset clears it, so the host can set it '
          'and then request a core or SoC reset. Bits 31:1 read 0.',
      fields: [
        HarborField(
          'HOLD',
          bit: 0,
          source: HarborFieldSource.hooked,
          hook: HarborHook.write,
          description:
              '1 tells the firmware to stop the boot and run the RCP command '
              'loop in place of the boot manager. The host sets it with bit '
              '9 of a scan and clears it with bit 10. Software can also write '
              'it. When the same clock has a write and a chain command, the '
              'write wins.',
        ),
      ],
    ),
    const HarborRegister(
      'SOC_NAME',
      offset: RiverCtrlProto.regSocName,
      width: 32,
      count: RiverCtrlProto.socNameBytes ~/ 4,
      stride: 4,
      description:
          'SoC name in ASCII, ${RiverCtrlProto.socNameBytes} bytes in '
          '${RiverCtrlProto.socNameBytes ~/ 4} words, padded with zero bytes. '
          'riverctl info shows it.',
      fields: [
        HarborField(
          'CHARS',
          bit: 0,
          width: 32,
          access: HarborAccess.ro,
          source: HarborFieldSource.live,
          description:
              'Four characters. Word n holds characters 4n to 4n+3, with '
              'character 4n in bits 7:0.',
        ),
      ],
    ),
    HarborRegister(
      'CORE',
      offset: RiverCtrlProto.regCore,
      width: 32,
      description:
          'The cores of this build, fixed when the SoC is made. Bits 31:16 '
          'read 0.',
      fields: [
        _ro(
          'TYPE',
          0,
          8,
          coreType,
          'Core of hart 0. This build has $coreType.',
          values: const [
            HarborFieldValue('OTHER', 0, 'A core with no code here.'),
            HarborFieldValue('RC1_F', 1, 'River RC1.f.'),
            HarborFieldValue('RC1_MA', 2, 'River RC1.ma.'),
          ],
        ),
        _ro(
          'HARTS',
          8,
          8,
          hartCount,
          'Count of harts. This build has $hartCount.',
        ),
      ],
    ),
    HarborRegister(
      'TRANSPORTS',
      offset: RiverCtrlProto.regTransports,
      width: 32,
      description:
          'The links that the host can use to reach this device, fixed when '
          'the SoC is made. Bits 31:2 read 0.',
      fields: [
        _ro('JTAG', 0, 1, 1, '1: the JTAG chain. Always 1.'),
        _ro('ETHERNET', 1, 1, 0, '1: Ethernet. This device sets 0.'),
      ],
    ),
  ],
);
