import 'package:river_hdl/river_hdl.dart';
import 'package:test/test.dart';

/// One request that the port took.
class PortRequest {
  final int addr;
  final BigInt data;
  PortRequest(this.addr, this.data);
}

/// A single-outstanding [DataPortInterface] model. It takes a request when it
/// sees en, answers [latency] cycles later with a one-cycle done, and ignores
/// the port in the done cycle. A request where [fault] is true gets done with
/// valid low. With [readData] the model drives the port data (a read port),
/// with junk outside the done cycle. Without it the model checks that the
/// request data stays the same until done (a write port).
class PortModel {
  final DataPortInterface port;
  final int Function(int addr) latency;
  final bool Function(int addr) fault;
  final BigInt Function(int addr)? readData;

  final requests = <PortRequest>[];
  final doneCycles = <int>[];
  var cycle = 0;
  var busy = false;
  var remaining = 0, capAddr = 0;
  var capData = BigInt.zero;

  /// True when the request gets its done in this cycle.
  var doneNow = false;

  PortModel(
    this.port, {
    required this.latency,
    required this.fault,
    this.readData,
  });

  /// Puts done, valid and the read data. Call it before the other inputs of
  /// the cycle.
  void respond() {
    doneNow = false;
    if (busy) {
      remaining--;
      doneNow = remaining == 0;
    }
    final err = doneNow && fault(capAddr);
    port.done.put(doneNow ? 1 : 0);
    port.valid.put(doneNow && !err ? 1 : 0);
    final rd = readData;
    if (rd != null) {
      port.data.put(
        doneNow && !err
            ? rd(capAddr)
            : BigInt.parse('a5c3a5c3a5c3a5c3', radix: 16) &
                  ((BigInt.one << port.dataWidth) - BigInt.one),
      );
    }
  }

  /// Checks the port and takes a new request. Call it after the inputs of
  /// the cycle settle.
  void sample() {
    final en = port.en.value;
    expect(en.isValid, isTrue, reason: 'en is X at cycle $cycle');
    if (doneNow) {
      busy = false;
      doneCycles.add(cycle);
    } else if (busy) {
      expect(en.toBool(), isTrue, reason: 'en dropped at cycle $cycle');
      expect(
        port.addr.value.toInt(),
        capAddr,
        reason: 'addr changed at cycle $cycle',
      );
      if (readData == null) {
        expect(
          port.data.value.toBigInt(),
          capData,
          reason: 'data changed at cycle $cycle',
        );
      }
    } else if (en.toBool()) {
      capAddr = port.addr.value.toInt();
      capData = readData == null ? port.data.value.toBigInt() : BigInt.zero;
      requests.add(PortRequest(capAddr, capData));
      busy = true;
      remaining = latency(capAddr);
    }
  }

  void tick() => cycle++;
}
