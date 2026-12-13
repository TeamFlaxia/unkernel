# kwemu: MMU, block cache and JIT core

kwemu is the guest CPU, linked into the kernel. The CPU itself is AArch64
(`src/a64`, a64.md). This file covers what lies under it and is
ISA-neutral: `struct kw_cpu`, the page walker and TLBs and the block
cache (`src/emu/kwemu.zig`), the JIT core (`src/emu/jitcore.zig`,
`Jit(I)` over the ISA's emit hooks), shared types and AES/carry-less
primitives (`src/cpu/core.zig`) and the softfloat (`src/cpu/fpu.zig`):
the design, the invariants the tests guard, the numbers behind decisions
and the designs that were rejected. Measurements marked "riscv64 guest"
were taken with the CPU kwemu had before A64 (in git history) on
machinery that is unchanged.

## Sources and outputs

| Path | What |
| --- | --- |
| `src/libkwemu.zig` | library root: exports the A64 C ABI (`src/a64/run.zig`) |
| `src/emu/kwemu.zig` | `Cpu` (struct kw_cpu), page walker and TLBs, the block cache (lookup, validation, code tracking, op arena; generic over the ISA's block hooks), `kw_debug_cpu_of_jit_buf` |
| `src/emu/jitcore.zig` | the JIT core: slot pool, host imports, compile policy, `install` and its emit retries, module skeleton, regions, the compile window, `Emit` helpers, statistics (`Jx`) |
| `src/cpu/core.zig` | `Hart` (traps, exclusive monitor), `Kind`, `Access`, `Error`, `Exit`, `smp`; AES tables (`aes`), carry-less multiply (`bitmanip`) |
| `src/cpu/fpu.zig` | exact softfloat for all rounding modes and flags, host-float fast paths for RNE |
| `src/emu/harness*.zig` | test "kernel" using only the C ABI (native and wasm64; A64 ELFs) |
| `test/kwemu-unit-wasm.mjs` | runs a wasm64 unit-test module against an eager JIT host |
| `test/kwemu-jit-host.mjs` | JS host of the JIT imports, for tests and benchmarks |
| `test/kwemu-bench.mjs` | benchmark table (a64/performance.md) |

`zig build` writes `zig-out/lib/{kwemu.o,libkwemu.a}` (wasm64, cpu `mvp` +
memory64, bulk memory, sign-ext and nontrapping-fptoint, undefined
`__stack_pointer`), `zig-out/lib/kwemu-jit.o`,
`zig-out/lib/native/libkwemu.a`, `zig-out/bin/kwemu-harness{,.wasm}`,
`kwemu-harness-jit.wasm`, and the A64 tools and guests.

Build options: `-Dkwemu-jit` (off for plain `zig build`; kernel/build.sh
turns it on), `-Dkwemu-jit-threshold` (2^17), `-Dkwemu-jit-grow` (32768
exits per KiB of module, 0 = never), `-Dkwemu-stats` (counters, the
`kw_debug_stats` export, CLI `--stats`; `kernel/build.sh stats`),
`-Dkwemu-atomics` (a shared-memory kernel), `-Dlib-optimize`
(ReleaseFast), `-Doptimize` (native library and harness), and the A64
test options (a64.md, Tests).

## Interpreter machinery

What every interpreted instruction goes through; what an op is and how a
block is shaped is the ISA's (a64/tier.md).

- **MMU.** Walks Sv48-layout page tables (kw_emu.h; independent of the
  guest ISA) straight out of linear memory and caches fully permitted
  translations in TLBs inside kw_cpu. It never writes PTEs (A = 0, or D =
  0 on a store, raises KW_EV_FAULT), so the kernel flushes on downgrades.
- **Memory fast path.** One compare per access: the entry holds `tag =
  vpn` and `add = host - va`, and the tag is compared against the vpn of
  the access's last byte, so page-straddling accesses take the slow path
  for free (still about 15 wasm instructions per access). Read and write
  TLBs are direct-mapped, 16384 entries each (512 KiB); a log of the last
  256 fills lets a full flush clear only those (why this size and the
  log: Numbers, The data TLB). Two hot pages whose page numbers are
  equal modulo 16384 evict each other on every access (Numbers, Variance
  between runs). With guest ASLR off the kernel keeps the top of a
  process's stack and of its mmap area an odd multiple of half that span
  apart (kernel.md, arm64 user ABI, Address space): a change of `dtlb_n`
  changes its `KW_DTLB_SPAN`.
- **Ops.** The op arena is an array of 16-byte slots (`kwemu.Slot`) the
  ISA views as its own op type (`Cpu.opArena`). One guest instruction is
  one op, so an op index is a count of retired instructions; what the ISA
  keeps beside the ops (A64: the raw words) sits after them. `Stats.op_hist`
  and `JitStats.hb` have room for `kwemu.max_ops` (192) kinds. Every kind
  costs dispatch code, so variants share a kind where a field selects the
  variant without a branch.
- **Superblocks.** Up to 64 instructions inside one page, in execution
  order: conditional branches are side exits, direct branches inside the
  page are followed. A branch back to the block's start ends it, and such
  a self-loop re-enters without a lookup. A block never depends on a
  second page.
- **Lookup.** A 2-way table of 32K blocks keyed by virtual pc, set
  `((pc >> 1) ^ (pc >> 15)) & 16383`. The fast path is two compares: pc,
  and `tgen` against the generation of either entry of pc's exec-TLB set.
  The exec TLB is 2-way (256 sets), and every fill gets a fresh 64-bit
  generation. Both the 2-way exec TLB and that hash are needed: a 1-way
  exec TLB or a `pc >> 16` hash made an ash loop vary between 3 and 5 s
  (riscv64 guest). Three hot blocks in one set still thrash (Numbers,
  Variance between runs).
- **Coherence.** A block is trusted only under the generation it was
  validated with. Flushes, `kw_set_pgd` and instruction-cache invalidation
  (A64 IC IVAU, `Cpu.icInvalidate`) retire generations. A stale block is
  revalidated (same pc, host address and raw bits) or re-decoded. Guest
  stores are tracked exactly: pages holding code have a mark (host page
  and a 64-byte-chunk bitmap; 4096 marks in sets of 8 ways), and their
  write-TLB entries carry `code_flag`, which sends stores to the slow
  path; when a page gets its first marked chunk, a reverse map from host
  page to write-TLB entries (`WRmap`) finds its entries without a scan of
  the write TLB, and a second one (`XRmap`) finds the exec-TLB entries
  that map a page, so retiring a page's generations or checking whether
  any entry maps it does not scan the exec TLB. A page that finds its
  set full takes the way of another page, whose generations are retired,
  so its blocks revalidate (and mark again) before they run. A page whose stores missed its marked chunks 255 times
  since it was last checked loses its marks if no exec-TLB entry maps it
  (then none of its blocks is valid, and each marks again when it is
  revalidated): a frame that held code of an unmapped mapping or of a
  process that exited would otherwise send every store into it, as a stack or
  data, down the slow path, and from compiled code back to `run`. A nursery
  reset marks only tenured blocks valid under the current fill of their
  page. A store into a marked chunk retires the page's
  generations and ends the block, so self-modifying code takes effect at
  the next instruction. Code changed by another CPU:
  a64/tier.md, Coherence.
- **Several CPUs** (an SMP kernel, kernel/smp.md): each CPU has its own
  `struct kw_cpu` on one shared memory, and code tracking is per kw_cpu.
  Built with `-Dkwemu-atomics` (`core.smp`), exclusives and LSE are wasm
  atomics (a load-exclusive's value is what the store-exclusive
  compare-and-swaps against: ABA goes unnoticed, as in QEMU), everything
  is seq_cst, and a barrier is a seq_cst RMW of `Hart.fence_word` (a
  locked instruction on x86-64 V8, about 4.3 ns, against 8.9 ns for
  `atomic.fence`; an atomic load costs nothing extra in V8, and is a
  read-modify-write in JavaScriptCore; 2026-11-16). Without
  the option everything assumes one CPU.
- **Precise state.** Ops update `kw_regs` directly. On a fault mid-block,
  pc is recomputed from the ops (`pcAt`) and the budget refunded. `icount`
  and the budget are exact: a block that does not fit the remaining
  budget is single-stepped. `*irq_pending` is polled at every block end.
  An interpreted self-loop that an interrupt ends still counts its passes
  towards the compile threshold (`loopDone`): under a stream of IPIs a hot
  loop otherwise never got compiled.
- **Cache.** 32K block slots, 413K op slots (6.45 MiB of the 9 MiB
  `KW_CPU_SIZE`; the data TLBs past 1024 entries each, their fill log
  and the reverse maps take 35K). The op arena has a nursery (285K slots)
  where blocks are decoded and a tenured ring (128K, `ten_default`) where a block's ops
  are copied when it is compiled. When the nursery fills, only its ops
  are discarded: blocks keep their table entry with pc, host and compile
  countdown (`op_gone`), a re-decode of the same pc and host goes on
  counting, and compiled code keeps running. The ring makes room by
  dropping its oldest blocks and their code; 128K ops hold what one run
  of claude or bun compiles, which the next process then reuses
  (a64/performance.md, Tenured ring). Tenured ops are numbered on for
  good (ring position = number modulo size), so a module's member check never
  mistakes a later copy for the one it was emitted from. The table
  replaces the way with less countdown progress (compiled counts as most);
  the survivor loses half its progress. Only kw_cpu_init, kw_set_isa and
  kw_host_reset drop everything. Why so: a64/tier.md, The op arena. The
  block table cannot grow past 64K entries (region members are u16 block
  indexes); a larger nursery was no faster (measured beyond 320K ops;
  a64/performance.md, Tenured ring).
- **FP** (`fpu.zig`). All five rounding modes and flags exact. RNE uses
  host-float fast paths with exact inexact detection. f64 FMA uses Boldo
  & Melquiond's emulated FMA (Dekker product, TwoSum, round to odd),
  checked against the integer path on more than 2M cases. A64's rules are
  applied on top in `src/a64/fparith.zig`. Its unit tests run in `zig
  build test`.
- **Dispatch** is one central `while (true) switch` over the op kinds (A64:
  `opexec.runOps`), a loop over a single `br_table`. Keep it that way: a
  threaded `switch` (`continue :sw`) gives every handler its own
  `br_table`, a 7x larger run loop and much slower cold code (Rejected
  designs). Per guest instruction the loop costs the same on hot and on
  cold code (a64/performance.md, Where the time goes).

## JIT tier

**Scope.** A decoded block (not raw instructions) is translated into one
wasm function. Hot blocks that branch to each other share one module (a
region), also across pages. What the ISA translates is its own (a64/jit.md);
an op it does not translate ends the compiled prefix: the code hands that
op back and the interpreter finishes the pass. A block whose first op is
not translated is never compiled.

**Generated code.** `f(x, cpu, irqp, jl: i64) -> i64`, where `x` =
`&regs.x`. Guest registers live in wasm locals, loaded on entry and
written back at a single exit. Loads and stores inline the data-TLB fast
path on the same `tlb_r`/`tlb_w` arrays; a miss hands the op back before
it executes, which covers faults, straddles and stores into code pages,
so SMC detection is unchanged. A self-loop becomes a wasm `loop` that
polls `*irqp` and checks `jl` at each back edge. The result is `(jl_left
<< 8) | code`: 0..63 = handed back before op k, 64..127 = done
(terminator retired, or a stop), 128+k = side exit at op k. The code
depends only on pc, the ops, cpu-relative offsets and block-table
positions, never on host addresses or generations: a revalidated block
keeps its code, a re-decoded one frees it. Modules use MVP instructions
plus memory64, and fixed-width SIMD only when the host offers it (and
relaxed SIMD's fused multiply-adds only where the host found them fused),
and wide arithmetic's `i64.mul_wide_s`/`i64.mul_wide_u` only where the
host compiles both.

**When.** After a block has retired 2^17 interpreted instructions,
counted per entry and per self-loop pass. The countdown lives in the
block's state word, so a block never compiled costs one load per entry.
Eager mode (caps bit 2) compiles on first entry, for tests. Compiling
everything eagerly is much slower for short programs (riscv64 guest: 13
vs 110 MIPS); a64/performance.md has the thresholds tried. The threshold
follows the host's compile cost: `jit.ts` tells kwemu in each compile's
result whether its compiles are slow (over 68 µs per KiB of module for
compile, instantiation and first call, judged after 64 compiles; back
below 54), and blocks decoded from then on count 2^18 while they are
normal and 2^19 while they are slow (`costShift`: one step, at most
`max_cost_shift` = two). A host that compiles synchronously inside the
import, as SpiderMonkey does, pays for the whole module there and can
need 2^19. An i7-10700K in Node 24 compiles at
40-50 µs/KiB (a Galaxy S21's Liftoff alone about 53). There, in the sum of
`test/app-bench.mjs`'s commands (two sessions, 3 boots each, 2026-12-01),
2^17 and 2^18 tie (-0.6%, -1.2%) and 2^16 is 8% slower; with every compile
made 2x as slow (a spin after it) 2^18 was 4.8% and the adaptive
threshold 2.1% faster than 2^17, at 4x 6.8% and 7.7% (adaptive 7.0%),
while 2^16 was 12% slower and 2^19 (one boot) no better than 2^17; the
cap, not the ratchet, was the win (the adaptive threshold alone moved
little), so the built-in threshold stays 2^17. The
Perl kernels (`work.pl 1`) compile about 1% of their time and moved only
within their noise (about ±8%).

**Slots.** kwemu owns 1024 stub functions in the function table: no
table growth and no allocator. A stub returns "handed back at op 0", so
an empty slot is harmless. When all are in use a clock (second chance)
evicts one. Slots are freed only from `run` between entries, never from
inside compiled code. `kw_cpu_init` forgets slots without freeing them,
so a host must accept a compile into an installed slot. `kw_host_reset`
(a restored snapshot, whose table is a new instance's) forgets them the
same way, sets every block's `jx` back to `never`, asks
`kw_host_jit_caps` again and resets the cache.

**Emit buffer.** 32 KiB inside `struct kw_cpu`. A module that does not
fit is emitted again with less: fewer region members (the ones found last
are dropped and the region is closed), then 3/4 of the hot block's ops
each time. A module that overflowed is never handed to the host.

### Regions

A module holds up to 16 decoded blocks (members), on any pages. The body
is a `loop` over a `br_table` with two entries per member: its checked
entry, which falls through into the member, and the member itself (only
for the member `run` entered). A member that leaves towards a member
(terminator, side exit, or an indirect branch whose target matches a
member's pc) sets the index and branches to the loop; other exits return
to `run`, or enter the next module themselves (Chaining). `cpu.jit.cur`
names the member a region left from.

- **Home and guest members.** A block's state word names one region, its
  home (`compiled | member << 16 | pool entry`), and `run` enters it only
  there. A region may also hold copies of blocks whose home is elsewhere
  (guests): a member's code depends only on its decoded ops, so a copy is
  exact while the block holds the same decode. `State.members` lists
  both, `member_op` the low 16 bits of each member's op index.
- **Membership.** When a block gets hot, `compile` takes it, the members
  of an open region of the same virtual page that has room (that region
  is replaced; with chaining, only regions with one live home or stale
  code in the block's slot qualify),
  the blocks of that page that could be members and have
  counted at least a quarter of the threshold (`pageWarm`, which probes
  every pc of the page; without it most of them got hot later, one at a
  time, and each compiled the region again to join it), then
  breadth-first the decoded, valid, not-yet-compiled
  blocks reachable through side exits, branch targets and call return
  sites (the ISA's `targets`), on any page. A self-loop's home is a
  closed module of its own (as a plain wasm loop it is much faster than
  as a member, and loops over big arrays hand back on every data-TLB
  miss, cheap only for a small module); it joins other regions only as a
  guest (growth along exits), where its back edge branches to its own
  member's `loop` (`backEdge`). A region cut to fit the buffer is closed,
  and so is a full one.
- **Growth along exits** (`noteExit`/`noteHot`). After compiled code
  leaves an open region (not a hand-back), `run` checks the block it
  looks up next. If it is compiled in another region (on any page, the
  region's own included; a self-loop too), it counts the exit (`hits`).
  After `grow_threshold` exits per KiB of the leaving region's module, the
  block joins that region as a guest: the region is emitted again and
  replaces the old module (if it does not fit, the old one stays,
  closed). Calls into libc and PLT stubs, functions spanning pages,
  blocks of the page compiled into other modules and self-loops entered
  from the region then stay in one module. `noteExit` tests the closed
  bit inline: on app workloads most exits leave closed or full regions
  (Numbers, Transfers between modules). A grow recompiles the
  whole region (a few hundred µs), so the threshold is high and per KiB
  makes big regions wait longer; a round trip through `run` costs about
  30 ns (A64, 7-Zip's LZMA, 2026-11-23). The threshold is close to
  break-even: one recompile of a 14 KiB region costs about as much as
  190K transfers (estimated, 2026-12-02), and faster growth loses
  (Rejected designs).
- **Checked entry** (`checkedEntry`). Every branch into another member m
  goes through m's checked entry: `jl` covers all of m; `*irqp` is 0; and
  at the first entry into m in a run of the function, m's `op` is still
  the op index it was compiled from and m is valid under the current
  exec-TLB fill of its page (`tgen` is the generation of one of the two
  exec-TLB entries of m's set). l_g has a bit per member that passed
  these two (the entered member's is set): nothing in compiled code
  changes a block or the exec TLB, so they hold until the function
  returns, except after an interpreter call that stored into decoded code
  or ran IC IVAU, which clears l_g (`forgetChecks`). Checking every entry
  cost the hop-heavy harness guests 11-16% (fib, sha, interp; 2026-12-01).
  Then it charges m. An
  indirect branch to the start of the running member tests only `jl` and
  `*irqp`. A failed check returns "done" with pc = m's start, and `run`
  looks m up. The checks exist once per member, and a branch site is 6
  bytes (an indirect target 18); inline checks per site would be 40% of
  module bytes in apk (riscv64 guest).
- **Register file.** The prologue loads the union of the registers any
  member uses (the ISA's `blockUse`), the single epilogue writes back the
  union of those written. ISA state kept as emit-time knowledge (A64:
  lazy NZCV) is made architectural before every branch that leaves
  straight-line code (`sync`).
- **Invalidation.** A re-decoded member loses only its own home state
  (`dropMember`); its copies elsewhere fail the op check from then on. A
  region is freed when its last home member goes, when the clock evicts
  it, when it is grown (replaced), or on `resetCache`.
- **Chaining** (caps bit 9, `Emit.chainOut`). At the single exit of every
  function (registers stored, pc and `cpu.jit.cur` written), code that is
  "done" (a region's side exits refunded; a one-block module refunds its
  own) does `run`'s fast path itself: the block-table lookup of pc against
  the generations of its page's exec-TLB set, compiled, the budget covers
  it, `I.poll` says nothing stops it; then it charges the block, sets its
  clock bit, names it in `cpu.jit.cur` and tail-calls its slot
  (`return_call_indirect`; the pool's table indices are
  `State.slot_base + slot_off[i]`, the linker places the stubs in no
  order). Anything else returns to `run`. Tail calls keep the wasm stack
  flat, so the host stack does not grow with the guest's call depth;
  where tail calls do not pay (JavaScriptCore on a phone or in Bun:
  `jitTail()`) there is no chaining. Growth
  along exits goes on: `State.cur_slot` names the module that runs (set by
  `enter` and by every chained entry), `chainOut` counts an exit from an
  open region to another module's block in that block's `hits`, and the
  exit that reaches the threshold returns to `run`, whose `noteExit`
  (with `cur_slot`) grows the region.
- **Module format v2** (caps bit 8, `emitRegionV2`, off by default). A
  region's members are split into clusters, the strongly connected
  components of their branches (`I.clusterEdges`), and each cluster is a
  v1 region body in a function of its own; `f` calls the entered member's
  cluster, and a branch to a member of another cluster stores the
  cluster's registers and tail-calls that cluster (jl carries the
  member's position). A region of one cluster stays v1.

### Invariants (what the tests check)

- Compiled code must leave exactly the state the interpreter would:
  registers, flags, memory, faults and `icount`.
- Budget and `icount` are exact: `run` charges the entered member in full,
  every further member is charged before it runs and only if `jl` covers
  it, and a side exit refunds the rest of the member it leaves. A budget
  that ends inside a member stops at its start, and `run` single-steps.
- IRQ latency: every member branch and self-loop pass reads `*irqp`, so it
  is read at most 64 instructions apart, as in `run`.
- Precise state on fault, trap and hand-back: registers are written back
  at the single exit, and `run` continues from op k of the named member.
- A member runs only while it is the decode it was compiled from and valid
  under the current fill of its page, checked at the first branch into it
  in a run of its function (Checked entry). Nothing in compiled code
  changes the exec TLB, so the check holds until the function returns. Flushes, `kw_set_pgd`, IC IVAU, SMC, remaps and
  unmaps stop exactly the branches into the affected page.
- SMC: compiled stores into code pages miss the write TLB and hand back;
  the interpreter's store retires the generations.
- Flushes, `kw_set_pgd` and IC IVAU only retire generations: revalidated
  members keep their code (the tests check nothing is recompiled).

The A64 tests that check these: a64/tier.md and a64/jit.md, Tests.

### JIT on several CPUs

An SMP kernel (kernel/smp.md) runs one instance of the module per CPU, in
its own thread, on one shared memory. The JIT is per CPU:

- **Per-CPU code.** Each CPU has its own `struct kw_cpu` (block cache,
  TLBs, slot pool, emit buffer) and its own instance with its own
  `__indirect_function_table`; `kw_cpu_init` asks that CPU's host for the
  caps. A `kw_cpu` is used only by its own CPU, so a module of one CPU is
  never reachable from another; a task that moves finds a cold cache and
  compiles again. Sharing modules would need instantiating in every CPU's
  thread, a slot installed in every table before any CPU enters it, and a
  free that waits until no CPU runs it; and V8 compiles the same bytes
  again in each thread (a64/performance.md, Rejected designs).
- **Interrupts.** Compiled code polls the `irqp` it is called with (taken
  from the CPU's own `irq_pending` at every call; nothing is baked into a
  module). With a shared memory (caps bit 3) the load is
  `i32.atomic.load` (a read-modify-write in JavaScriptCore, so the kernel
  gives each CPU's word 128 bytes to itself): a plain load in a loop that stores nothing may be
  hoisted, and another CPU's IPI (a TLB shootdown waits for the answer)
  would never be seen. Nothing in compiled code waits for another CPU.
- **Compile window: compiles do not hold up TLB flushes.** A compile
  (gathering, emitting, `new WebAssembly.Module`, `new Instance`, V8's
  first-call compile, `table.set`) takes 0.1-0.4 ms, up to a few ms, and
  polls no interrupt. `jit_busy` in `struct kw_cpu` (kw_emu.h, "jit_busy /
  flush_all") is 1 from before the region is gathered (`windowOpen`) until
  after the host returns (`windowClose`), and nothing in between runs
  guest code, reads guest memory or walks a page table. A flush (tlb.c
  `kw_flush_later()`) that finds a target busy sets its `flush_all`,
  `smp_mb()`, and skips it if it still reads `jit_busy` (kwemu's
  `jit_busy = 1` is a seq_cst store, so the user stores before it are
  visible). kwemu stores 0, then takes `flush_all` with an atomic
  exchange: either the flusher saw the window closed and waits as before,
  or kwemu sees the mark, flushes everything and `run` looks the block up
  again (`Go.again`, also after a grow). V8 compiles a wasm function at its
  first call: every module starts with `if (cpu == 0) return 0`, and the
  host calls `f(0, 0, 0, 0)` inside the import (`flags` bit 0), so that
  compile is in the window too. Before gathering, kwemu takes an interrupt
  already pending (an IPI whose sender waits), and the block compiles at
  its next pass. Still waited for: an IPI raised in the ~1-2 µs between a
  flusher's read of `jit_busy` and its IPI; IPIs that are not TLB flushes;
  reschedule IPIs; frees (`table.set`, a few µs, outside the window). The
  20 ms yield to the host is skipped by flushes the same way
  (kernel/smp.md, MM).
- **Flushes** retire generations on each CPU, as on one CPU; a flushed CPU
  revalidates each block before running it again, and a block rewritten or
  moved is decoded again and its code freed. Code another CPU's guest
  changed is seen after IC IVAU on any CPU (the code epoch, a64/tier.md).
  Safety holds regardless of timing: decoded blocks and compiled code hold
  no host addresses (compiled code reaches guest memory only through this
  CPU's data TLB), so stale code only runs old instructions with current
  translations.
- **Atomics** in compiled code are the ISA's (a64/jit.md); the monitor
  lives in the CPU's `Hart` (cleared at every entry to user mode), never
  in a module.
- **Task switches.** Compiled code writes registers back at its single
  exit (chained modules each at theirs) and returns to `run` before the
  kernel can run, so a task's state
  is in `kw_regs` whenever it can be switched out or moved.
- **Host.** Each CPU's thread has its own `JitHost` (js.md, CPU threads),
  whose counters CPU 0's host reads; it yields to its event loop every
  20 ms of user code, without which V8 never finished collecting freed
  modules there.

### Host contract

These imports exist only with `-Dkwemu-jit`. The kernel host is
`js/core/jit.ts`, the test host `test/kwemu-jit-host.mjs`.

| Import | |
| --- | --- |
| `kw_host_jit_caps() -> u32` | Called once from `kw_cpu_init`, by each CPU on its own host. Bit 0 = JIT available (0: never compile). Bit 1 = 32-bit memory (lowered kernel: the code imports a 32-bit `env.memory` and wraps addresses). Bit 2 = eager. Bit 3 = shared memory (the code declares `env.memory` shared, with a maximum of 65536 pages for memory32 and 262144 for memory64, and reads `*irqp` atomically; set when the kernel's memory is a SharedArrayBuffer). Bit 4 = the host passes the kernel's function table as `env.table` (A64 calls its interpreter through it; `jit.ts` always sets it). Bit 5 = the engine compiles fixed-width SIMD (`jit.ts` sets it when `WebAssembly.validate` accepts a small SIMD module; the test host unless `KWEMU_JIT_SIMD=0`). Bit 6 (only with bit 5) = the engine compiles relaxed SIMD and its f32x4/f64x2 `relaxed_madd`/`relaxed_nmadd` are fused here (both hosts set it after a start-up probe whose operands give 2^-54 and 2^-24 fused and 0 unfused: V8 on an x86-64 without FMA3 is unfused, Safari 27.2 has no relaxed SIMD; the test host unless `KWEMU_JIT_FMA=0`). Bit 7 = tail calls pay on the engine (`jit.ts` `jitTail()`: they validate and the engine is not JavaScriptCore on a phone or in Bun; `KW_JIT_TAIL=1` or `0` answers instead; the test host unless `KWEMU_JIT_TAIL=0`). Bit 8 = regions in module format v2 (`jit.ts` with `KW_JIT_V2=1`, the test host with `KWEMU_JIT_V2=1`). Bit 9 = chaining, with bits 4 and 7 (`jit.ts` unless `KW_JIT_CHAIN=0`, the test host with `KWEMU_JIT_CHAIN=1`). Bit 10 = wide multiply (each host validates a module containing both `i64.mul_wide_s` and `i64.mul_wide_u`). |
| `kw_host_jit_compile(ptr, len, slot, flags) -> i32` | Compile the module at `ptr` (imports `env.memory`, maybe `env.table`, exports `f`) synchronously with `new WebAssembly.Module` and `table.set` its `f` into `slot` (a BigInt for table64). 0 = installed, -1 = failed (slot untouched, that block is never compiled), -2 = busy (slot untouched; the block keeps its countdown and is compiled again when hot, `jit.ts` while the engine has not collected), > 0 = installed, and the threshold of blocks decoded from now on is the built-in one times 2^(result - 1), at most one step up (`jit.ts`: 2 while its compiles are slow, else 1; kwemu.md When; the test host always 0). `flags` bit 0: `f(0, 0, 0, 0)` returns at once, and the host calls it once so V8 compiles it inside the compile window. |
| `kw_host_jit_free(slot)` | Put back the stub that was there before the first compile, and drop the module. |

kwemu's 1024 stubs are the last 1024 entries of the kernel's exported
`__indirect_function_table`, distinct in `vmlinux` and after the Binaryen
lowering: check that again after changing link flags or Binaryen passes.
`jit.ts` installs only into existing non-null slots, restores only slots
it installed, never throws into the kernel, and counts compiles, frees,
failures, bytes and time (`stats().jit`, CLI `--stats`, page
`KW.jitStats()`).

**Collecting freed modules.** Engines collect a freed module only when
their GC runs, and a module costs more memory than the GC is told about
(JavaScriptCore counts the kernel's wasm memory in its heap, so with 512
MiB of RAM it waits for about 3 GB of further allocation; V8 in Chromium
waits for about as much as the external memory it holds; Node for 64
MiB). So `jit.ts` tracks modules with a FinalizationRegistry on their
instances, which the table's functions keep alive until a free
(SpiderMonkey's instance does not keep its Module object alive, so a
Module can be collected while its code is still in the table). While 256
or more freed modules are uncollected (`RETAINED_NUDGE`), it allocates
and detaches an ArrayBuffer on every compile (not on a free, which is
outside the compile window). The nudge starts at 64 MiB, doubles up to 4 GiB
whenever nudges have seen no collection for 250 ms, and halves when an
allocation fails. In SpiderMonkey (Firefox's user agent) the nudge is not
detached: its collection runs at the next tenured allocation, which
`transfer(0)` makes before it detaches, and would keep the nudge and set
the next threshold to 1.5 times memory plus nudge, so that after two such
collections even 4 GiB nudges led to none; undetached ones add up to the
threshold and are garbage at the collection. At 2048 uncollected
(`RETAINED_LIMIT`) it refuses compiles, and kwemu interprets those
blocks. Measured 2026-11-13: a
14,000-module WebKit session stays at most ~620 uncollected with no
refusals but grows by about 50 MiB (unexplained); Chromium stays below
700. Counters: `collected`, `retained`, `maxRetained`, `gcNudges`,
`refused`.

**Compile cost, and why it stays on the kernel's thread** (riscv64 guest,
2026-11-14, 1644 real modules of 6.5 KiB on average, mean µs per module):

| engine | `new Module` | `new Instance` | `table.set` | first call | later calls |
| --- | ---: | ---: | ---: | ---: | ---: |
| Node 24.22.1 | 60 | 12 | 0.7 | 167 | 0.6 |
| Chromium 151 | 80 | 12 | 1 | 261 | 0.8 |
| WebKit (Safari 27.2) | 145 | 9 | 0.6 | 2 | 0.6 |

V8 compiles lazily: `new Module` only decodes and validates (about 55 µs
+ 6 µs/KiB) and the first call compiles with Liftoff on the calling thread
(16 µs + 30 µs/KiB), which `jit.ts` now makes inside the import (counted
in `compileMs`). JavaScriptCore compiles in the constructor. TurboFan
tier-up already runs on background threads. Even if compiling were free,
a set of shell commands would gain 2.4% and `npx --version` 4.5%; an
asynchronous install could only land at the 20 ms yields, leaving a hot
block interpreted that long instead of the ~0.25 ms compiling takes.

## Measuring

The guest has no perf events; host-side `perf` works (a64/performance.md,
Measuring).
`kernel/build.sh stats` builds a `-Dkwemu-stats` bundle of the UP kernel
only, so counters come from one CPU and time samples (which need two or
more) from the regular bundle; the CLI's `--stats` prints its counters
for the whole run at exit (`JitHost.kwemuStats()`, `stats().kwemu`). For a window inside a run, a
host driver calls the exported `kw_debug_stats` at markers the guest
prints (for example `@@S name` / `@@E name` around each command). Either
finds the cpu through the stats-only export
`kw_debug_cpu_of_jit_buf(ptr)`, where `ptr` is what `kw_host_jit_compile`
receives; `icount` is at offset 32. `[kwemu-free]` counts the modules
freed by reason (`jc.Why`, `Jx.free_why`). Exit counters (`[kwemu-exits]` and
`[kwemu-jx]`, indices in `jc.Jx`): every entry ends as a hand-back, a
side exit (`exit_side`, of which `exit_side_region` from region members),
a direct or indirect terminator, or a stop (`exit_stop`: budget,
interrupt or a failed checked entry); compiled code tells `run` which
through the done codes. `next_by` crosses that with the class of the
block run next (`jc.Nx`: same block, never compiled, not yet compiled,
same region, a self-loop module, another region that could grow, or a
full one). The A64 counters and bench scripts: a64/performance.md,
Measuring.

**Comparing two builds** (2026-12-03, one x64 host, V8). Judge by
main-thread cycles (`perf stat` of the kernel's thread), paired per round
against the reference boot of the same round, later runs, with
instructions alongside: changes that ran fewer host instructions have
lost in cycles more than once. A build against a byte-identical copy of
itself shows per-row medians of up to ±2% at 8 rounds and -6% to +2.4%
at 5, and single rounds from -29% to +26%, so a row that moves 1-2% is
not resolved. Most of that spread is guest address randomisation
(Numbers, Variance between runs), and those figures are from boots with
it on: with `randomize_va_space` 0, the base's default
(kernel/guest.md), the hand-back counts of a row are the same in every
run, which makes smaller effects measurable. A fixed layout may also sit
in the slow mode in every run, so look at the hand-back and stop
counters of both sides, and confirm a result with randomisation on
(`ASLR=2` in `test/work-bench.sh` and `test/app-bench.mjs`). When
instructions fall by several percent on a row the change should not
touch, suspect the layout of those boots, not the change. Check that two
bundles that should differ are not byte-identical: `zig build` can
install a cached `libkwemu.a` with its old modification time, and the
kernel is then not linked again. The unit tests pass when a module is
invalid wasm (the block stays interpreted): read the `compile failures`
count in each variant's summary line.

**Guest pc profile** (any build; CLI `--profile FILE [--profile-hz N]
[--profile-insns N] [--profile-root DIR]`, SDK `createKernel({ profile })`,
`vm.profile()` and `symbolizeProfile()`, `js/core/profile.ts`; kernel
`arch/wasm/kernel/prof.c`): a histogram of user code in two domains, by
the file and file offset of the code over every process (`sites`, 4 KiB
`pages` of files, `files`; anonymous memory, such as a guest JIT's code,
keeps its raw address per process) and by command, process and user pc
(`rows`, `procPages`), as JSON with the commands and per-CPU totals, and a
table on stderr. `--profile-root DIR` (a host copy of the guest's root, such
as `vendor/build/distro/debian-root`) or `symbolizeProfile(report, read)`
add the nearest ELF function symbol (.symtab, else .dynsym) and `symbols`.
Time samples: a sampler
thread (`js/node/sampler.ts`; Node only) sets IRQ 9 in every CPU's word
`hz` times a second (default 1000) without a notify, so it needs a shared
memory (the SMP kernel, `--cpus 2` or more; otherwise instruction samples
only). kwemu stops at its next poll; the kernel records the pc, and from
`kw_debug_last_stop(cpu, &block)` (a kwemu export outside the ABI, written
only on interrupt and budget returns) the tier that saw the bit (entry,
reference, decoded, compiled, budget) and the start of the block that ran
before (of a compiled region, the member it left from: `jc.lastBlock`),
which is the code that used the time (the stop pc is the next block's
start). A tick taken when the last kw_run retired nothing, or
outside user mode, is a kernel or idle sample; a tick whose bit is still
set from the last one counts as missed (the CPU idles or is in one long
kernel stay). Instruction samples: every `insns` user instructions of a
CPU (default 10^6), exact, at the next pc to retire: `user_mode_loop()`
lowers `cpu->budget` to what is left of the period and gives the slice the
rest back. Each user sample names the file behind its address (the block
before, else the pc) and the offset in it. The VMA lookup needs the task's
mmap_lock, so a user time sample is only noted in the interrupt and
recorded by `do_user_interrupt()` right after it, and an instruction
sample in `user_mode_loop()`: task context, interrupts off, nothing held,
so a trylock, never a sleep (a busy lock leaves the file unknown, counted
in the report's `where`). A file gets an id when first seen (by device and
inode) and its path (`d_path` of the path the task sees, so an overlay's)
once, in a table of 512 names of 128 bytes that the host reads by id; when
it is full, further files are counted, not named. Each CPU writes its own
ring of 512 samples; the host drains them on the kernel's thread every 20
ms (at the 20 ms yields while user code runs) and counts what was dropped,
which happens at periods under about 10^5 instructions. Off, the kernel's
cost is one load per kw_run and a call per interrupt.

## Numbers

Rules for numbers: a64/performance.md (interleaved medians, machine, date,
command).

**SMP with the JIT** (riscv64 guest, 2026-11-16, 16-core host, lowered
kernels, 12 rounds in random order, medians). Compiled code costs the same
on every CPU count (int and fp loops within their IQRs; a memory loop -7%
on the SMP build, from its atomics); kernel-side costs (clock_gettime 349
to 416-439 ns, fork+exit+wait 0.13 to 0.19-0.25 ms) are the SMP build's.
Parallel compiled loops scale linearly: N threads of a spin loop take as
long as one (1.99x on 2 CPUs, 3.93x on 4); `kwjob N` (N parallel gzip,
bzip2 and awk jobs) is 1.94x on 2 CPUs and 3.81x on 4. Host memory (peak
RSS after `kwjob N`, JIT vs `--no-jit`): 1 CPU 244 vs 193 MiB, 2 CPUs 365
vs 300, 4 CPUs 457 vs 394; a CPU thread costs about 100 MiB either way.

**IPI answers** (`kwipi` in `vendor/smp-deferred/tools`: CPU 0 mprotects a
page back and forth, each call a shootdown that waits for CPU 1): with CPU
1 in a compiled self-loop p50 1.8 µs, p99 3.3, p99.99 74 (interpreted
2.0 / 3.8 / 210). Single calls of about 1 ms in every mode are the
host's scheduling.

**Compile stalls** (riscv64 guest, 2026-11-17; kwipi `churn`: CPU 1
compiling all the time, 2 CPUs, 20 s, 4 boots, medians), before and after
the compile window: mprotects in 20 s 5.53M to 7.07M, p99.9 130 to 13 µs,
max 20.0 to 3.9 ms, calls over 1 ms 194 to 3. Without the host's first
call in the window: p99.9 47 µs, max 16.5 ms. Real workloads compile far
less (a node set on 2 CPUs: 1-2% of the CPUs to answer were compiling);
there the time flushes spent waiting fell from 145 to 18 ms on 2 CPUs and
206 to 46 ms on 4. The remaining long waits overlap the 20 ms yield
(median 32 µs, up to 19 ms while V8 runs finalizers). The window costs
nothing measurable (`compileMs` rises 2.6x because it now holds V8's
first-call compile). kwstorm + kwmmstress and kwtlb on 4 CPUs with the
JIT: no errors, and each CPU still collects what it frees.

**Sizes** (2026-11-23). `struct kw_cpu` with the JIT leaves 11,840 bytes
of `KW_CPU_SIZE` spare, 3,312 in a `-Dkwemu-stats` build (`jc.State` is
117,376 bytes, of them the 32 KiB emit buffer and `members` and
`member_op` 64 KiB at 16 members; every block carries an 8-byte `jx`):
check the headroom before growing JIT tables. A table can take its room
from the op nursery instead, with no change to `KW_CPU_SIZE` or the ABI
(a 32 KiB table costs 2048 ops; the data TLBs past 1024 entries,
their fill log and the reverse map take 35K ops this way).

All of the following: 2026-12-02 to 12-04, i7-10700K, Node 24.22.1 (V8), UP
bundle, 1 CPU, the rows of `test/work-bench.sh` (Perl kernels `perl-k1`
to `k6`, `perl-start`, Python start and compile, a C build, a shell
process loop, dpkg, `claude --help`, `npm --version`, `bun cpu.js`,
`node cpu.js`); other engines, arm64 hosts and SMP were not measured,
except by the synthetic model at the end.

**Transfers between modules.** A chained transfer costs about 65
main-thread cycles more than a hop inside a module (64.5, fitted over
18 Perl points), and about 190 host instructions (measured by
injecting transfers: 190 instructions and 60-70 cycles each). The rows
make 2-39 transfers per 1000 guest
instructions (Perl kernels 26-39, node 27, python 25-28, claude 22, bun
and the C build 19-20, npm 12.5, the shell loop 2.3), which is an
estimated 16-25% of main-thread cycles on the Perl kernels, 9% on node
and bun, 7-8% on python, 5% on claude and the C build, 2-3% on npm and
`perl-start`, 0.4% on the shell loop. By the branch that leaves (Perl
kernels / the other rows): side exits 9-44% / 17-64%, BL 4-15% /
11-28%, BLR 2-27% / 0-16%, RET 19-41% / 11-32%, BR 0-9% / 0-15%. A
64-entry shadow call stack predicts 68-86% of the Perl kernels' RET
transfers at its top entry (apps 41-78%). 75-93% of transfers (apps
78-100%) leave exit sites that only ever had one target; the hottest
target module of a source module takes 44-63% (apps 50-77%), the top
four 82-95%. The region they leave is open in 41-69% of the Perl
kernels' transfers and 18-37% of most other rows' (node 60%), full (16
members) in 16-49%, closed by bytes in 0-39%, a self-loop module in
0-14% (the shell loop 30%, `perl-start` 25%). Inside regions the Perl
kernels take 54-79 member hops per 1000 instructions (`loop` +
`br_table`), and 0.05-4.5 entries through `run`.

Where the cost sits (host profile of perl-k1, k5 and k6, later runs,
share of main-thread samples): module bodies 52.9%; the chained exit
9.6% (the block-table lookup 5.3%, the compiled test and growth
counting 1.8%, the rest 2.5%); the prologue 9.0% (frame 2.7%, register
loads 3.3%, dispatch to the entered member 2.0%, moves 1.0%); the
epilogue 3.1%; V8's tail-call sequence 2.1%; exit edges 2.0%; loop head
and `br_table` 1.6%; `kw_run` 8.1%, modules still in Liftoff 4.3%. So
code tied to transfers is about 27% of the main thread. A
second profile over all six kernels (`work.pl 8 1`) agrees: module
bodies 60.1%, code tied to transfers 29.0% (the lookup 5.5%, prologue
loads 3.9%, the epilogue 3.8%, frame 2.8%, the tail call 2.3%, exit
edges 1.9%, loop head and `br_table` 1.8%, dispatch 1.7%, growth
counting 1.7%, the rest 3.6%), `kw_run` 4.1%, other interpreter
functions 4.3%, small or Liftoff modules 2.6%.

**Host cost per guest instruction, and a loop that fits one region**
(2026-12-03, same host, the kernel's thread only). The Perl kernels k1-k6 run 19.1,
20.1, 23.1, 24.0, 19.4 and 24.0 host instructions and 6.9, 9.1, 9.9,
13.5, 7.9 and 10.0 cycles per guest instruction (9.29 weighted), at
1.8-2.8 instructions per cycle and 1.7-8.6 branch misses per 1000 guest
instructions; module bodies alone are 5.58 cycles and about 12-13
host instructions per guest instruction (estimated from the profile
shares). A Perl-shaped dispatch loop in the JIT harness costs 21.4
host instructions and 6.4-7.0 cycles per guest instruction with 16
members; built with 32 members, so that the loop is one region and 8.7
transfers per 1000 guest instructions go away, 18.5 and 5.3-5.4 (four
alternating rounds). That is about 330 host instructions and 150 cycles
per avoided transfer, but the same change turns 16 compiles into 1 and
alters the region's shape, so it overstates a transfer: use the 190
instructions and 65 cycles above. Harness kernels that fit one region
run from a few KiB of code that stays in the L1 instruction cache, so
they also understate what module bodies cost on Perl (Front-end bound,
below). What a transfer carries:

- *Register traffic.* The prologue and epilogue follow the union over
  all members (Regions, Register file): 150 sampled Perl modules have
  7.6 members, 17.3 prologue loads and 17.3 register store sites on
  average (21.7 loads with 8 or more members), whatever the entered
  path uses. Loading and storing all 32 X registers instead added about
  63 host instructions per transfer for about 34 more moves, so the
  union is about 60 host instructions per transfer on Perl (estimated
  from that). The union grows with the region (20-25 registers each way
  at 32 or 64 members). Little of it is recoverable: see Register
  traffic by path below.
- *The lookup's instructions are nearly free.* Running the block-table
  lookup twice in the chained exit changed neither instructions nor
  cycles beyond noise (21.42 against 21.40); its profile share is data
  misses on the block table and exec-TLB lines, or sample skid. This is
  why a transfer cache gains little.
- *Everything else in the one exit path:* the compiled test, growth
  counting, budget, poll, charge, the `cur` stores, the tail call, then
  the callee's frame and its dispatch to the entered member.

**Indirect jumps inside a region** compare the target against every
member in turn (`memberTail`, the ISA's region hook): the final module
of the dispatch loop above holds 260 `i64.eq`. Emitting each compare
twice added 1.15 host instructions and about 0.5 cycles per guest
instruction at 180 member hops per 1000 (22.5 against 21.4, four
rounds), so the chain costs on that order there. On real workloads
(2026-12-04, stats build) most indirect hops leave the region: 6-62% of
them land on a member, and the chain walks about 7-11 compares per hop.
Replacing the chain did not pass (Rejected designs).

**Register traffic by path** (2026-12-04, a census in a stats build:
at every exit of a module function, the registers the path taken since
entry read before writing and wrote, against the union the prologue
loaded and the epilogue stored; X0-X30, SP, V0-V31, NZCV and TPIDR_EL0
as one slot each). A module function runs 26-45 times per 1000 guest
instructions on the Perl kernels and moves 14.2-19.8 loads and
13.8-17.4 stores per run. A perfect mechanism (load at first use, store
only what the path wrote, the exiting member counted up to the op it
left at) would still move 7.3-9.9 loads and 8.3-11.1 stores: 0.44-0.75
of today's traffic on Perl, 0.36-0.50 on the app rows (python and perl
start, the C build, dpkg, claude, node). Only runs that never leave the
entered member are small (3.2-5.3 loads, 4.5-9.1 stores), and 42-88% of
Perl runs hop on (2-3.3 members per run; 26-46% on the app rows); one
Perl block alone touches about 10 slots. At about 1.85 host
instructions per slot the perfect bound is 1.8-6.7% of host
instructions on the Perl kernels (estimated); the one cheap design
(the entered member's registers at entry, the rest of the union at the
first hop, that member's writes at exit) 0.4-3.8% before its own cost
of a dispatch per run and a test per hop (about 1-2%). So register
traffic is not where most of a transfer's 190 host instructions can be
recovered.

**Growth by re-emission.** The dispatch loop took 15-16 compiles and
123-125 KB of wasm to end as one 15 KB module; with 32 members and no
need to grow, 1 compile and 20 KB. A compare tree of more than 16
blocks took 7 compiles and 116 KB, at 16, 32 or 64 members: the limit
is not the member count. Its three self-loop blocks each get a module
of their own first (a self-loop is never a member of a first region)
and then join one exit grow at a time; a block that gets hot late takes
its page over and starts another round. Every later run of the same
Perl script compiles 52-244 modules and 0.76-3.1 MB again, and V8's
background threads cost 0.6-5 cycles per guest instruction.

**What growth does and what stops regions** (2026-12-04, stats builds
without chaining, guest ASLR off unless said; perl-k2, perl-k4, python
compile, bun's cpu.js):

- Growth removes about 30% of transfers (perl-k2 25.4 per 1000 guest
  instructions in later runs against 37.8 with growth off, perl-k4 43.5
  against 51.1) and causes most recompiles of a later run: on perl-k2
  57% and 88% of the members recompiled in runs 2 and 3 had been
  compiled at the same pc and were freed by an exit grow; perl-k4 has
  81-104 grows and 48-57 exit grows per run. Perl sees no clock or ring
  eviction. On python compile and bun the tenured ring is the main
  cause (bun run 3: 1205 of 2154 same-pc recompiles were ring frees,
  603 grows, 302 reused block-table ways).
- With guest ASLR on a later run compiles about as much as the first
  (perl-k2 42-61 compiles against 17-19 with it off): 63-81% of the
  recompiled members are code that was compiled earlier in the boot at
  another address.
- Transfers on Perl leave regions that are still open 42-50% of the
  time, full ones 45-50% (perl-k2), ones closed by the byte limit
  20-25% (perl-k4). By exit kind: perl-k2 RET 32-41%, BLR 17-27%, side
  exits 10-21%; perl-k4 side exits 43-47%, RET 16-20%, BL 15-18%, BR
  about 11%.
- What the region search refuses is mostly "not decoded yet" (538 of
  620 refusals in perl-k2's first run), then "compiled elsewhere" and
  self-loops. Exits of open regions are spread evenly over their growth
  progress: a region reaches its shape one grow at a time.
- Per transfer the prologue and epilogue move 16-21 registers each way
  at 16 members, 20-25 with 32 or 64.

**Front-end bound** (2026-12-04, perl-k2 and perl-k4 at size 8, later
runs, the kernel's thread, host counters; per guest instruction unless
said):

| | perl-k2 | perl-k4 |
| --- | --- | --- |
| Host instructions | 20.25 | 23.41 |
| Cycles | 9.37 | 13.21 |
| Pipeline slots lost to the front end | 36.7% | 39.2% |
| Stalled on L1 instruction-cache misses, share of cycles | 10.5% | 18.0% |
| Stalled on iTLB or tag misses, share of cycles | 5.9% | 9.0% |
| L2 code misses per 1000 host instructions | 15.5 | 36.1 |
| Branch mispredicts per 1000 host instructions | 0.22 | 0.37 |
| Stalled on memory, share of cycles | 12.6% | 20.3% |
| V8's other threads, cycles | 0.95 | 2.48 |

It is the steady state, not warm-up: size 24 minus size 8 gives 18.6
instructions and 8.54 cycles on perl-k2, 22.1 and 12.8 on perl-k4.
Mispredicts and completed iTLB walks (0.008-0.023 per 1000 host
instructions) are not a cost. The code lines that take 90% of the
cycle samples are 246 KiB on 234 pages in 41 functions (perl-k2) and
400 KiB on 457 pages in 99 functions (perl-k4), against a 32 KiB L1
instruction cache; V8 holds 1621 TurboFan functions of 21.4 KB on
average, spread over 97 MiB with Liftoff copies between them. Inside a
hot module 4-9 KiB of lines carry 90% of its samples, but they span the
whole function, because the epilogue and the chained exit sit at its
end: the first 1 KiB of a module function (frame, register loads, the
dispatch to the entered member) takes 16% of main-thread cycles and the
last 3 KiB 14-20%. Fetch stalls are spread like the cycle samples, not
concentrated in one place.

So a change pays only if it removes host instructions without adding
hot code bytes, functions or indirect-branch sites. Every change that
cut transfers or host instructions by adding code lost in cycles on
this host: regions formed from recorded edges (transfers -27 to -32%,
host instructions -2.2%, cycles +3.3%; on the Perl rows alone with
guest ASLR off it gained, cycles -1 to -5.6%, and lost on the start-up
and app rows), bigger regions, registers as parameters with per-target
links (instructions +3.2%, cycles +14.8%), module format v2 (Rejected
designs). What gained removed instructions or bytes and added none:
fewer module bytes, the transfer cache, the inline FP conversions, the
larger data TLB. Branch hints added to the modules by a post-processor
(V8's branch-hinting flag on, 4 paired rounds): compiled bytes -9% and
-22%, tag stalls -23% and -12% (4 of 4), cycles +0.6% on perl-k2 and
-4.0% on perl-k4 (3 of 4, one noisy base round): not decided.

**The data TLB** (2026-12-04, 16 rows, main-thread cycles). 16384
entries per data TLB with the fill log and the reverse map, together
with the inline FP conversions (a64/jit.md), against 1024 entries with
a scan of the write TLB and generic calls: sum -3.8% cycles and -3.7%
host instructions over 4 paired rounds, lower in 4 of 4, every row at
or below zero. Over 10 paired rounds pooled over guest ASLR on and off:
sum -2.7% (lower in 9 of 10; instructions -2.7%, 10 of 10), dpkg -8.4%,
perl-k6 -6.5% (the conversions), python start -5.3%, claude -4.4%, bun
-2.6%, npm -1.7%; `perl-start` +1.7% there (4 of 10) and -1.2% (9 of
10) in 10 rounds of its own. What decides the shape:

- *No scan of the write TLB.* A page gets its first marked chunk again
  after every nursery reset (about 820 pages per reset in npm), so
  `markCode` runs 36-40 thousand times per `npm --version` run. A scan
  per call visits 648M entries per run at 16384 entries: npm +18% (and
  claude, the C build, bun and node slower), +4.3% at 4096, slower in
  every round. Through the reverse map the run visits 6.8K entries, and
  about 100 of the 40K calls find an entry to flag. At 1024 entries the
  map takes 3.2% off npm's host instructions and nothing off its cycles
  (the scan is a streaming loop). A log of filled write entries instead
  of the map does not help: it overflows inside one long node process.
- *The fill log.* Without it the shell process loop is 3.9% slower (4
  rounds): every context switch clears 2 x 16384 tags. With it the loop
  is 1.9-2.2% faster than at 1024 entries.
- *16384 rather than 4096.* 4096 entries gain less (sum -2.3% against
  -3.8%, 4 rounds) and left perl-k5 at +4.8%.
- *Memory.* 546 KiB per CPU (the TLBs past 1024 entries, the log and
  the 65.5 KiB maps) come out of the op nursery: 35K of 320K ops, with
  `KW_CPU_SIZE` and the ABI unchanged. npm resets the nursery 51 times
  per run instead of 44 and is still faster; the same shrink alone
  costs npm about 1%.
- Nothing is added to the store fast path, the read path or compiled
  code. A check of a per-page code bit on the store fast path would add
  an instruction there and was not built. Keeping marks across nursery
  resets would send stores to stale chunks down the slow path and fill
  the mark sets; with the map a re-mark is one bucket walk.

**Outside compiled code** (shares of the main thread, 2026-12-03, with
1024-entry data TLBs): perl-k3 `kw_run` 6.2%, the data-TLB slow paths
(`Cpu.loadSlow`) 4.2%, `Cpu.translate` 1.4%; perl-k4 `kw_run` 4.8%; perl-k6 `decode.exec` 2.1%, `kw_run` 1.7%
and about 3.4% in generic FP helpers (`simd_fp.mapUn`, `miscFp`,
`fparith.toFixed`, `execGeneric`, `jitGeneric`). Those generic calls of
perl-k6 (1.17M per run) are all `scvtf d,d` and `fcvtzs d,d`, which the
a64 JIT emits inline (a64/jit.md): perl-k6 6.2% faster in cycles (9 of
10 rounds, 6.5% fewer host instructions), no other row and not the code
size moving (2026-12-04).

**Engines and hosts, synthetic** (2026-12-03). A hand-built model of
the boundary (units of one function, 16 registers, 256 live units)
reproduces its cost on the x64 host (62-66 cycles above a hop inside a
module). The same model on an M4, ns per hop above a no-boundary
control:

| | Chrome 158 | Safari 27.2 |
| --- | --- | --- |
| Today's boundary, one module per unit | 40.0 | 15.4 |
| The same, each module's code start moved off the page boundary | 14.7 | no effect |
| A direct tail call with the registers as parameters | 2.2 | 4.5 |

V8 starts each module's code at a page boundary, so the entries of
one-function modules share instruction-cache sets: about 2.5x per
transfer in the model on Apple silicon (the same with 12 KiB units,
42.4 against 14.7), small on the x64 host. Whether real modules can be
moved is open: emitting a varying number of empty functions before the
region function moved Liftoff code on x64, but V8 still placed 30 of 79
TurboFan modules at page offset 0, and cycles were +2.0% (16 rows, 2
rounds); not yet timed on Apple silicon. The parameter count of a tail
call is free in V8 (flat about 2.3 ns from 5 to 64 i64 on x64, 4 to 31
on the M4) but not in JavaScriptCore (5.7 ns at 4 registers, 7.1 at 16,
11.0 at 31). A guest call and return as wasm `call`/`return` is slower
than a tail call on both engines once returns miss (4.1-5.9 ns against
2.2 at depth 8 in Chrome; on x64 about 200 cycles per unmatched return
at depth 8). The model has tiny bodies, no entries from `run` and no
misses, and it overestimated what a real emitter gains (Rejected
designs, registers as parameters).

**Compiled volume.** V8 compiles a module of 12.1 KiB (the mean) in 334
µs with Liftoff (64 µs + 0.022 µs per byte) on the kernel's thread and
5.52 ms with TurboFan (0.47 µs per byte) on a background thread.
Main-thread compiling is about 4% of a later run. Bytes as such barely
cost main-thread time: padding every module with code that never runs
(+34% bytes) changed main-thread cycles by +0.1% (compile time +5%,
background threads +7%). What costs is compiling the same code again
and running it in Liftoff until TurboFan delivers: where regions grew
more (Rejected designs, 32 members), each further compiled KiB went
with about 0.88 M main-thread cycles (fitted, R² 0.72; it mixes
recompiles, Liftoff time and the entry cost of larger modules), and a
profile showed TurboFan module code, `kw_run` and stubs 19% cheaper but
Liftoff code 4.6x and compiling +44%. Regions compiled again by grows
are an estimated 3-4% of main-thread cycles on most Perl kernels (k4
9.4%), 1-5% on the other rows, 10.8% on `bun cpu.js`, 0% on the shell
loop. V8 does not inline a call from a function past its inlining
budget (`--wasm-inlining-budget`, 5000 TurboFan nodes; region functions
are larger), and a helper function inside each module is called too
rarely to leave Liftoff, so code moved from the fast path into a wasm
function gets slower (Rejected designs). `--wasm-tiering-budget` changes
nothing here.

**Module bytes.** 1601 bytes per member over all rows (6653 modules,
12.1 KiB each). Shares, which overlap: data-TLB checks 40.2% (their
miss arms 19.3%), NZCV syncs at exits and member transfers 20.6%, exits
and hand-backs 11.8%, checked entries 7.2%, member branches 6.3%, op
bodies and the skeleton 29.1%. Shared sync stubs on leave arms, no pc
store on hand-backs, one stop arm per checked entry, a shared lookup
for indirect jumps and leave arms that carry their code as a block
value took 27% off (1175 bytes per member) with the member policy held
fixed: main-thread compile time -20 to -23%, background TurboFan CPU
-28 to -30%, main-thread cycles about -1% (within the ±2% a row
resolves; at -20% bytes a module compiled only 8% faster in Liftoff and
12% in TurboFan, since the bytes removed are cheap ones). Not built into the tree; its place would be a
host with few cores, where background compiles compete with the
kernel's thread (not measured).

**Variance between runs.** The same bundle runs the same command with
very different counters from one process to the next when the guest's
address randomisation is on (`kw.aslr=1`), through two mechanisms that
it decides per process (with `randomize_va_space` 0, the default, the
counts repeat). The counts below are
from 2026-12-03 with 1024-entry data TLBs; the data-TLB ones are not
measured again at 16384 entries, where fewer pages share an index:

- *Data-TLB conflict.* Two hot data pages with the same index in the
  direct-mapped data TLB (for example perl's data page and its stack
  page) evict each other, and compiled code hands every such access back
  to `run`: 1-3 M hand-backs in a run against a few thousand (they equal
  the conflict fills of one set). A hand-back costs about 900 cycles
  (fitted). Such runs are 2-10 of 30 on the Perl kernels and cost +4%
  to +47% (perl-k5: 3766 M cycles against a median of 2565 M); on node,
  bun, npm, python, the C build and dpkg 12-30 of 30 runs have a set
  with more than 50K conflict fills (node +22%, bun +9%); dpkg has
  about 2.2 M hand-backs in every run, spread over many sets (capacity,
  not one pair).
- *Block-table thrash.* A third hot block in a full 2-way block-table
  set replaces a region member; the member is decoded again with a new
  op number, so the region's checked entry fails on every branch into
  it (1 M+ stops) while the block is interpreted and counts down again,
  is compiled into another region, and is dropped again. A failed
  checked entry costs about 570 cycles (fitted). 0-9 of 30 runs on the
  Perl kernels (+1% to +13%); on node and bun 22-23 of 30, with 0.4-3.9
  M stale entries per run, an estimated 7-8% of their cycles (the C
  build, python and claude 2.5-4.5%).

Neither fix tried in compiled code or the block table is free on every
row (Rejected designs: victim way, taking back the tenured copy).

## Rejected designs

Measured under V8 (Node 24), on the riscv64 guest unless dated later; the
machinery is the same for A64 (a64/performance.md has A64's own). Do not
retry without a new reason.

| Idea | Result |
| --- | --- |
| Threaded dispatch (`continue :sw` per handler) | a `br_table` per handler, run loop 7x larger, `kwemu.o` 528 vs 363 KB; `npx --version` 6.14 vs 3.66 s with `--no-jit` |
| Tail-call dispatch (`return_call_indirect` chain) | about 2x slower |
| Fusing common op pairs | no gain |
| Multiplicative block-set hash | fixes collisions, but costs the interpreter 3-7% |
| ReleaseSmall for libkwemu | about 5% slower than ReleaseFast |
| Calling the next compiled block from compiled code (`call_indirect`) | almost no gain: each hop still writes back and reloads registers |
| Re-entering the next compiled block straight from `run` | no gain on top of regions |
| Region "light entry" (load only the entered member's registers) | slower everywhere (ash 2.55 to 3.51 s) |
| Self-loops as region members (their home) | much slower (1150 vs 1880 MIPS) |
| Caching modules by content | only 4% of modules repeat |
| Growing regions with a fixed threshold (64-1024 exits per target) | some loops 30% faster, ash 4-9% slower, `md5sum` x 8 +40% (each grow recompiles the region) |
| Cutting a grown region to fit the buffer | dropped members ran interpreted again: ash compiled 50% instead of 88% |
| Growing only regions of up to 8 members, or only towards a target with a quarter of the exits | no better |
| Cross-page members only from the breadth-first search, no growth | `yes` 5.90 vs 5.49 s |
| Compiling modules off the kernel's thread | at most 2.4% (shell) / 4.5% (npx) even if free (Host contract) |
| A fixed JIT threshold of 2^19 | npx at parity with `--no-jit`, but a memory loop -18%, `md5sum` x 8 +60% |
| Per-site data-TLB page cache in self-loop modules | slower: TLB loads are L1 hits, extra loop-carried locals cost more |
| 32-member regions (2026-11-15, with a 32 KiB emit buffer) | fewer entries and exits, but apk 3.05 vs 2.88 s: bigger modules cost more per entry and recompile |
| Grow threshold 1024 per KiB (2026-11-15) | a quarter to a third more compiles, time within noise |
| Four AES T-tables instead of one plus `i32.rotl` | aes-256-cbc +3.6%, below the 4% bar for 6 KiB more `AesTab` |
| SMP: taking a pending interrupt right after the compile, before the block runs (2026-11-17) | the JIT then takes an interrupt earlier than the interpreter does, so the two diverge; kwemu looks before the compile instead |
| SMP: making the host's first call of a new module trap instead of the `cpu == 0` test | a wasm trap costs 33-43 µs in a CPU's thread, against one compare per entry |
| SMP: compiling asynchronously (`WebAssembly.compile`, a helper worker) | a finished Module reaches a CPU's thread only through its event loop, at the 20 ms yields; V8's first-call compile stays on the CPU anyway |
| SMP: returning to the kernel between `new Module`, `new Instance` and the first call | the first-call compile alone is most of it and cannot be split |
| Data TLBs of 4096 entries each (2026-11-20, A64, the profile disk of a64/performance.md, 6 boots) | `claude --help` first runs 0.0%, later -2.5%, npm -0.5% and +2.9%, bun cpu.js -0.8% and -1.0%: noise, for 4x the TLB memory (with `markCode` scanning the write TLB; see the next row) |
| Data TLBs of 4096 or 16384 entries each while `markCode` scans the write TLB at a page's first marked chunk (2026-12-03 and 12-04, paired cycles) | 4096: dpkg -4.2 to -4.5%, python start -4.5%, perl-k3 -4.6%, but npm +4.1 to +4.3%, slower in every round, and the shell process loop +3.2%; 16384: dpkg up to -10%, npm +18%. The scan recurs after every nursery reset (Numbers, The data TLB); with the reverse map and the fill log the larger TLB is in the tree. Conflicts between two hot pages get rarer but stay (perl-k1 up to 6462 M cycles against a reference maximum of 4746 M at 4096) |
| A second (victim) way per data-TLB set, checked in compiled code (2026-12-03) | hand-backs on the Perl kernels fall from 100K-2M to about 2K, but compiled code is 7-15% slower in cycles on runs without any conflict (4 Perl kernels, 4 boots: sum +9.9%, lower in 0 of 4): the code added at every memory access. Not the module size, a phi on the hot path or the struct layout (each removed, still slow); with only the host side built it is not slower. The check out of line through the function table: +23.5%, 12% more instructions |
| A re-decoded region member takes back its identical tenured copy, O(1) (2026-12-03, 8 boots) | stale checked entries -30 to -60% on app rows, but the shell process loop +2.3% in 8 of 8 rounds (untraced), sum +0.4%; a member evicted again at once still ping-pongs (three hot blocks in one set). With the 4096-entry TLB: dpkg -5.0% (8 of 8), python start -5.4%, the shell loop +4.0%, npm +3.3% |
| 32-member regions with a 60 KiB emit buffer (2026-12-02, with chaining; 5 rounds Perl, 3 rounds apps, paired cycles) | transfers -4 to -23%, compiled bytes 1.3-3.5x: Perl sum +2.0%, apps +4.0% (python, the C build, dpkg, bun and node +4 to +14%, lower in 0 of 3). With growth at 4096 exits per KiB: transfers -25 to -47%, compiles doubled, Liftoff execution 4.6x, V8 background cycles 2.5-4x: +8.6% on both. With no growth: Perl +5.1% (perl-k1 transfers +40%: cross-page calls and returns only growth merges); no growth at 16 members: +0.4%. Fewer transfers bought with more compiled code lose (Numbers, Compiled volume) |
| The data-TLB lookup, or the first-entry check of a member, as a wasm function of the module (2026-12-03) | the lookup: perl-k1 1303 against 983 ms (one boot; V8 does not inline it into a function past its inlining budget). The entry check: 29 bytes per member less, but about 1.3% of main-thread time, the helper running mostly in Liftoff |
| The indirect-jump lookup moved to the top of the region's dispatch loop (2026-12-03) | cycles +3.0%, instructions +3.2%, lower in 0 of 5 rounds |
| A chained exit whose lookup miss calls the kernel instead of carrying the inline lookup, with a transfer cache in front (2026-12-03) | chain bytes per module -30%, instructions down, but app cycles up on the rows with 8-12% misses: python compile +4.2%, python start +2.7%, app sum +1.5% (lower in 0 of 5) |
| The entered member's position passed in `jl` instead of read through `cpu.jit.cur`; a branchier block-table lookup in the chained exit (2026-12-03, Perl, 5 rounds) | Perl sum +2.7% and +4.2% (perl-k6 +13%) |
| Registers as wasm parameters: a module exports a second function that takes the X registers, NZCV and pc as parameters, entered from a small loader function and tail-called across modules; registers stored only on return to `run`, hand-backs and faults (2026-12-03, 16 rows, 8 paired rounds, cycles) | with 16 registers passed: +4.3% (guest ASLR off) and +3.9% (on), higher in 8 of 8 rounds; with all 32 worse. Instructions +1.7%, icache misses +6.8%: every entry from `run` (4-12 per 1000 instructions on app rows) and every hand-back now moves the whole set, and each module carries a bigger prologue and epilogue |
| The same plus per-target links: static exits tail-call a slot of a funcref table (a miss stub until the host links it), the callee checks pc and validity; with one inline call per exit site, a leaner entry, and links for indirect branches (2026-12-03, same) | +14.8% / +10.6% (indirect branches too: +16.9%), higher in 8 of 8. Instructions only +3.2%; the rest is front end: icache misses +24%, 21.5% more bytes per member, on perl-k4 branch mispredicts +45% and iTLB walks +133% (many distinct indirect-call sites instead of one). Link misses 2.3-3.6 per 1000 instructions on app rows. A table holding funcrefs keeps freed modules alive until the host clears the slot (bun's first run +87% before that) |
| Register traffic by path: each member loads at first use, exits store only what the path wrote (2026-12-04, census only, nothing built) | the perfect bound is 1.8-6.7% of host instructions on the Perl kernels, because 42-88% of Perl runs hop to further members and a block touches about 10 slots; a cheap form (the entered member's set, then the union at the first hop) is 0.4-3.8% before its own 1-2%, so perl-k1, k2, k5 and k6 would not gain. An exact form needs fixed register states per member with fix-up code on every edge, or a store chain per exit site: more code per member (Numbers, Register traffic by path) |
| Indirect jumps inside a region through a pc hash into a `br_table` with a pc check, RET first against the return site of a call the region contains (2026-12-04, 10 paired rounds) | perl-k1, k2 and k4 -2 to -4%, every Perl row 1.4-2.3% fewer instructions, but python compile +2.9% (lower in 1 of 10) and python start +2.6% (2 of 10) at equal instructions (the host's jump table predicting worse than the compare chain is the suspect, unverified). Only a filter in front of the chain: no slower row, sum -0.2%. Most indirect hops leave the region anyway (hits 6-62%) |
| Regions formed from recorded edges: `run` records the block that follows each interpreted pass while a block counts towards the threshold, the region search follows those edges and takes already-compiled blocks as guests (2026-12-04, 16 rows, 6 paired rounds each, cycles) | transfers -27 to -32%, same-pc recompiles of later Perl runs from 47-165 to 0-17, host instructions -2.2%, but cycles +3.3% (guest ASLR off) and +4.2% (on), higher in 6 of 6, 10 of 16 rows slower in both (start-up, python, node and build rows +2 to +7%; perl-k4 +13% with ASLR on), module bytes +10 to +80%, V8 background cycles +38 to +46%. Recorded edges without guests: region shapes barely change, +0.7%, instructions +1.3% for the recording |
| 32 and 64 members again (2026-12-04, 4 rows, 3 rounds, with and without growth) | cycles +10.3% and +17.5%, instructions +8.1% and +13.6%, background cycles +221% and +374%; transfers -25% on perl-k4 but only -5 to -12% elsewhere, and at 64 members python compile and bun thrash the tenured ring (3000 or more ring frees per run). No growth at 16 members: +0.2% (instructions +1.3%, background -3.9%) |
| Module format v2 switched on (`KW_JIT_V2=1`; 2026-12-04, perl-k2 and perl-k4, 3 paired rounds) | cycles +20.4% and +34.4% (lower in 0 of 3), instructions +8.4% and +10.6%, L1 instruction-cache stalls +92% and +85%, iTLB and tag stalls +109% and +63%; chained transfers do not fall (25.7 to 26.0 and 36.9 to 42.0 per 1000 guest instructions) and 7.5 and 14.4 transfers between clusters come on top, each storing and reloading the registers (an estimated 170-230 host instructions more than the hop it replaces): every cluster function carries a full prologue and epilogue |
| Guest BL/RET as wasm `call`/`return` (2026-12-03, synthetic only) | saves about 41 cycles on a matched return, costs about 200 on an unmatched one at depth 8 (2200 at depth 64) |
| No halving of the surviving way's progress in `jc.victim` (2026-11-20, same) | 4-23% slower: `claude --help` +4.2% / +8.2% (first / later runs), npm +5.9% / +23.2%, bun cpu.js +6.1% / +8.4%; compiles per later claude run 453 to 855 |

| Self-loop module dissolving into the region it returns to (2026-12-09) | implemented (its home marked `page_self`, `noteDissolve` re-homes the loop's block into the target region at the grow threshold), and `zig build test` passes, but the interleaved 9-round A/B (9 reps each, one core) is sha -8.2% (9 of 9 rounds negative, ranges separated), sieve+fib +1.6%, mem +1.1% (unchanged code: the noise floor), the rest within noise. Entries into compiled code fall as the transfers become member hops, but a self-loop's own small loop is cheaper per pass and per entry than a member of a ~10 KiB region. Not merged |

| Shared NZCV sync stubs at exits (2026-12-09) | the mechanism works (a stub per lazy state, 8 fixed blocks; `zig build test` passes) and module bytes fall a lot (sieve+fib -26%, sha -11%, fp -7%), but sha regresses 2-4% consistently: 23 of 28 sha rounds negative over four A/B runs, both orders, three variants (all exits, hand-backs only, 2 stubs), everything else within the host's noise and nothing improving. Fewer module bytes do not buy cycles here |

## Next steps

Shared-core levers (A64's ranked list: a64/performance.md, Next levers).
The evidence is in Numbers (2026-12-02 to 12-04, one x64 host, V8).

1. **Fewer host instructions on the hot path, with no code added**
   (Numbers, Front-end bound). The host is front-end bound on this
   code, a transfer is about 190 host instructions, and nothing that
   bought fewer transfers with more code has paid. In progress,
   unmeasured:
   - forward member-to-member edges as structured `br` instead of the
     `loop` + `br_table` hop (54-79 hops per 1000 guest instructions on
     Perl; 0.4 against 0.8 ns in the synthetic model on an M4). First a
     census of the hops that are static, single-target and forward in
     member order: not worth building if under a third are;
   - a shorter path through the one shared chained exit when the target
     is compiled and unchanged since the last transfer from that exit:
     an estimated 130 of the 190 instructions are protocol (validation,
     growth counting, budget and bookkeeping, the `cur` stores, the
     callee's dispatch), not register traffic. One exit per module
     stays; one inline indirect call per exit site cost more front end
     than it saved.

   After those, and only if at least half of the chained transfers go
   to a target that is static and already compiled when the source
   region is compiled: regions formed once without growth re-emission,
   whose static exits to a region in the same module are a direct
   `return_call` carrying only live registers. Module format v2 as it
   stands is not that (Rejected designs). Also open: growth that does
   not free and recompile the region (most later-run recompiles with
   guest ASLR off), code that survives a move to another address (most
   of them with ASLR on), and branch hints from the emitter (fewer
   bytes, cycles not decided).

   Known constraints: one wasm function per member with registers
   through memory cost the hop-heavy harness guests 23-30%;
   `call_indirect` to the next block gained nothing while each hop wrote
   back and reloaded registers; a self-loop as a region member was much
   slower, which is what keeps compare trees and string loops split;
   register traffic by path is bounded at 1.8-6.7% of instructions and
   the lookup's instructions are free.
2. **Module code placement in V8 on Apple silicon** (Numbers, Engines
   and hosts): a possible 2.5x per transfer there if TurboFan code can
   be moved off the page boundary; needs a device timing of real
   modules first.
3. **A transfer cache** in the chained exit (measured, not in the tree):
   1024 direct-mapped entries keyed by target pc, each with its own
   epoch (an entry is valid while the CPU's generation has not moved
   since its fill; every event that can change what it names skips a
   generation), a miss falling back to the inline lookup. It hits on
   86-100% of chained transfers. Pooled over 10-18 rounds, cycles: the
   Perl kernels -2.4% to -5.5% (k4 0.0%), dpkg -5.9%, node -3.9%, python
   start -2.6%, bun -2.1%, but the three rows with few transfers lean
   slower at equal instructions (the shell loop +2.2%, claude +1.3%, npm
   +0.7%), inside what a build shows against itself; unexplained (not
   the nursery it takes room from). A cache per exit site hits 69-100%,
   one per module 24-62%; one global epoch would flush too often on npm
   (10 invalidating events per 1000 transfers). One run of it under Node
   took 3x as long in every Perl kernel, once, unexplained.
4. **The two variance mechanisms** (Numbers, Variance between runs) are
   a steady cost on node and bun (stale checked entries an estimated
   7-8% of cycles) and were on dpkg at 1024 data-TLB entries (hand-backs
   an estimated 14%; not measured again). Open: a block-table
   replacement rule that does not push out a region member, or does not
   make the returning block count down from the start.
5. **Growth without recompiling the region** is bounded by the cycles
   grows spend recompiling (Numbers, Compiled volume) minus the
   transfers that not growing leaves; a higher grow threshold on top of
   the transfer cache gained nothing.

Not worth building on their bounds: self-loop modules linking to their
neighbours (at most 2% on the Perl kernels; 25% of `perl-start`'s
transfers, which are 3% of its cycles). Fewer bytes per member do not
let regions grow usefully; they cut background compile time (Numbers,
Module bytes). A smaller register prologue is bounded too (Numbers,
Register traffic by path); a cheaper `enter` from `run` remains.
