import 'package:river/river.dart';
import 'package:rohd/rohd.dart';

/// High when [addr] is in a device region of [pma].
///
/// A device on a bus with no read strobes finds the register of a read from
/// the address, so an access to a device must keep its byte address on the
/// bus. An access to memory keeps the word address.
Logic riverDeviceAddress(Logic addr, HarborPmaConfig pma) {
  Logic hit = Const(0);
  for (final region in pma.regions) {
    if (region.memoryType != HarborPmaMemoryType.io || region.size <= 0) {
      continue;
    }
    hit = hit | riverAddressInRange(addr, region.start, region.size);
  }
  return hit;
}

/// True when [addr] is one of the [size] bytes from [start].
///
/// The range is split into blocks that are a power of two in size and
/// aligned to that size. Each block is an equality test on the upper address
/// bits, so the result has no carry chain. A range that needs many blocks
/// uses two magnitude compares.
Logic riverAddressInRange(Logic addr, int start, int size) {
  final blocks = <(int, int)>[];
  var base = start;
  var left = size;
  while (left > 0 && blocks.length <= 8) {
    var bits = left.bitLength - 1;
    while (bits > 0 && base & ((1 << bits) - 1) != 0) {
      bits--;
    }
    blocks.add((base, bits));
    base += 1 << bits;
    left -= 1 << bits;
  }
  if (left > 0) {
    final last = BigInt.from(start) + BigInt.from(size - 1);
    return addr.gte(Const(start, width: addr.width)) &
        addr.lte(Const(last, width: addr.width));
  }
  Logic hit = Const(0);
  for (final (blockBase, bits) in blocks) {
    hit =
        hit |
        (bits >= addr.width
            ? Const(1)
            : addr
                  .getRange(bits, addr.width)
                  .eq(Const(blockBase >> bits, width: addr.width - bits)));
  }
  return hit;
}

/// Serialized physical-memory stage. Translation and permission checks happen
/// upstream. Walks bypass allocation; walker writes invalidate D-cache copies
/// of page tables (including hardware A/D updates).
///
/// Hold request metadata until a response. PMAs gate line allocation, not the
/// architectural permission/fault policy for bypassed requests. Reset must
/// reset the external bus backend as well; flush preserves accepted bus work.
///
/// A line refill is one burst on the bus side. `cyc` stays high for the
/// burst, `addr` is the address of the current beat and `len` is the beat
/// count minus one. Each beat ends with `ack` or `error`. After an error the
/// stage drops `cyc` and fails the remaining beats itself.
///
/// With the three invalidate inputs the data cache has a snoop port for the
/// masters that write memory behind the core. See [HarborDmaSnoop]. The
/// stage then has the outputs `inval_busy` and `fill_line` for the snoop.
class RiverPhysicalL1 extends Module {
  RiverPhysicalL1(
    Logic clk,
    Logic reset,
    Logic valid,
    Logic addr,
    Logic write,
    Logic data,
    Logic size,
    Logic fetch,
    Logic walk,
    Logic flush,
    Logic ack,
    Logic error,
    Logic rdata, {
    required HarborL1CacheConfig config,
    required HarborPmaConfig pma,
    HarborDeviceTarget? target,
    Logic? invalValid,
    Logic? invalAddr,
    Logic? invalHold,
  }) {
    final xlen = addr.width;
    final laneBits = (xlen ~/ 8 - 1).bitLength;
    for (final bytes in [
      config.d!.lineSize,
      if (config.i != null) config.i!.lineSize,
    ]) {
      if (bytes < xlen ~/ 8 || bytes > 4096 || (bytes & (bytes - 1)) != 0) {
        throw ArgumentError(
          'Physical L1 lines must fit one translation page and contain whole beats',
        );
      }
    }
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    valid = addInput('valid', valid);
    addr = addInput('request_addr', addr, width: xlen);
    write = addInput('write', write);
    data = addInput('request_data', data, width: xlen);
    size = addInput('size', size, width: 3);
    fetch = addInput('fetch', fetch);
    walk = addInput('walk', walk);
    flush = addInput('flush', flush);
    ack = addInput('ack', ack);
    error = addInput('error', error);
    rdata = addInput('rdata', rdata, width: xlen);
    // Refills may read beyond the architectural operand. Admit a cache only
    // when its ENTIRE line lies in explicit, readable, idempotent RAM and the
    // physical beat width is supported. Unknown/partial/device regions bypass.
    // BigInt validation avoids host-int overflow hiding malformed overlaps.
    final regions = [...pma.regions]
      ..sort((a, b) => a.start.compareTo(b.start));
    var previousEnd = BigInt.zero;
    for (final region in regions) {
      final start = BigInt.from(region.start);
      final end = start + BigInt.from(region.size);
      if (start < previousEnd ||
          region.size <= 0 ||
          end > (BigInt.one << xlen)) {
        throw ArgumentError('Invalid or overlapping physical cache PMA region');
      }
      previousEnd = end;
    }
    Logic cacheableLine(int bytes, {required bool executable}) {
      final base = addr & ~Const(bytes - 1, width: xlen);
      Logic allowed = Const(0);
      for (final region in regions) {
        if (region.memoryType != HarborPmaMemoryType.memory ||
            !region.readable ||
            !region.idempotent ||
            (executable && !region.executable) ||
            !region.accessWidths.contains(xlen ~/ 8) ||
            region.size < bytes) {
          continue;
        }
        final last =
            BigInt.from(region.start) +
            BigInt.from(region.size) -
            BigInt.from(bytes);
        // A region made of whole lines holds the line of each address in it.
        allowed =
            allowed |
            (region.start % bytes == 0 && region.size % bytes == 0
                ? riverAddressInRange(addr, region.start, region.size)
                : base.gte(Const(region.start, width: xlen)) &
                      base.lte(Const(last, width: xlen)));
      }
      return allowed;
    }

    final selectI =
        (config.i == null
            ? Const(0)
            : cacheableLine(config.i!.lineSize, executable: true)) &
        ~walk &
        fetch;
    final selectD =
        cacheableLine(config.d!.lineSize, executable: false) & ~walk & ~fetch;
    final bypass = ~selectI & ~selectD;

    final done = Logic(name: 'memoryDone');
    final success = Logic(name: 'memorySuccess');
    final result = Logic(name: 'memoryResult', width: xlen);
    final active = Logic(name: 'memoryActive');
    final busAddr = Logic(name: 'memoryAddr', width: xlen);
    final busWrite = Logic(name: 'memoryWrite');
    final busData = Logic(name: 'memoryData', width: xlen);
    final busSize = Logic(name: 'memorySize', width: 3);
    final busLen = Logic(name: 'memoryLen', width: harborL1MemLenWidth);
    // The request is a bypassed access to a device region.
    final busDevice = Logic(name: 'memoryDevice');
    final beat = Logic(name: 'memoryBeat', width: harborL1MemLenWidth);
    final last = Logic(name: 'memoryLast');
    // An earlier beat of this burst had an error, so the bus cycle is over.
    final aborted = Logic(name: 'memoryAborted');
    // Owner survives flushes while an accepted external operation drains.
    final owner = Logic(name: 'memoryOwner', width: 2);
    final iDone = done & owner.eq(1);
    final dDone = done & owner.eq(2);

    HarborL1ICache? icache;
    if (config.i != null) {
      icache = HarborL1ICache(
        config: config.i!,
        xlen: xlen,
        reqAddrBits: xlen,
        target: target,
      );
      icache.input('clk').srcConnection! <= clk;
      icache.input('reset').srcConnection! <= reset;
      icache.input('req_addr').srcConnection! <= addr;
      icache.input('req_valid').srcConnection! <= valid & selectI;
      icache.input('flush').srcConnection! <= flush;
      icache.input('mem_done').srcConnection! <= iDone;
      icache.input('mem_valid').srcConnection! <= success;
      icache.input('mem_last').srcConnection! <= last;
      icache.input('mem_fault').srcConnection! <= Const(0);
      icache.input('mem_rdata').srcConnection! <= result;
    }
    final dcache = HarborL1DCache(
      config: config.d!,
      xlen: xlen,
      reqAddrBits: xlen,
      cacheableBase: 0,
      // Translation and the PMA check come before this stage, so one way
      // can be larger than a page.
      physicalAddresses: true,
      snoop: invalValid != null,
      memFaultIn: Const(0),
      target: target,
    );
    dcache.input('clk').srcConnection! <= clk;
    dcache.input('reset').srcConnection! <= reset;
    dcache.input('req_addr').srcConnection! <= addr;
    dcache.input('req_valid').srcConnection! <= valid & selectD;
    dcache.input('req_write').srcConnection! <= write;
    dcache.input('req_data').srcConnection! <= data;
    dcache.input('req_size').srcConnection! <= size;
    if (invalValid != null) {
      dcache.invalValid.srcConnection! <= addInput('inval_valid', invalValid);
      dcache.invalAddr.srcConnection! <=
          addInput('inval_addr', invalAddr!, width: xlen);
      dcache.invalHold.srcConnection! <= addInput('inval_hold', invalHold!);
      addOutput('inval_busy') <= dcache.invalBusy;
      addOutput('fill_line', width: xlen) <= dcache.fillLine;
      // A store to a line that the cache can hold goes through the cache,
      // and the snoop drops the lines that other masters write. Only a page
      // table write by the walker changes cached memory with no notice.
      dcache.input('flush').srcConnection! <= flush | (valid & walk & write);
    } else {
      dcache.input('flush').srcConnection! <= flush | (valid & bypass & write);
    }

    dcache.input('mem_done').srcConnection! <= dDone;
    dcache.input('mem_valid').srcConnection! <= success;
    dcache.input('mem_last').srcConnection! <= last;
    // D-cache bypass responses are lane-zero; refill beats are aligned.
    dcache.input('mem_rdata').srcConnection! <=
        result >>>
            [busAddr.getRange(0, laneBits), Const(0, width: 3)].swizzle();
    final iEn = icache?.memEn ?? Const(0);
    final dEn = dcache.memEn;
    final bypassEn = valid & bypass;
    final request = iEn | dEn | bypassEn;
    final requestAddr = mux<Logic>(
      iEn,
      icache?.memAddr ?? addr,
      mux<Logic>(dEn, dcache.memAddr, addr),
    );
    final requestWrite = mux<Logic>(
      iEn,
      Const(0),
      mux<Logic>(dEn, dcache.memWe, write),
    );
    final requestData = mux<Logic>(dEn, dcache.memWdata, data);
    final requestSize = mux<Logic>(
      iEn,
      Const(laneBits, width: 3),
      mux<Logic>(dEn, dcache.memSize, size),
    );
    final requestLen = mux<Logic>(
      iEn,
      icache?.memLen ?? Const(0, width: harborL1MemLenWidth),
      mux<Logic>(dEn, dcache.memLen, Const(0, width: harborL1MemLenWidth)),
    );
    final lastBeat = beat.eq(busLen);
    Sequential(clk, [
      If(
        reset,
        then: [
          active < 0,
          done < 0,
          success < 0,
          result < 0,
          owner < 0,
          busAddr < 0,
          busWrite < 0,
          busData < 0,
          busSize < 0,
          busDevice < 0,
          busLen < 0,
          beat < 0,
          last < 0,
          aborted < 0,
        ],
        orElse: [
          done < 0,
          If(
            active,
            then: [
              // One response for each beat. The owner stays until the last.
              If(
                aborted | ack | error,
                then: [
                  done < 1,
                  success < ~error & ~aborted,
                  result < rdata,
                  last < lastBeat,
                  If(
                    lastBeat,
                    then: [active < 0, aborted < 0],
                    orElse: [
                      beat < beat + 1,
                      busAddr < busAddr + (xlen ~/ 8),
                      If(error, then: [aborted < 1]),
                    ],
                  ),
                ],
              ),
            ],
            orElse: [
              // Completion bubble lets a refill end or a bypass withdraw.
              If(
                ~done & request,
                then: [
                  active < 1,
                  beat < 0,
                  busLen < requestLen,
                  busAddr < requestAddr,
                  busWrite < requestWrite,
                  busData < requestData,
                  busSize < requestSize,
                  busDevice < ~iEn & ~dEn & riverDeviceAddress(addr, pma),
                  owner <
                      mux<Logic>(
                        iEn,
                        Const(1, width: 2),
                        mux<Logic>(dEn, Const(2, width: 2), Const(0, width: 2)),
                      ),
                ],
              ),
            ],
          ),
        ],
      ),
    ]);
    final iOk = icache?.respValid ?? Const(0);
    final iErr = icache?.respFault ?? Const(0);
    final dOk = dcache.respValid;
    final dErr = dcache.respFault;
    final bypassDone = done & owner.eq(0);
    // Page walks and A/D writebacks bypass both caches.
    addOutput('bypass_done') <= valid & bypassDone;
    addOutput('bypass_ack') <= valid & bypassDone & success;
    addOutput('bypass_data', width: xlen) <= result;
    // Instruction, data, and bypass selections are mutually exclusive.
    // Combine their responses in parallel so a cache hit does not pass
    // through the other cache's select mux.
    final responseI = valid & selectI;
    final responseD = valid & selectD;
    final responseBypass = bypassEn & bypassDone;
    addOutput('response_ack') <=
        ((responseI & iOk) | (responseD & dOk) | (responseBypass & success));
    addOutput('response_error') <=
        ((responseI & iErr) | (responseD & dErr) | (responseBypass & ~success));
    addOutput('fetch_ack') <=
        (responseI & iOk & ~iErr) | (fetch & responseBypass & success);
    addOutput('data_ack') <=
        (responseD & dOk) | (~fetch & responseBypass & success);
    // The upstream MMU still performs its existing lane extraction.
    final laneShift = [
      addr.getRange(0, laneBits),
      Const(0, width: 3),
    ].swizzle();
    addOutput('response_data', width: xlen) <=
        mux<Logic>(
          selectI,
          icache?.respData ?? result,
          mux<Logic>(selectD, dcache.respData << laneShift, result),
        );
    // Performance events, passed up for the mhpmcounter CSRs. The stall lines
    // are held for the whole miss, so they count cycles, and the access and
    // miss lines are one-cycle pulses, so they count events.
    addOutput('perf_i_access') <= (icache?.perfAccess ?? Const(0));
    addOutput('perf_i_miss') <= (icache?.perfMiss ?? Const(0));
    addOutput('perf_i_stall') <= (icache?.miss ?? Const(0));
    addOutput('perf_d_access') <= dcache.perfAccess;
    addOutput('perf_d_miss') <= dcache.perfMiss;
    addOutput('perf_d_stall') <= dcache.miss;

    addOutput('cyc') <= active & ~aborted;
    addOutput('len', width: harborL1MemLenWidth) <= busLen;
    addOutput('last') <= lastBeat;
    // The byte offset of a device access in its bus word, else 0.
    addOutput('lane', width: laneBits) <=
        mux(
          busDevice,
          busAddr.getRange(0, laneBits),
          Const(0, width: laneBits),
        );

    addOutput('we') <= busWrite;
    addOutput('addr', width: xlen) <=
        [busAddr.getRange(laneBits, xlen), Const(0, width: laneBits)].swizzle();
    addOutput('data', width: xlen) <=
        busData <<
            [busAddr.getRange(0, laneBits), Const(0, width: 3)].swizzle();
    final lanes = xlen ~/ 8;
    final mask = mux<Logic>(
      busSize.eq(0),
      Const(1, width: lanes),
      mux<Logic>(
        busSize.eq(1),
        Const(3, width: lanes),
        mux<Logic>(
          busSize.eq(2),
          Const(15, width: lanes),
          Const((1 << lanes) - 1, width: lanes),
        ),
      ),
    );
    addOutput('sel', width: lanes) <= mask << busAddr.getRange(0, laneBits);
  }
}
