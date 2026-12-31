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
    // A read by the page table walker goes through the data cache.
    bool walkCache = false,
    // A second port for instruction fetches, straight to the instruction
    // cache. Fetches that the cache cannot hold still use the main port.
    Logic? fetchValid,
    Logic? fetchAddr,
    Logic? retryAddr,
    // High to send the store slot to the bus now, for a fence.
    Logic? storeDrain,
    // High for an exclusive data access. It goes around the data cache and
    // the store slot, and the bus output `lock` is high for it.
    Logic? exclusive,
    // A second data port for loads, straight to the data cache. The MMU
    // uses it only while the main port is idle.
    Logic? loadValid,
    Logic? loadAddr,
    // High while the main port has no request and a load waits. It selects
    // the load address, so the address does not wait for loadValid.
    // loadValid implies it.
    Logic? loadSelect,
  }) {
    // The address can be narrower than a data word. The caches have ports
    // of the data width, so an address is extended for them.
    final xlen = data.width;
    final aw = addr.width;
    if (aw > xlen) throw ArgumentError('Address wider than the data word');
    Logic wide(Logic a) => aw < xlen ? a.zeroExtend(xlen) : a;
    Logic low(Logic a) => aw < xlen ? a.getRange(0, aw) : a;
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
    addr = addInput('request_addr', addr, width: aw);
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
      if (start < previousEnd || region.size <= 0 || end > (BigInt.one << aw)) {
        throw ArgumentError('Invalid or overlapping physical cache PMA region');
      }
      previousEnd = end;
    }
    Logic cacheableLine(int bytes, {required bool executable, Logic? at}) {
      final where = at ?? addr;
      final base = where & ~Const(bytes - 1, width: aw);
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
                ? riverAddressInRange(where, region.start, region.size)
                : base.gte(Const(region.start, width: aw)) &
                      base.lte(Const(last, width: aw)));
      }
      return allowed;
    }

    // Address bits that a cache tag must hold. A request reaches a cache only
    // when its line is in a region of memory, so the bits above the highest
    // such region are zero in each request.
    var tagAddrBits = 1;
    for (final region in regions) {
      if (region.memoryType != HarborPmaMemoryType.memory) continue;
      final last = BigInt.from(region.start) + BigInt.from(region.size - 1);
      if (last.bitLength > tagAddrBits) tagAddrBits = last.bitLength;
    }
    // With no memory region nothing reaches a cache, and a tag needs a bit
    // above the index of the largest cache.
    final indexBits = [
      config.d!.size ~/ config.d!.ways,
      if (config.i != null) config.i!.size ~/ config.i!.ways,
    ].reduce((a, b) => a > b ? a : b).bitLength;
    if (tagAddrBits <= indexBits || tagAddrBits > aw) tagAddrBits = aw;

    final fast = fetchValid != null && config.i != null;
    // With the fetch port, the instruction cache serves only that port. A
    // fetch on the main port goes to memory.
    final selectI =
        (config.i == null || fast
            ? Const(0)
            : cacheableLine(config.i!.lineSize, executable: true)) &
        ~walk &
        fetch;
    final cacheableD = cacheableLine(config.d!.lineSize, executable: false);
    final loadV = loadValid == null ? null : addInput('load_valid', loadValid);
    final loadA = loadValid == null
        ? null
        : addInput('load_addr', loadAddr!, width: aw);
    final loadS = loadValid == null
        ? null
        : addInput('load_select', loadSelect ?? loadValid);
    if (loadA != null) {
      addOutput('load_cacheable') <=
          cacheableLine(config.d!.lineSize, executable: false, at: loadA);
    }
    final excl = exclusive == null
        ? Const(0)
        : addInput('exclusive', exclusive);
    final selectD =
        (walkCache
            ? cacheableD & mux(walk, ~write, ~fetch)
            : cacheableD & ~walk & ~fetch) &
        ~excl;
    final bypass = ~selectI & ~selectD;
    Logic? fastValid;
    Logic? fastAddr;
    Logic? fastSel;
    if (fast) {
      fastValid = addInput('fetch_valid', fetchValid);
      fastAddr = addInput('fetch_addr', fetchAddr!, width: aw);
      fastSel = cacheableLine(
        config.i!.lineSize,
        executable: true,
        at: fastAddr,
      ).named('fetchCacheable');
      addOutput('fetch_cacheable') <= fastSel;
      if (retryAddr != null) {
        addOutput('retry_cacheable') <=
            cacheableLine(
              config.i!.lineSize,
              executable: true,
              at: addInput('retry_addr', retryAddr, width: aw),
            );
      }
    }
    final slowI = valid & selectI;

    final done = Logic(name: 'memoryDone');
    final success = Logic(name: 'memorySuccess');
    final result = Logic(name: 'memoryResult', width: xlen);
    final active = Logic(name: 'memoryActive');
    final busAddr = Logic(name: 'memoryAddr', width: aw);
    final busWrite = Logic(name: 'memoryWrite');
    final busData = Logic(name: 'memoryData', width: xlen);
    final busSize = Logic(name: 'memorySize', width: 3);
    final busLen = Logic(name: 'memoryLen', width: harborL1MemLenWidth);
    // The request is a bypassed access to a device region.
    final busDevice = Logic(name: 'memoryDevice');
    final busLock = Logic(name: 'memoryLock');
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
        reqAddrBits: tagAddrBits,
        target: target,
      );
      icache.input('clk').srcConnection! <= clk;
      icache.input('reset').srcConnection! <= reset;
      icache.input('req_addr').srcConnection! <=
          (fast ? wide(fastAddr!) : wide(addr));
      icache.input('req_valid').srcConnection! <=
          (fast ? fastValid! & fastSel! : slowI);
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
      physAddrBits: aw,
      cacheAddrBits: tagAddrBits,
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
    dcache.input('req_addr').srcConnection! <=
        (loadV == null ? addr : mux<Logic>(loadS!, loadA!, addr));
    dcache.input('req_valid').srcConnection! <=
        (loadV == null ? valid & selectD : loadV | (valid & selectD));
    dcache.input('req_write').srcConnection! <=
        (loadV == null ? write : write & ~loadV);
    dcache.input('req_data').srcConnection! <= data;
    dcache.input('req_size').srcConnection! <=
        (loadV == null ? size : mux<Logic>(loadS!, Const(3, width: 3), size));
    // An exclusive store does not go through the data cache, so its line must
    // leave the cache. With no snoop port the bypass store flushes the cache.
    // With the snoop port the stage sends the line as an invalidate in a
    // cycle with no snoop, and the store waits until the line is clear.
    Logic exclWait = Const(0);
    if (invalValid != null) {
      final snoopValid = addInput('inval_valid', invalValid);
      final snoopAddr = addInput('inval_addr', invalAddr!, width: aw);
      final exclStore = (valid & excl & write).named('exclStore');
      final exclSent = Logic(name: 'exclInvalSent');
      final exclAge = Logic(name: 'exclInvalAge', width: 2);
      final exclInval = (exclStore & ~exclSent & ~snoopValid).named(
        'exclInval',
      );
      Sequential(clk, [
        If(
          reset | ~exclStore,
          then: [exclSent < 0, exclAge < 0],
          orElse: [
            If(exclInval, then: [exclSent < 1]),
            If(exclSent & ~exclAge.eq(2), then: [exclAge < exclAge + 1]),
          ],
        ),
      ]);
      // The clear of the line comes two cycles after the invalidate.
      exclWait = (exclStore & ~(exclSent & exclAge.eq(2))).named('exclWait');
      dcache.invalValid.srcConnection! <= snoopValid | exclInval;
      dcache.invalAddr.srcConnection! <= mux(snoopValid, snoopAddr, addr);
      dcache.invalHold.srcConnection! <= addInput('inval_hold', invalHold!);
      addOutput('inval_busy') <= dcache.invalBusy;
      addOutput('fill_line', width: aw) <= low(dcache.fillLine);
      // A store to a line that the cache can hold goes through the cache,
      // and the snoop drops the lines that other masters write. Only a page
      // table write by the walker changes cached memory with no notice.
      dcache.input('flush').srcConnection! <= flush | (valid & walk & write);
    } else {
      dcache.input('flush').srcConnection! <= flush | (valid & bypass & write);
    }

    // A store from the data cache goes into a slot that holds one
    // doubleword, and the cache gets its answer in the next cycle. Later
    // stores to that doubleword join the slot while the bus is busy. The
    // slot goes first on the bus, so each later access sees its bytes.
    final lanes = xlen ~/ 8;
    Logic sizeMask(Logic s) => mux<Logic>(
      s.eq(0),
      Const(1, width: lanes),
      mux<Logic>(
        s.eq(1),
        Const(3, width: lanes),
        mux<Logic>(
          s.eq(2),
          Const(15, width: lanes),
          Const((1 << lanes) - 1, width: lanes),
        ),
      ),
    );
    final slotValid = Logic(name: 'storeSlotValid');
    final slotAddr = Logic(name: 'storeSlotAddr', width: aw);
    final slotData = Logic(name: 'storeSlotData', width: xlen);
    final slotMask = Logic(name: 'storeSlotMask', width: lanes);
    final slotAnswer = Logic(name: 'storeSlotAnswer');
    final busMerged = Logic(name: 'memoryMerged');
    final busMask = Logic(name: 'memoryMask', width: lanes);
    final storeAt = low(dcache.memAddr);
    final storeLane = storeAt.getRange(0, laneBits);
    final storeWord = [
      storeAt.getRange(laneBits, aw),
      Const(0, width: laneBits),
    ].swizzle().named('storeWord');
    final storeMask = (sizeMask(dcache.memSize) << storeLane).named(
      'storeMask',
    );
    final storeBits = [
      for (var i = 0; i < lanes; i++) storeMask[i].replicate(8),
    ].rconcat();
    final storeData =
        dcache.memWdata << [storeLane, Const(0, width: 3)].swizzle();
    // The slot waits for more stores to its doubleword. It goes on the bus
    // when another access needs the bus, on a flush, or when it is old.
    final slotNeed = Logic(name: 'storeSlotNeed');
    final slotAge = Logic(name: 'storeSlotAge', width: 6);
    final drainNow = storeDrain == null
        ? Const(0)
        : addInput('store_drain', storeDrain);
    final otherStore =
        (dcache.memEn & dcache.memWe & ~slotAnswer & ~slotAddr.eq(storeWord))
            .named('storeSlotOther');
    final slotIssue =
        (~active &
                ~done &
                slotValid &
                (slotNeed | otherStore | flush | drainNow | slotAge.eq(63)))
            .named('storeSlotIssue');
    final slotFresh = (~slotValid | slotIssue).named('storeSlotFresh');
    final slotTake =
        (dcache.memEn &
                dcache.memWe &
                ~slotAnswer &
                (slotFresh | slotAddr.eq(storeWord)))
            .named('storeSlotTake');
    Sequential(clk, [
      If(
        reset,
        then: [slotValid < 0, slotAnswer < 0, slotMask < 0, slotAge < 0],
        orElse: [
          slotAnswer < slotTake,
          slotAge <
              mux<Logic>(
                slotTake,
                Const(0, width: 6),
                mux<Logic>(slotAge.eq(63), slotAge, slotAge + 1),
              ),
          If(
            slotTake,
            then: [
              slotValid < 1,
              slotAddr < storeWord,
              If(
                slotFresh,
                then: [slotData < storeData, slotMask < storeMask],
                orElse: [
                  slotData <
                      ((slotData & ~storeBits) | (storeData & storeBits)),
                  slotMask < (slotMask | storeMask),
                ],
              ),
            ],
            orElse: [
              If(slotIssue, then: [slotValid < 0]),
            ],
          ),
        ],
      ),
    ]);

    dcache.input('mem_done').srcConnection! <= dDone | slotAnswer;
    dcache.input('mem_valid').srcConnection! <= success | slotAnswer;
    dcache.input('mem_last').srcConnection! <= last | slotAnswer;
    // D-cache bypass responses are lane-zero; refill beats are aligned.
    dcache.input('mem_rdata').srcConnection! <=
        result >>>
            [busAddr.getRange(0, laneBits), Const(0, width: 3)].swizzle();
    // On a flush a cache drops its refill and then waits for the answer to
    // it. A refill that the stage did not take before the flush is held here
    // until it is taken, so that the answer comes.
    final take = (~active & ~done).named('memoryTake');
    final iHeld = Logic(name: 'iRefillHeld');
    final iHeldAddr = Logic(name: 'iRefillAddr', width: aw);
    final iHeldLen = Logic(name: 'iRefillLen', width: harborL1MemLenWidth);
    final dHeld = Logic(name: 'dRefillHeld');
    final dHeldAddr = Logic(name: 'dRefillAddr', width: aw);
    final dHeldLen = Logic(name: 'dRefillLen', width: harborL1MemLenWidth);
    final dHeldSize = Logic(name: 'dRefillSize', width: 3);
    final iRaw = icache?.memEn ?? Const(0);
    final dRead = (dcache.memEn & ~dcache.memWe).named('dRefill');
    final iEn = (iRaw | iHeld).named('iRequest');
    final dEn = (dRead | dHeld).named('dRequest');
    final iAddr = mux<Logic>(
      iHeld,
      iHeldAddr,
      icache == null ? addr : low(icache.memAddr),
    );
    final iLen = mux<Logic>(
      iHeld,
      iHeldLen,
      icache?.memLen ?? Const(0, width: harborL1MemLenWidth),
    );
    final dAddr = mux<Logic>(dHeld, dHeldAddr, low(dcache.memAddr));
    final dLen = mux<Logic>(dHeld, dHeldLen, dcache.memLen);
    final dSize = mux<Logic>(dHeld, dHeldSize, dcache.memSize);
    final iServed = ((active | done) & owner.eq(1)).named('iServed');
    final dServed = ((active | done) & owner.eq(2)).named('dServed');
    final iTake = (take & ~slotValid & iEn).named('iTake');
    final dTake = (take & ~slotValid & ~iEn & dEn).named('dTake');
    Sequential(clk, [
      If(
        reset,
        then: [iHeld < 0, dHeld < 0],
        orElse: [
          If(
            iTake,
            then: [iHeld < 0],
            orElse: [
              If(
                iRaw & flush & ~iServed & ~iHeld,
                then: [iHeld < 1, iHeldAddr < iAddr, iHeldLen < iLen],
              ),
            ],
          ),
          If(
            dTake,
            then: [dHeld < 0],
            orElse: [
              If(
                dRead &
                    dcache.input('flush').srcConnection! &
                    ~dServed &
                    ~dHeld,
                then: [
                  dHeld < 1,
                  dHeldAddr < dAddr,
                  dHeldLen < dLen,
                  dHeldSize < dSize,
                ],
              ),
            ],
          ),
        ],
      ),
    ]);
    final bypassEn = valid & bypass & ~exclWait;
    final request = iEn | dEn | bypassEn;
    slotNeed <= iEn | dEn | (valid & bypass);
    final requestAddr = mux<Logic>(iEn, iAddr, mux<Logic>(dEn, dAddr, addr));
    final requestWrite = mux<Logic>(
      iEn,
      Const(0),
      mux<Logic>(dEn, Const(0), write),
    );
    final requestData = mux<Logic>(dEn, dcache.memWdata, data);
    final requestSize = mux<Logic>(
      iEn,
      Const(laneBits, width: 3),
      mux<Logic>(dEn, dSize, size),
    );
    final requestLen = mux<Logic>(
      iEn,
      iLen,
      mux<Logic>(dEn, dLen, Const(0, width: harborL1MemLenWidth)),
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
          busLock < 0,
          beat < 0,
          last < 0,
          aborted < 0,
          busMerged < 0,
          busMask < 0,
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
                slotIssue,
                then: [
                  active < 1,
                  beat < 0,
                  busLen < 0,
                  busAddr < slotAddr,
                  busWrite < 1,
                  busData < slotData,
                  busSize < laneBits,
                  busDevice < 0,
                  busMerged < 1,
                  busLock < 0,
                  busMask < slotMask,
                  owner < 3,
                ],
                orElse: [
                  If(
                    ~done & request,
                    then: [
                      busMerged < 0,
                      active < 1,
                      beat < 0,
                      busLen < requestLen,
                      busAddr < requestAddr,
                      busWrite < requestWrite,
                      busData < requestData,
                      busSize < requestSize,
                      busDevice < ~iEn & ~dEn & riverDeviceAddress(addr, pma),
                      busLock < ~iEn & ~dEn & excl,
                      owner <
                          mux<Logic>(
                            iEn,
                            Const(1, width: 2),
                            mux<Logic>(
                              dEn,
                              Const(2, width: 2),
                              Const(0, width: 2),
                            ),
                          ),
                    ],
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
    if (fast) {
      final fastOn = (fastValid! & fastSel!).named('fastFetchOn');
      addOutput('fetch_ack') <= fastOn & iOk;
      addOutput('fetch_error') <= fastOn & iErr;
      addOutput('fetch_data', width: xlen) <= icache!.respData;
    }
    // A store stays in the data cache until memory answers it, also when the
    // requester went away. Each data answer in that time is the answer of
    // that store, so nobody gets it.
    final storeLive = dcache.memEn & dcache.memWe;
    final storeAsked = valid & selectD & write;
    final orphanR = Logic(name: 'orphanR');
    final orphan = (orphanR | (storeLive & ~storeAsked)).named('orphan');
    Sequential(clk, [
      If(
        reset,
        then: [orphanR < 0],
        orElse: [
          If(
            dcache.respValid | dcache.respFault,
            then: [orphanR < 0],
            orElse: [
              If(storeLive & ~storeAsked, then: [orphanR < 1]),
            ],
          ),
        ],
      ),
    ]);
    addOutput('store_taken') <= storeLive & storeAsked & ~orphanR;
    // High when no store of the data cache goes into the slot, waits in it
    // or is on the bus. A store that the bus took can still wait for its
    // answer.
    addOutput('stores_idle') <= ~storeLive & ~slotValid & ~(active & busWrite);
    final dOk = dcache.respValid & ~orphan;
    final dErr = dcache.respFault & ~orphan;
    if (loadV != null) {
      addOutput('load_ack') <= loadV & dOk;
      addOutput('load_error') <= loadV & dErr;
      // The data cache gives the addressed bytes at bit 0.
      addOutput('load_data', width: xlen) <= dcache.respData;
    }
    final bypassDone = done & owner.eq(0);
    final answered = Logic(name: 'memoryAnswered');
    addOutput('response_ack') <=
        valid &
            mux<Logic>(
              selectI,
              iOk,
              mux<Logic>(selectD, dOk, bypassDone & success),
            );
    addOutput('response_error') <=
        valid &
            mux<Logic>(
              selectI,
              iErr,
              mux<Logic>(selectD, dErr, bypassDone & ~success),
            );
    answered <= output('response_ack') | output('response_error');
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
    // Performance events, passed up for the mhpmcounter CSRs. The access and
    // miss lines are one-cycle pulses, so they count events. The stall lines
    // are high while a request waits for its answer, so they count cycles.
    addOutput('perf_i_access') <= (icache?.perfAccess ?? Const(0));
    addOutput('perf_i_miss') <= (icache?.perfMiss ?? Const(0));
    var fetchWait = valid & fetch & ~walk & ~answered;
    if (fast) fetchWait |= fastValid! & fastSel! & ~iOk & ~iErr;
    addOutput('perf_i_stall') <= fetchWait;
    addOutput('perf_d_access') <= dcache.perfAccess;
    addOutput('perf_d_miss') <= dcache.perfMiss;
    var dataWait = valid & ~(fetch & ~walk) & ~answered;
    if (loadV != null) {
      dataWait |= loadV & ~(dcache.respValid | dcache.respFault);
    }
    addOutput('perf_d_stall') <= dataWait;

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
    addOutput('lock') <= busLock;
    addOutput('addr', width: aw) <=
        [busAddr.getRange(laneBits, aw), Const(0, width: laneBits)].swizzle();
    addOutput('data', width: xlen) <=
        busData <<
            [busAddr.getRange(0, laneBits), Const(0, width: 3)].swizzle();
    addOutput('sel', width: lanes) <=
        mux<Logic>(
          busMerged,
          busMask,
          sizeMask(busSize) << busAddr.getRange(0, laneBits),
        );
  }
}
