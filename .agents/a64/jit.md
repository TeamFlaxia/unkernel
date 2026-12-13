# The A64 JIT (src/a64/jit)

Hot decoded blocks are compiled to wasm by the ISA-neutral JIT core,
`src/emu/jitcore.zig` (kwemu.md, JIT tier: slot pool, compile policy,
`install` and its emit retries, regions, compile window, host contract;
all of it holds for A64), whose hooks `jit/emit.zig` implements (`C =
jc.Jit(@This())`). `tier.run` enters the compiled code. Built with
`-Dkwemu-jit` (wasm64 only), which kernel/build.sh passes by default
(`KWEMU_JIT=0` leaves it out). The emitted code depends only on the
decoded ops, pc and cpu-relative offsets, uses MVP instructions plus
memory64 and, where the host compiles it (`kw_host_jit_caps` bit 5,
`jc.cap_simd`), fixed-width SIMD, and where its relaxed multiply-adds are
fused (bit 6, `jc.cap_fma`, `jc.fma_ok`) `relaxed_madd`/`relaxed_nmadd`.
With bit 10 (`jc.cap_wide_mul`), UMULH and SMULH take the high word of
`i64.mul_wide_u` and `i64.mul_wide_s`. Otherwise they use 32-bit partial
products. Every module starts with the `cpu == 0` early return of the
compile window.

What is translated:

| File | Translates |
| --- | --- |
| `alu.zig` | nop, movi, movk, mov, add/sub and logical in every form, the flag-setting forms, csel, ccmp, adc; owns the NZCV model |
| `bits.zig` | ubfm, sbfm, bfm, extr, variable shifts, madd, maddl, umulh, smulh, udiv, sdiv, rev1 |
| `mem.zig` | every load and store kind |
| `branch.zig` | side exits, terminators, b_f/bl_f, br/blr, goto; the region hooks `selfLoop`, `targets`, `memberTail`, `indirect` |
| `generic.zig` | frequent `generic` ops inline: FP/general moves, MOVI, DUP, UMOV, INS, vector logic, MRS of FPCR/FPSR/NZCV/DCZID, FCMP, scalar FP arithmetic and conversions with fast paths, loads into XZR, SVC |
| `atomic.zig` | exclusives, LDAR/STLR, LSE LD<op>/SWP/CAS, CLREX, barriers, DC ZVA |
| `vec.zig` | with SIMD: integer AdvSIMD, AdvSIMD FP fast paths, permutes, LD1-4/ST1-4 (multiple structures), LD1/ST1 single lane, LD1R, V-register pairs, AES, PMULL, SHA1, SHA256, SHA512, SHA3 |
| `crc.zig` | CRC32B/H/W/X, CRC32CB/CH/CW/CX |
| `emit.zig` | the core's hooks, family dispatch, `generic` calls |
| `common.zig` | locals, slot access, `Use` helpers |
| `kindtest.zig`, `tests.zig` | test helpers and the core's tests |

The other `generic` ops (LD2-4/ST2-4 single lane and replicate, the rest of AdvSIMD
(also all of it without SIMD), other system ops, exclusive pairs, CASP,
FP off its fast path) are calls of the reference interpreter through the
kernel's function table (Generic ops, below); a host without the table
hands them back and a block is compiled up to its first one. Words the
reference always traps on (BRK, HVC and the rest of exception generation
but SVC, UDF and unallocated space) are handed back without a call.

## How compiled code runs (`tier.run`)

- `jit.C.ready` counts each pass of a block towards the threshold (2^17
  retired instructions, 2^18 while the host reports slow compiles; 1 with
  an eager host) and compiles the block, with
  the region gathered around it, once hot. A block counting down runs at
  most its countdown's worth of self-loop passes inside `runOps` (`cap`),
  so its next pass compiles it.
- `jc.enter` calls the module with `jl` = the budget left; it returns
  `(jl_left << 8) | code`. Done (`code >= jc.code_done`): pc is in
  regs.pc; a side exit at op k (`code_side + k`) refunds the rest of
  `jc.lastBlock` (a region's own side exits refund themselves and return
  `code_done_side`); then the interrupt poll and epoch check of every
  block end, and `noteExit` (region growth). `jc.code_syscall` (an SVC,
  the last op of its block, retired; pc past it, nothing to refund):
  `run` returns KW_EV_SYSCALL as `trapEvent` would. With chaining (kwemu.md,
  Regions) the module that returns may be a later one that compiled code
  entered itself: `jc.lastBlock` and `jc.lastSlot` name it, and jl counts
  everything it ran.
- Hand-back (`code < 64`): op `code` of `lastBlock` and the rest of that
  pass run through `runOps` from op k of the same decode. `run` stores 0
  into slot 32 first (compiled code writes pc there at every exit, and
  ops read that slot as XZR). No further self-loop pass runs in `runOps`
  then (`cap = 0`): the next pass enters compiled code again.
- Compiled code polls (`emit.zig` `poll`) at every self-loop back edge and
  checked member entry: `*irqp` (`i32.atomic.load` on shared memory) and,
  where several CPUs exist (`tier.multi_cpu`: atomics builds and the unit
  tests), the code epoch: `*a64.epoch_ptr` (the address of tier.zig's
  `code_epoch`, stored by kw_cpu_init and kw_host_reset, since compiled
  code addresses memory only cpu-relative) against `a64.seen_epoch`.
  Either stops the code at the block's start (`code_done_stop`). So a
  compiled loop on one CPU sees another CPU's IC IVAU within one pass. A
  UP kernel's modules have no epoch poll.

## Register file and locals (`common.zig`)

i64 locals: 0..3 the parameters (x, cpu, irqp, jl), 4..7 the core's (next
pc, result code, data address, TLB entry), 8..11 region state, 12 NZCV,
13..20 `l_t` (scratch of one op, any family), 21..28 `l_alu`, 29..32
`l_br`, 33..36 `l_mem` (each family's own), 37..68 X0..X30 and SP (slot
s: 37 + s), 69 TPIDR_EL0, 70 `l_vtmp`, 71..78 `l_u` (vec.zig scratch).
Without SIMD the V halves follow as i64 (79..142, slot 36 + j: 79 + j);
with SIMD a v128 group (79..110 V0..V31, 111..118 `l_q`) and an i32 group
(119..134 `l_w`). A module declares locals only up to the highest index
its code uses (each group's count is a padded LEB patched after the body;
a group needed after another makes that one full), which is why the rare
ones are last.

The prologue loads every slot the module's members read or write (a
hand-back writes every written slot back, also those the executed part
did not reach); the single epilogue stores the written ones. V registers
go by whole register. NZCV is `i64.load32_u`/`i64.store32` at regs offset
264 (FPCR, the high half, is never touched). `cm.get(e, slot)` pushes a
slot's value (XZR: `i64.const 0`; a V half with SIMD:
`i64x2.extract_lane`), `cm.set(e, slot)` pops into it (XZR: dropped; a V
half with SIMD: `i64x2.replace_lane` through `l_vtmp`), `cm.setScalar`
writes a V register's low half and zeroes the high one, `cm.getV`/`setV`/
`setVq` move whole v128s, `cm.local(slot)` is an i64 local.

## The family API

Each op kind belongs to exactly one family file (`alu`, `bits`, `mem`,
`branch`; a comptime check in emit.zig fails the build otherwise). A
family file implements:

- `kinds`: the op kinds it owns.
- `supported(o: Op) bool`: whether this op is translated. The core
  compiles a block's ops up to the first unsupported one and hands that
  one back. Decide on fields if only some variants are done.
- `usage(o: Op) Use`: what it reads and writes, from `cm.rd(slot)` and
  `cm.wr(slot)` combined with `.with(...)`, plus `.flags_read` /
  `.flags_write`. Exact usage matters: the prologue and epilogue follow it.
- `emit(e: *Emit, o: Op, at: At)`: the op's code; `at.k` is its index in
  the block, `at.pc` its pc, `at.b` the block, `at.self_loop` whether the
  block is emitted as its own wasm loop.
- `Ext` (its part of the emission state, `e.x.alu`, ...), `beginMember(e,
  ops)` (a block's or member's code starts: reset per-member knowledge,
  since a member can be entered from another member or from `run`), and
  `sync(e)` (the NZCV contract, below).

What `emit` may do, with the core's `Emit` (jitcore.zig):

- Wasm: `e.op`, `e.ops`, `e.k64`, `e.k32`, `e.get`/`set`/`tee`,
  `e.mem(opcode, align, offset)` with `e.addr()` before it (wraps an
  address for a memory32 kernel), `e.open(kind, type)`/`e.close()`,
  opcodes in `jc.W`.
- Hand back: `e.handBack(at.k, at.pc)` leaves before the op (the
  interpreter runs it), so emit it before the op has written anything.
- Memory: address in `cm.l_va`, then `e.tlbCheck(at.k, at.pc,
  jc.tlb_r_off or jc.tlb_w_off, size)` leaves the host address on the
  stack or hands the op back on a miss (unmapped, straddling the page end,
  a page holding decoded code: `code_flag` in the write TLB), which keeps
  faults and SMC exact. One check covers a pair or Q access in one page.
- Leave: `e.exit(target, jc.code_done)` (a terminator; in a region it
  continues at a member through `memberTail`), side exits
  `e.exit(target, jc.code_side + at.k)` + `e.brExit()` or, in a region
  (`e.rg`), `e.regionSide(rg, target, at.k, at.b)`; a self-loop's
  terminator `e.backEdge(at.b)` (poll, budget, charge, loop; in a region,
  where a self-loop is a guest, the same through `toMember` to the
  member's own `loop`).
- Locals: `l_t` (scratch within one op), its own family range, the slots
  through `cm`. More locals or a module-level helper function
  (`helperCount`, `emitHelpers`: none yet) go through the core.

Shared touch points: `Use` and `EmitExt` (emit.zig) gain fields only
through the core; `syncHead` (emit.zig) is the one place the core gives a
family a different sync; kindtest.zig's filler generators (`movi`, `nop`,
`dst`, `anyReg`, `base`, `sf`) are shared, a family keeps its own
generators; op field layouts and semantics change only with the tier.

### Worked example: `add_i`

`a = (b + imm) & (~0 >> d)` (ops.zig). In alu.zig `supported` has
`.add_i => true`, `usage` gives `cm.rd(o.b).with(cm.wr(o.a))`, and `emit`:

```zig
.add_i => {
    cm.get(e, o.b);
    e.k64(o.imm);
    e.op(W.i64_add);
    if (o.d != 0) {
        e.k64(~@as(u64, 0) >> @intCast(o.d));
        e.op(W.i64_and);
    }
    cm.set(e, o.a);
},
```

Its test, at the bottom of alu.zig:

```zig
fn genAddI(r: std.Random) u32 { // ADD/SUB (immediate), any Rn/Rd incl. SP
    return 0x1100_0000 | kt.sf(r) | (r.uintLessThan(u32, 2) << 30) | (r.uintLessThan(u32, 2) << 22) |
        (r.uintLessThan(u32, 4096) << 10) | (kt.anyReg(r) << 5) | kt.anyReg(r);
}
test "a64 jit alu: add_i" {
    try kt.kind(.add_i, kt.one(genAddI), .{});
}
```

`kt.kind` runs 200 programs of 24 such words (then SVC; `Opt` changes
counts, budget, seed, `warm_tlb`, `rwx_code`) from edge and random
register values on a kw_run machine and on the reference loop, and
compares event, icount, every register, the monitor fields and all
memory. In the wasm64 unit tests the kw_run machine compiles every block
on first entry, and the test fails unless some op of that kind was
compiled (it cannot pass vacuously); natively it checks the tier. A
generator may write several words (a setup sequence) and gets the pc of
the first.

## NZCV: the contract between alu.zig and its consumers

- `cm.l_nzcv` holds NZCV in bits 31..28 on every path that leaves compiled
  code: the core calls `sync(e)` (each family's) before every exit,
  hand-back, stop and self-loop back edge, and the epilogue stores l_nzcv
  when any op has `flags_write`. Every exit and hand-back thus leaves
  regs.nzcv exact. A same-function region member transfer calls `transfer`
  instead and carries ALU's lazy operands and runtime kind descriptor; the
  region's single epilogue packs a still-carried descriptor once.
- A consumer asks `alu.cond(e, mask)` (pushes an i32: the condition holds)
  or `alu.nzcv(e)` (the whole word as i64), never l_nzcv itself. Both push
  an expression and change no state and no local but their own, so they
  may be called on any path, also while the caller holds values in `l_t`.
- `sync` emits code only for the path it is called on and must not change
  the emit-time state of the path that continues.
- `alu.beginMember` starts a single block with l_nzcv exact, and a region
  member with the runtime descriptor of whichever member transferred to it
  (zero, exact, on an initial entry from `run`). A checked entry's stop path
  materialises from that descriptor before any op of the member runs.
- Before a branch back to the start of the block or member being emitted
  the core calls `syncHead` instead (vec's sync, alu's `syncHead`, the
  others' `sync`). alu.zig skips NZCV there when the block writes it
  before anything reads it or can leave (`head_dead`).

**Lazy flags.** A flag-setting op leaves A in `l_alu + 0`, B in `l_alu +
1` (or as a constant in `e.x.alu.bk`) and the result R in `l_alu + 2` (W
forms shifted left by 32), and records what the flags are: NZCV of A - B
(SUBS, CMP), of A + B (ADDS, CMN), or N and Z of a logical R (ANDS, TST);
CCMP/CCMN add their condition in `l_alu + 3` and their default NZCV.
`cond` computes from that: CMP + B.cond or CSEL is one i64 compare (EQ
`a == b`, HS `ge_u`, GT `gt_s`, ...), MI/PL the sign of R, VS/VC and the
signed conditions after CMN from the overflow term, a CCMP chain a
`select`; ADC's carry is `cond(HS)`. NZCV is packed into l_nzcv (about 20
wasm ops) by `sync` on the path that leaves, or in a single block once right
after a producer whose flags reach its end (the "eager" site; not in a
self-loop block, whose back edge may skip it). Region members carry lazy
operands, a constant B moved to its local, and the kind/CCMP descriptor over
member transfers, packing only on an exit or checked-entry stop. A backward
scan in `beginMember` marks producers whose flags are overwritten before any read
and before anything that can leave (an op of another family counts as
both): they emit only their register result, or nothing. ADCS/SBCS pack
NZCV exactly. A `generic` call leaves NZCV exact (`alu.exactNow`).

## Memory (`mem.zig`)

Each op computes its address into `l_va` (literal: the absolute address in
the op), then one `tlbCheck` over the whole access (a W pair 8 bytes, an X
pair or Q 16, LDP/STP Q 32), then plain wasm loads and stores at the host
address (further elements by offset immediates; with SIMD Q forms are
`v128.load`/`v128.store`). The host address is kept in `l_mem`, widened
back to i64 on a memory32 kernel, where `tlbCheck` leaves an i32. Shared
memory changes nothing: the tier's fast path uses plain accesses too.

- Handed back before anything is written: every data-TLB miss (unmapped,
  no permission, not in the TLB yet, a straddle, one that wraps past
  2^64), an LDP/STP Q whose 32 bytes cross a page end, and stores into a
  page holding decoded code (the interpreter stores and tracks them).
- Register writes keep the reference's order (writeback, Rt, Rt2). Past
  the check nothing can fail, so only coinciding registers matter: a
  writeback whose base is also a loaded register is left out, Rt2 is
  written after Rt (LDP with Rt == Rt2), store data is read before the
  writeback (`STR Xn, [Xn], #8` stores the old base).
- About 70 module bytes per single access (address 8, `tlbCheck` 55 with
  its hand-back, the access 5), about 12 more per further element.

**Fused access windows** (`fusion`, mem.zig). Two accesses on one base
register and one TLB entry share an address check. The window [lo, hi)
covers both accesses' bytes (offsets from the base; o's writeback moves
the base before the second). Whether they are on one page is known only
at run time, so a guard checks `(va & 0xfff) + span <= 4096` and hands
the first op back otherwise (nothing has run yet); a miss in the shared
check hands it back the same way. Between the two accesses only ops that
cannot leave and do not write the base are allowed, so the second address
is the first base plus a constant. The second access has no check of its
own: same page, same TLB entry, same permission and code flag, and the
span covers its size (no straddle). The first access keeps its own host
address in `l_mem`, and the second uses it as a memarg offset. Sharing
needs two accesses of the immediate forms on the same base; it is
in `acc`.

**ADD and the access after it** (`foldVA`, emit.zig). When an `add_i`
(ADD/SUB immediate, SP and W forms) writes the register that the next op, a
load or store of the immediate forms (`vaOff`), uses as its base, the sum is
formed once: the destination keeps it (architectural state, written back at
a hand-back) and `l_va` takes it plus the access's offset, so the access
skips its own reload and add. Nothing runs between the two ops, so nothing
clobbers `l_va`; the access still checks its TLB entry and hands back before
it executes (the interpreter then re-runs only the access, with the
destination already written). Register offsets, pre/post indices and an
access whose base is not the ADD's destination are untouched. An access
that opens a fused window builds its own address (one above): the fold is
skipped there.

## Generic ops in compiled code (emit.zig, `generic`)

Compiled code calls `opexec.jitGeneric(x, cpu, raw, pc)` with
`call_indirect` through the kernel's own function table, which the module
imports as `env.table` (funcref, table64 unless lowered). The host offers
it with caps bit 4 (`jc.cap_table`; `jc.table_ok` per CPU). jitGeneric
has the type of a compiled function (four i64, an i64 result), so no
other import or export is needed. Words of the scalar FP and AdvSIMD
arithmetic groups (`decode.route` .fp, .simd_arith) call `opexec.jitFp`
instead, as do the FP fast paths' slow paths (`fpSlow`, `vecFpSlow`): the
same results and return values, but it enters the group file (for the
vector three-same FP forms simd_fp.threeSame) directly rather than
through `execGeneric`'s inlined decode of every group. Per call, in a
wasm loop of 1M calls (2026-12-05, Node 24, loaded host): FADD .2d with
a NaN lane 59-66 ns through jitGeneric, 31-34 ns through jitFp; FADD D
with a NaN 31-33 and 23-25 ns; FMADD D with a NaN 27-30 and 21-28 ns.

- Around the call: lazy NZCV is materialised and every register slot the
  module writes is stored (`Emit.use`); after it the register locals are
  stale and are loaded again before the next op of a family or on any
  exit (`sync`), so a run of generic ops spills and reloads once
  (`EmitExt.stale`). About 6 bytes per slot plus 30 for the call.
- Results: 0 retired; 1 not executed (a fault or trap, CNTVCT): handed
  back, the interpreter runs it again; 2 retired and the block must end (a
  store into decoded code, IC IVAU): a side exit to pc + 4 (in a region
  `regionSide`, through the next member's checked entry).
- The emission state is reached through a pointer in `Emit`: state larger
  than about 64 bytes initialised by value became a `memcpy` call, which
  the kernel does not link (`a64-test.mjs` checks `kwemu-jit.o`'s imports).

**Inline forms** (`generic.zig`; still `generic` in the tier, no table
needed), chosen from a stats kernel's counts: FMOV between general and FP
registers (W/S, X/D, X/V.D[1]), UMOV, INS (general) of a 64-bit lane, DUP
(general), MOVI/MVNI (and FMOV vector immediate), AND/BIC/ORR/ORN/EOR
(vector), MRS of FPCR, FPSR, NZCV and DCZID_EL0, FCMP/FCMPE and
FCCMP/FCCMPE (an executed comparison hands back on a NaN operand or a
subnormal operand with FPCR.FZ set). musl's soft long double in printf and its
memset are the main users. SVC (any immediate) leaves with pc past it and
`jc.code_syscall` (How compiled code runs), no call and no hand-back.

**Scalar FP fast paths** (`fpFast`, `fpToInt`, `frint`): FADD, FSUB, FMUL,
FNMUL, FDIV, FSQRT, FMAX, FMIN, FMAXNM, FMINNM, FMADD, FMSUB, FNMADD, FNMSUB
(S, D), SCVTF, UCVTF (W/X, also fixed point, or S/D as the scalar AdvSIMD
form, to S/D), FCVTZS, FCVTZU (S/D to W/X, also fixed point, or to S/D),
FCVTNS/NU, FCVTPS/PU, FCVTMS/MU, FCVTAS/AU (S/D to W/X), FRINTN, FRINTP,
FRINTM, FRINTZ, FRINTA, FRINTX, FRINTI (S, D), FCVT (S to D, D to S) inline,
bit-exact with fparith.zig, with the interpreter call on the rest; FMOV,
FABS, FNEG (register), FMOV (immediate) and FCSEL need no slow path. The
arithmetic fast path needs FPCR.RMode = nearest. Contiguous scalar FCVT
and min/max operations can stay in binary32 when their inputs are signed
zeros or in-range normals exactly representable in that precision. The
emitter restores the final S or D width of each destination. With FZ set, it also
checks operands for subnormals. FADD, FSUB, FMUL, FDIV and FSQRT check
that a normal result is away from both
ends of the range is no NaN, infinity or tiny value, and with FZ = 0 a
denormal operand raises nothing, so IXC is the only flag that can arise
and wasm's result is Arm's. The hot path is one test and branch: such a
result with FPSR.IXC already set (FPCR and FPSR in one load) is written,
and FPSR is not. Behind it, ±0.0 results take the fast path when exact (a
zero sum always; FMUL, FDIV and FSQRT only from a zero first operand,
either for FMUL), and with FPSR.IXC clear IXC is computed exactly: TwoSum
for FADD/FSUB, the exact product in double for single FMUL/FDIV/FSQRT,
significant bits for SCVTF/UCVTF, the round trip for FCVT to single;
double FMUL/FDIV/FSQRT call the interpreter then. Scalar
FMAX/FMIN/FMAXNM/FMINNM run inline via wasm min/max for non-NaN results
with no subnormal operands when FZ is set. Scalar FMADD/FMSUB/FNMADD/FNMSUB run inline while
FPCR allows fast path and FPSR.IXC is already set, with operands in range
or ±0.0 (one test of FPCR and the operands, IXC checked with the result: a
branch on IXC alone first made the IXC-set path about 12% slower,
2026-11-24): single promotes to f64 and rejects
exact ties (`0x1000_0000`); double uses Dekker TwoProd + Knuth TwoSum over
bounded exponents (`580..1460`) and rejects exact powers of two or errors
near 0.5 ULP. An exact zero result takes the path with any FPSR (single: a
zero sum in f64; double: non-zero operands with the result and both errors
zero, so +0). Where the host's multiply-adds are fused (`jc.fma_ok`), the
four forms are instead lane 0 of `f64x2`/`f32x4.relaxed_madd` or
`relaxed_nmadd` over the operands broadcast to every lane (`fmaFused`):
FPCR, FPSR.IXC and a result in range (which rules out NaN and infinite
operands), or an exact zero (zero addend and a zero factor, or factors
whose biased exponents add up to at least 151 or 1076, so that a zero result
is an exact cancellation). With FZ set, the result in range also needs
operands that are not subnormal, and an exact zero calls the interpreter:
checking its operands as well cost about 70 module bytes per op, enough
that a region of glibc `sin` no longer grew within the 32 KiB emit
buffer (np.sin on float64 5-7% slower, 2026-12-05). Other cases use the
interpreter; with IXC clear it is a call as before (2026-12-01, i7-10700K,
a loop of 32 FMADDs: double 103 to 529 MIPS, single 226 to 442 with IXC
set; IXC clear 27.1 against 27.5 and 30.9 against 31.0; kbench `fp` 309 to
562). FCVTZS/FCVTZU and the other FCVT*[SU] do all of toFixed inline (NaN
to 0, saturation, IOC) under any RMode, rounding in binary64 first; they
call the interpreter for subnormal inputs with FZ set. FRINT* round in
binary64 (FRINTA: the truncation, one more away from zero when the cut
fraction is at least a half; FRINTX and FRINTI pick by FPCR.RMode, FRINTX
ORs in IXC when the value changed) and call the interpreter only for a NaN
or, with FZ set, a denormal operand. FNMUL is FMUL's path with the written
sign flipped; the fixed-point forms scale by 2^fbits, which is exact. The slow path stores only the operands the interpreter reads
and loads only what it writes.

**CRC32** (`crc.zig`; while the compiling CPU has CRC32 enabled, else a
call that raises ILLEGAL): slicing-by-8 over `jc.CrcTab` (cpu-relative,
filled by `jitcore.init`, 8 KiB per polynomial): one `i64.load32_u` per
data byte of Wn ^ data, all independent, XORed (CRC32B 44 module bytes,
CRC32X 167). Carry-less multiply with Barrett reduction (core.bitmanip's
multiply-and-mask products) ran a dependent CRC32X loop at 52M steps/s
against the tables' 127M (2026-12-05, Node 24, i7-10700K). A guest
checksum loop (four CRC32X per 32 bytes, CRC-32 and CRC-32C) ran at 41
MIPS with interpreter calls and 245 MIPS inline.

**Loads into XZR.** The tier leaves an integer load whose Rt (or Rt2) is
XZR `generic` (slot 32 is XZR for the ops). Compiled code runs it as its
load kind (`ops.xzrLoad`; mem.zig drops the write to XZR). V8 pops its
padding register so (`ldp xzr, x30, [sp], #16`).

## Atomics in compiled code (`atomic.zig`)

Inline: LDAR, LDAPR (as LDAR), STLR, LDXR, LDAXR, STXR, STLXR (B, H, W,
X), LD<op> and SWP (every size and operation), CAS (every size), CLREX,
DMB and DSB (SMP: `c.barrier`'s seq_cst RMW of Hart.fence_word; on one
CPU the tier makes them `nop`), ISB (nothing: the block ends after it
and `run` checks the epoch) and DC ZVA. Pairs (LDXP, STXP, LDAXP, STLXP) and CASP stay calls
(no measured workload runs them). LSE forms are translated only while the
compiling CPU has LSE enabled.

- **Semantics** are excl.zig's and lse.zig's field for field: LDXR opens
  the monitor in `struct kw_cpu` (Hart.resv, Hart.resv_val,
  Priv.excl_size, Priv.excl_val2 = 0), STXR stores only when resv == va
  and excl_size == bytes, closes the monitor either way and writes Ws
  last. The kernel's clears write the same fields, which compiled code
  reads from memory each time.
- **Faults**: a misaligned address and every data-TLB miss hand back
  before anything is written. Everything that may store takes the write
  TLB (so stores into decoded code go to the interpreter): STLR, STXR (also
  when its monitor does not hold), LD<op> into XZR and a failing CAS
  (RMWs need write permission), DC ZVA over its aligned 64 bytes.
- **One CPU**: plain wasm loads and stores (a module never stops inside an
  op).
- **SMP** (`c.smp`: the build decides, not whether the memory is shared):
  every access is a wasm atomic as the interpreter's builtins compile:
  LDAR/LDXR `i64.atomic.load*`, STLR `i64.atomic.store*`, STXR an
  `i64.atomic.rmw*.cmpxchg` against resv_val, CAS one cmpxchg,
  LDADD/LDCLR (AND with ~Rs)/LDEOR/LDSET/SWP one `i64.atomic.rmw*`, min
  and max a CAS loop. All seq_cst, so every acquire/release variant is
  covered and interpreter and compiled code on different CPUs mix safely.
  V8 accepts atomics on a non-shared memory (the wasm64 unit tests of an
  atomics build); host addresses are naturally aligned. DC ZVA is one
  `memory.fill` (plain stores, as the interpreter's) over the checked line.

## AdvSIMD and crypto (`vec.zig`)

With SIMD (`jc.simd_ok`; js/core/jit.ts sets caps bit 5 after
`WebAssembly.validate` of a small v128 module, which V8 on an x86-64
without SSE4.1 refuses) the V registers are v128 locals and vec.zig
translates the AdvSIMD and crypto ops OpenSSL, musl, V8 and zlib run.
Without SIMD, or while an op's feature is off for the compiling CPU
(`vec.enabled` reads `a64.isa` of `Emit.cpu()`), they are calls. The
decode routes by `decode.route` and then takes each group file's own masks
and legality rules, so it accepts only words the reference runs with
exactly that meaning.

- **Lane ops.** Three same (ADD, SUB, CMEQ, CMTST, CMGT, CMGE, CMHI, CMHS
  (64-bit unsigned compares with the sign bits flipped: wasm has no
  unsigned i64x2 compare), [SU]MAX, [SU]MIN, MUL, MLA, MLS (B lanes: the
  low bytes of extmul of both halves), URHADD (S lanes: (a | b) - ((a ^
  b) >> 1)), USHL/SSHL and URSHL/SRSHL (S and D lanes lane by lane in
  i64; B and H lanes a multiply by 2^count from a swizzle table, the
  product's low half for left shifts, its high half for right ones);
  scalar D forms; [SU]HADD, SRHADD, [SU]HSUB without a wider
  intermediate ((a & b) + ((a ^ b) >> 1) and its relatives), [SU]ABD,
  [SU]ABA as max - min, PMUL by eight masked shifts), pairwise
  ADDP/[SU]MAXP/[SU]MINP, ADDP (scalar), across lanes (ADDV, [SU]MAXV,
  [SU]MINV by halving shuffles; [SU]ADDLV by extadd_pairwise into i32
  lanes, S lanes extended to i64), two-reg misc (CNT, NOT, ABS, NEG,
  compares with zero, also their scalar D forms; SHLL(2); [SU]ADDLP and
  [SU]ADALP (extadd_pairwise; S lanes in i64), CLZ and CLS (nibble table
  swizzles, widened by halves), RBIT), shift by immediate ([SU]SHR,
  [SU]SRA, [SU]RSHR, [SU]RSRA (adding bit k - 1 of the operand), SHL,
  SLI, SRI, [SU]SHLL(2), SHRN(2), RSHRN(2); a right shift by the element
  size, which wasm takes modulo, is folded at decode), three different
  ([SU]MULL, [SU]MLAL, [SU]MLSL by extmul; [SU]ADDL/SUBL/ADDW/SUBW;
  [SU]ABDL, [SU]ABAL; [R]ADDHN(2), [R]SUBHN(2) by a shuffle of the high
  halves), by element (MUL, MLA, MLS, [SU]MULL, [SU]MLAL, [SU]MLSL, FMUL,
  FMLA, FMLS), BSL/BIT/BIF, ORR/BIC (immediate), SMOV, INS (general) of
  B/H/S lanes.
- **Saturating forms** (vector and scalar): [SU]QADD, [SU]QSUB (B, H lanes
  wasm's `add_sat`/`sub_sat`, S, D lanes carry and overflow bits),
  SQDMULH, SQRDMULH (also by element; H SQRDMULH is `q15mulr_sat_s`),
  SQABS, SQNEG, SQXTN, UQXTN, SQXTUN (2), SQSHL, UQSHL, SQSHLU (immediate),
  SQ[R]SHRN, UQ[R]SHRN, SQ[R]SHRUN (2) (the wide lanes clamped, then
  packed), SQDMULL, SQDMLAL, SQDMLSL (also by element). FPSR.QC is exact:
  a v128 nonzero in exactly the saturated lanes (a mask, or the result
  xor the wrapped one), inactive lanes cleared, ORs QC in behind one
  `any_true` branch. SUQADD, USQADD and the shifts by register stay calls.
- **AdvSIMD FP fast paths.** Vector FADD, FADDP, FSUB, FMUL, FDIV, FMAX, FMIN,
  FMAXNM, FMINNM, FSQRT, FCMEQ, FCMGE, FCMGT, compares with zero (2S, 4S,
  2D), FABS, FNEG (all bits, no fast-path guard), FMLA/FMLS (vector and
  by-element: 2S/4S promoted to f64x2, 2D uses the scalar TwoProd and
  TwoSum method lane by lane. Where the host multiply-adds are fused,
  all three use `relaxed_madd`/`relaxed_nmadd`), and
  2S/4S SCVTF/UCVTF (when IXC is clear, all active integer magnitudes
  must be at most 2^24) and FCVTZS/FCVTZU
  (per-lane range checks); the arithmetic checks each lane for a normal
  exponent or an exact zero, and checks active operand lanes for
  subnormals with FPCR.FZ set. FADDP shuffles adjacent pairs into
  the same add path. Q = 0 keeps inactive source lanes out of the checks.
  Fused FMLA/FMLS also admits exact power-of-two scaling with a zero addend
  with IXC clear. Runs of 3–16 full-width single-precision adds, pairwise
  adds, subtracts and fused multiply-adds share one input range check when
  IXC is sticky. Each multiply takes its factors from outside the run.
  Individual FADDPs also accept all-zero results with IXC clear, and
  FMLA/FMLS accepts zero multiplicands with zero addends after checking
  the result and FZ inputs.
  Other input ranges and FP modes execute the individual checked operations.
  The same paths run FABD (FSUB's guard), FACGE/FACGT (FCMGE/FCMGT of
  absolute values), FMAXP, FMINP, FMAXNMP, FMINNMP (FMAX's guard over the
  pairs), and the scalar forms FCMEQ, FCMGE, FCMGT (register and #0),
  FCMLE/FCMLT #0, FACGE, FACGT, FABD, FMUL/FMLA/FMLS by element, FADDP,
  FMAXP, FMINP, FMAXNMP, FMINNMP (S, D) with lane 0 broadcast to every lane
  and only lane 0 kept. FMAXV, FMINV, FMAXNMV, FMINNMV reduce by halving
  when no lane is a NaN (FZ: a denormal). FRINTN/M/P/Z (wasm
  nearest/floor/ceil/trunc), FRINTA (trunc, then away from zero where the
  cut fraction is at least 1/2), FRINTX and FRINTI (by FPCR.RMode; FRINTX
  ORs in IXC) for lanes that are not NaNs (FZ: denormals). FCVT{N,M,P,A}{S,U}
  (and FCVTZ* on D lanes, lane by lane) round the same way, take the path
  when every rounded lane is in the integer range, and OR in IXC where a
  lane was not integral. SCVTF/UCVTF on D lanes convert lane by lane: exact
  for integers of at most 53 significant bits, else with RMode nearest and
  IXC ORed in. FCVTL(2) (S to D) needs no NaN (FZ: denormal) lane; FCVTN(2)
  (D to S) needs RMode nearest and every result a normal single with
  biased exponent 2..253 or a zero from a zero, and ORs in IXC unless the
  round trip is exact. Half-precision FCVTN/FCVTL, FCVTXN, FMULX, the
  estimates and steps and the fixed-point conversions are calls.
  Off the fast path, `vecFpSlow`
  stores only the V registers read and calls `opexec.jitFp` without
  spilling unrelated locals.
- **Permutations.** UZP, ZIP, TRN, EXT, REV16/32/64, DUP (element), INS
  (element), XTN(2) and SHRN(2)'s packing are one `i8x16.shuffle` each;
  UZP/ZIP/TRN and EXT indices come from `simd_move.permuteOp`/`ext` run at
  decode on numbered bytes, so they are the reference's by construction.
  TBL/TBX: `i8x16.swizzle` per table register on the index minus 16 j
  (swizzle gives 0 from 16 on, TBL's rule), TBX a bitselect.
- **Loads and stores.** LD1-4/ST1-4 (multiple structures, 1-4 registers),
  LD1/ST1 (one lane), LD1R, LDP/STP/LDNP/STNP of S, D and Q: one TLB check
  over the whole access (else handed back), then v128 loads and stores
  (with byte shuffles for LD2-4/ST2-4), writeback last. LD2-4/ST2-4 single
  lane and replicate are calls.
- **AES.** Table lookups in `jc.AesTab` (cpu-relative, filled from core.aes
  by `jitcore.init`). AESE/AESD do AddRoundKey and leave the state pending
  in a v128 scratch (`vec.Ext`); if the next op is AESMC (AESIMC) of that
  register into itself, the pair is one T-table round (per column four
  i32 loads of `te`/`td` rotated by row and XORed); any other op first
  writes the pending register (S-box bytes), and so does every path out
  (`vec.sync`, first in emit.zig's `sync` and `syncHead`). Nothing can
  leave between the two ops of a pair, so the fusion is exact. Not
  constant-time on the host (a64/isa.md, Crypto).
- **PMULL/PMULL2 .1Q**: Karatsuba over the 32-bit halves, each 32x32
  carry-less product core.bitmanip's multiply-and-mask sequence.
- **SHA**: SHA1C/P/M and SHA256H/H2 run their four rounds on i32 locals
  (`l_w`), renaming state words instead of moving them; SHA512H/H2 on i64
  locals; SHA1H and the schedule updates are lane operations. EOR3, BCAX,
  RAX1, XAR are v128 logic and rotates (while the CPU has SHA3).

## Tests

- `jit/tests.zig` (native and wasm64): a hand-back resumes at op k with
  XZR = 0; a compiled self-loop retires exactly its budget and polls
  `*irq_pending` (raised from the compile hook) and the code epoch at its
  back edge; two blocks on two pages that branch to each other grow into
  one region; a flush asked for during a compile. The compile hook
  (`Hook`, called by the JIT host after every compile, inside the compile
  window) stands in for another CPU; `Hook.call` runs a family test's own
  action there.
- **Kind tests** (kindtest.zig, one line per kind in each family file).
  ALU generators (`Rel`) put a `relate` word before a third of the ops (the
  second source a relative of the first); flag producers mix in `soup`
  (CSEL, CCMP, ADC, MRS/MSR NZCV, an FP op, B.cond, a faulting load); lazy
  flags have their own tests (consumed after an unrelated op, overwritten
  unread, live across a hand-back, exit or side exit, a fault between
  producer and consumer, self-loops with `head_dead`). Memory kinds run
  from cold and warm TLBs (`warm_tlb`) and with writable code pages
  (`rwx_code`), with addresses at page ends, straddling, unmapped,
  read-only, wrapping past 2^64, and one group in eight closing a loop so
  later passes hit the TLB. vec.zig draws every class with random fields
  (so reserved and untranslated neighbours too) between MOVI edge vectors,
  AES pairs as OpenSSL writes them plus every broken pairing, and the
  translated AdvSIMD FP forms over FP edge lanes (also rounding ties,
  integer limits, single precision's ends) with random
  Q and sz, every rounding mode, FPSR read back, and the saturating forms
  and SHA3 over lane and narrow-range
  end values (some saturating only in inactive lanes), with FPSR cleared
  before and read after most of them.
  generic.zig's forms and the FP fast paths run over FP edge values with
  random FPCR, reading FPSR after half the ops (the end state alone hid a
  missing IXC). atomic.zig mixes monitor sequences, CAS made to pass, and
  aliased registers.
- branch.zig's own tests: every B.cond against every NZCV value, CBZ/CBNZ
  and TBZ/TBNZ on edge values and every bit, each as side exit, self-loop
  terminator, terminator as a block's last instruction (`max_block`) and
  inside a region; every budget from 1 to 99 over a self-loop, a two-page
  call loop, a BR loop and a self-loop run as a region's guest (also with
  every poll stopping on a changed code epoch); an interrupt during a compile stops loops at
  the exact count; a second `kw_cpu` storing SVC over a compiled loop and
  executing IC IVAU makes the loop leave at its next back edge or checked
  entry.
- **The JIT fuzz**: the block fuzz (a64/tier.md) in the wasm64 unit tests,
  with a random threshold (eager or 1..200), region size and growth
  threshold, and a flush during every other compile. 2026-11-18: 3000
  programs with every branch and memory kind compiled and 10000 with
  every ALU kind (before those streams merged), no difference.
- The guests in JIT mode (a64.md, Tests), with and without SIMD and
  lowered to memory32.
- A second `kw_cpu` of the test machine (`newCpu`) never compiles: the
  slot pool belongs to the wasm instance, which both share here.

Mutation checks (2026-11-17/18): dozens of single-point mutations in every
family (wrong condition codes, flags, shift counts, register order,
widths, writeback order, missing guards, monitor fields, sync and poll
points, SIMD lane and shuffle indices) are each caught by `zig build
test`. Known gaps: a back-edge or checked-entry budget test off by one
(`jl < ninsn - 1`) lets jl wrap, so it shows as a hanging test, not a
failed assertion; CAS or STXR made plain on SMP is caught only by kwtest
on 4 CPUs; equivalent mutants: a narrow cmpxchg's expected value left
unmasked (wasm wraps it), a dropped sign extension of an XZR load value.
