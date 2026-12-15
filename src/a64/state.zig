// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
//! A64 architectural state: the register file (`struct kw_regs` of
//! include/kw_emu.h, checked in run.zig) and the A64 part of the private
//! area of struct kw_cpu (`Priv`, a field of kwemu.Priv).

const std = @import("std");

comptime {
    // Lane helpers bitcast u128 <-> [N]T: only right on a little-endian host
    // (x86-64, aarch64 and wasm all are).
    std.debug.assert(@import("builtin").cpu.arch.endian() == .little);
}

/// Guest registers; identical layout to `struct kw_regs`.
pub const Regs = extern struct {
    /// x0..x30. Register number 31 is SP or XZR, depending on the operand
    /// (common.zig: `xr`/`setX` for XZR forms, `xsp`/`setXsp` for SP forms).
    x: [31]u64 = @splat(0),
    sp: u64 = 0,
    pc: u64 = 0,
    /// N, Z, C, V in bits 31..28 (common.N/Z/C/V); the other bits stay 0.
    nzcv: u32 = 0,
    fpcr: u32 = 0,
    fpsr: u32 = 0,
    _pad: u32 = 0,
    tpidr_el0: u64 = 0,
    /// V0..V31. Never shift a u128 by a variable amount or multiply one:
    /// on wasm that becomes a compiler-rt call (__ashlti3, __multi3) that
    /// the kernel does not link. Use common.lanes/fromLanes instead.
    v: [32]u128 align(16) = @splat(0),
};

/// The A64 part of kwemu's private area in struct kw_cpu. Everything here
/// is emulator-private (not ABI); the exclusive monitor's address is
/// `core.Hart.resv` (cleared by kw_clear_reservation and kw_set_pgd), its
/// first value `Hart.resv_val`.
pub const Priv = extern struct {
    /// Enabled optional features (common.Feature bits, a subset of
    /// common.implemented); kw_set_isa.
    isa: u64 = 0,
    /// Bytes the open exclusive access covers (LDXR: 1..8, LDXP: 8 or 16);
    /// meaningful only while Hart.resv is set.
    excl_size: u32 = 0,
    /// Set by the tier's load slow path on a fault (opexec.zig, `ld`).
    fault: u32 = 0,
    /// Second value of an LDXP (the word at resv + excl_size / 2).
    excl_val2: u64 = 0,
    /// The cross-CPU code epoch this CPU has caught up with (tier.zig, code
    /// coherence).
    seen_epoch: u64 = 0,
    /// Address of the global code epoch for compiled code, which addresses
    /// memory only cpu-relative (jit/emit.zig `poll`). Set by kw_cpu_init
    /// and kw_host_reset (tier.epochInit).
    epoch_ptr: u64 = 0,
    /// How the last kw_run that ended for an interrupt or the budget saw
    /// it (tier.StopTier), and the start pc of the block that ran just
    /// before (of a compiled region, the member it left from, which the
    /// region names at its exit: jc.lastBlock; 0: none or unknown).
    /// Written only on those returns; the kernel's profiler reads them
    /// through kw_debug_last_stop.
    stop_tier: u32 = 0,
    _stop_pad: u32 = 0,
    stop_block: u64 = 0,
    /// EL1 state (E0-a first slice; see El1State). Written only while
    /// `el1.el1_active`; the host (tests, later the frontend) turns EL1 on
    /// by setting `cpu.priv.a64.el1.el1_active = true` (the fields are pub).
    el1: El1State = .{},
};

/// EL1 architectural state, emulator-private (not part of struct kw_regs,
/// whose 800-byte layout is ABI-locked in run.zig). E0-a scope: plain
/// storage for the EL1 system registers MRS/MSR can reach, the exception
/// link/pstate pair (ELR_EL1/SPSR_EL1), the banked stack pointers and
/// DAIF. SCTLR_EL1/TTBR0_EL1/TTBR1_EL1/TCR_EL1/MAIR_EL1 are stored only:
/// translation still uses the Sv48 walker and `Cpu.pgd`, so writing them
/// has no effect on how addresses translate yet (later E0 slices).
///
/// SP model (simplification): `Regs.sp` always holds the current EL's
/// stack pointer. Exception entry EL0->EL1 copies it to `sp_el0` and
/// loads `sp_el1`; ERET copies the live SP back to `sp_el1` and restores
/// `sp_el0` when returning to EL0 (or when SPSR_EL1.SPSel = 0 selects
/// SP_EL0). `daif` holds DAIF bits (SPSR_EL1[9:6]) as a 4-bit value;
/// 0 after kw_cpu_init until MSR DAIFSet/Clr or an SPSR_EL1 write sets it.
pub const El1State = extern struct {
    elr_el1: u64 = 0,
    spsr_el1: u64 = 0,
    sp_el1: u64 = 0,
    sp_el0: u64 = 0,
    vbar_el1: u64 = 0,
    sctlr_el1: u64 = 0,
    ttbr0_el1: u64 = 0,
    ttbr1_el1: u64 = 0,
    tcr_el1: u64 = 0,
    mair_el1: u64 = 0,
    daif: u32 = 0,
    current_el: u32 = 0,
    el1_active: bool = false,
};
