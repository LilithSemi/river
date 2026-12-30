import 'package:river/river.dart';
import 'package:river_adl/river_adl.dart';

/// The boot ROM program of a chip that runs code in place from flash.
///
/// The flash starts with a header of two words: [magic], then the length in
/// bytes of the image that follows the header. With a valid header the
/// program jumps to the image at `flashBase` + [headerBytes]. With a bad or
/// blank header it stays in a loop at [parkLabel], where a debugger can halt
/// the hart.
///
/// At the jump a0 and a1 are 0. Every other register, sp included, is
/// undefined, so the startup code of the image must set sp.
///
/// The flash controller needs no setup for XIP. It holds the first read
/// until its startup sequence ends.
class RiverFlashBoot extends Module {
  /// "RFB1" in little endian.
  static const magic = 0x31424652;
  static const headerBytes = 8;
  static const parkLabel = 'park';

  @override
  final RiscVIsaConfig isa;

  RiverFlashBoot({
    required this.isa,
    required int flashBase,
    required int flashSize,
  }) {
    if (flashSize <= headerBytes) {
      throw ArgumentError.value(
        flashSize,
        'flashSize',
        'must be more than the $headerBytes byte header',
      );
    }
    final park = Label(parkLabel);
    register(Register.x10).bind(li(flashBase));
    register(Register.x11).bind(lw(register(Register.x10)));
    register(Register.x12).bind(li(magic));
    bne(register(Register.x11), register(Register.x12), park);
    register(Register.x13).bind(lw(register(Register.x10), offset: 4));
    beq(register(Register.x13), zero, park);
    register(Register.x14).bind(li(flashSize - headerBytes));
    bltu(register(Register.x14), register(Register.x13), park);
    register(Register.x5).bind(addi(register(Register.x10), headerBytes));
    register(Register.x10).bind(li(0));
    register(Register.x11).bind(li(0));
    jalr(register(Register.x5));
    placeLabel(park);
    jal(park);
  }
}
