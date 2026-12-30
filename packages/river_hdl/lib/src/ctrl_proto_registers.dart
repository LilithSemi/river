import 'package:harbor/harbor.dart';

import 'ctrl_proto.dart';

HarborField _ro(String name, int bit, int width, int reset, String doc) =>
    HarborField(
      name,
      bit: bit,
      width: width,
      reset: reset,
      access: HarborAccess.ro,
      source: HarborFieldSource.live,
      description: doc,
    );

HarborRegister _const(String name, int offset, int value, String doc) =>
    HarborRegister(
      name,
      offset: offset,
      width: 32,
      description: doc,
      fields: [_ro('VALUE', 0, 32, value, doc)],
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
      'River control protocol. A byte stream on a JTAG chain and the '
      'boot state of the firmware.',
  size: RiverCtrlProto.windowBytes,
  registers: [
    _const(
      'MAGIC',
      RiverCtrlProto.regMagic,
      RiverCtrlProto.magic,
      'Gives "RCP1".',
    ),
    _const(
      'VERSION',
      RiverCtrlProto.regVersion,
      RiverCtrlProto.version,
      'Protocol version.',
    ),
    if (chipId != null)
      HarborRegister(
        'CHIPID',
        offset: RiverCtrlProto.regChipId,
        width: 32,
        description: 'Chip ID. The same value as mimpid of hart 0.',
        fields: [
          _ro('REVISION', 0, 8, chipId & 0xFF, 'Chip revision.'),
          _ro('TIER', 8, 8, chipId >> 8 & 0xFF, 'Core tier.'),
          _ro('VERSION', 16, 8, chipId >> 16 & 0xFF, 'Core version.'),
        ],
      ),
    const HarborRegister(
      'RXDATA',
      offset: RiverCtrlProto.regRxData,
      width: 32,
      description: 'The next byte from the host.',
      fields: [
        HarborField(
          'DATA',
          bit: 0,
          width: 8,
          access: HarborAccess.ro,
          source: HarborFieldSource.live,
          hook: HarborHook.read,
          description: 'The byte. A read removes it from the FIFO.',
        ),
        HarborField(
          'VALID',
          bit: 8,
          access: HarborAccess.ro,
          source: HarborFieldSource.live,
          description: 'DATA has a byte.',
        ),
      ],
    ),
    const HarborRegister(
      'TXDATA',
      offset: RiverCtrlProto.regTxData,
      width: 32,
      description: 'A byte to the host.',
      fields: [
        HarborField(
          'DATA',
          bit: 0,
          width: 8,
          access: HarborAccess.wo,
          source: HarborFieldSource.hooked,
          hook: HarborHook.write,
          description: 'A write puts the byte in the FIFO when it has space.',
        ),
      ],
    ),
    HarborRegister(
      'LEVELS',
      offset: RiverCtrlProto.regLevels,
      width: 32,
      description: 'FIFO levels.',
      fields: [
        _ro('RX_LEVEL', 0, 10, 0, 'Bytes from the host in the FIFO.'),
        _ro(
          'TX_FREE',
          16,
          10,
          fifoDepth,
          'Free bytes in the FIFO to the host.',
        ),
      ],
    ),
    const HarborRegister(
      'IRQ_EN',
      offset: RiverCtrlProto.regIrqEn,
      width: 32,
      description: 'Interrupt enables.',
      fields: [
        HarborField(
          'RX',
          bit: 0,
          description: 'Interrupt when RXDATA has a byte.',
        ),
        HarborField(
          'TX',
          bit: 1,
          description: 'Interrupt when the FIFO to the host is half empty.',
        ),
      ],
    ),
    HarborRegister(
      'IRQ_ST',
      offset: RiverCtrlProto.regIrqSt,
      width: 32,
      description: 'Interrupt causes, before the enables.',
      fields: [
        _ro('RX', 0, 1, 0, 'RXDATA has a byte.'),
        _ro('TX', 1, 1, 1, 'The FIFO to the host is half empty.'),
      ],
    ),
    const HarborRegister(
      'STAGE',
      offset: RiverCtrlProto.regStage,
      width: 32,
      description: 'Boot stage. A core reset sets it to 0.',
      fields: [
        HarborField(
          'VALUE',
          bit: 0,
          width: 32,
          description: 'Firmware boot stage.',
        ),
      ],
    ),
    const HarborRegister(
      'MEMSIZE_LO',
      offset: RiverCtrlProto.regMemSizeLo,
      width: 32,
      description: 'Bits 31:0 of the memory size in bytes.',
      fields: [
        HarborField('VALUE', bit: 0, width: 32, description: 'Low word.'),
      ],
    ),
    const HarborRegister(
      'MEMSIZE_HI',
      offset: RiverCtrlProto.regMemSizeHi,
      width: 32,
      description: 'Bits 63:32 of the memory size in bytes.',
      fields: [
        HarborField('VALUE', bit: 0, width: 32, description: 'High word.'),
      ],
    ),
    const HarborRegister(
      'MODE',
      offset: RiverCtrlProto.regMode,
      width: 32,
      description: 'Boot mode. Only a power on reset clears it.',
      fields: [
        HarborField(
          'HOLD',
          bit: 0,
          source: HarborFieldSource.hooked,
          hook: HarborHook.write,
          description:
              'The firmware waits for the host. The host can set and clear '
              'it on the chain.',
        ),
      ],
    ),
    const HarborRegister(
      'SOC_NAME',
      offset: RiverCtrlProto.regSocName,
      width: 32,
      count: RiverCtrlProto.socNameBytes ~/ 4,
      stride: 4,
      description: 'SoC name in ASCII, padded with zero bytes.',
      fields: [
        HarborField(
          'CHARS',
          bit: 0,
          width: 32,
          access: HarborAccess.ro,
          source: HarborFieldSource.live,
          description: 'Four characters, the first in bits 7:0.',
        ),
      ],
    ),
    _const(
      'CORE',
      RiverCtrlProto.regCore,
      coreType | hartCount << 8,
      'Core type in bits 7:0 and hart count in bits 15:8.',
    ),
    _const(
      'TRANSPORTS',
      RiverCtrlProto.regTransports,
      1,
      'Bit 0 is the JTAG chain.',
    ),
  ],
);
