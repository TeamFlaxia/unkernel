// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 SaibaWaipu <SaibaWaipu@users.noreply.github.com>
//! Standalone tests for the E0-a EL1 slice (a64/state.zig El1State,
//! a64/branch.zig: EL1 MRS/MSR, SVC EL0->EL1 entry, ERET).
//! Run: zig build test.
//!
//! Setup mirrors src/a64/tier_tests.zig (Machine from a64/machine.zig).
//! The SVC/ERET roundtrip runs through both the reference loop
//! (Machine.runRef) and the decoded-op tier (Machine.run, kw_run): the
//! tier case exercises the block-terminator redirect in branch.zig.

const std = @import("std");
const t = std.testing;
const mach = @import("a64/machine.zig");
const Machine = mach.Machine;

const svc: u32 = mach.svc0;
const eret: u32 = 0xd69f_03e0;

const el0_va: u64 = 0x10000;
const handler_va: u64 = 0x20000; // VBAR_EL1
const stack_va: u64 = 0x30000;
const sp_el0_init: u64 = stack_va + 0x800;
const sp_el1_init: u64 = stack_va + 0x900;
const nzcv_init: u32 = 0x6000_0000; // Z | C

fn addi(rd: u32, rn: u32, imm: u32) u32 {
    return 0x9100_0000 | (imm << 10) | (rn << 5) | rd;
}

fn b(off_words: i32) u32 {
    return 0x1400_0000 | (@as(u32, @bitCast(off_words)) & 0x3ff_ffff);
}

/// MRS/MSR (register) word for (op0, op1, CRn, CRm, op2), Rt = rt.
fn sysregWord(load: bool, rt: u32, op0: u32, op1: u32, crn: u32, crm: u32, op2: u32) u32 {
    return 0xd500_0000 | (@as(u32, @intFromBool(load)) << 21) | (op0 << 19) | (op1 << 16) | (crn << 12) | (crm << 8) | (op2 << 5) | rt;
}
fn mrs(rt: u32, op0: u32, op1: u32, crn: u32, crm: u32, op2: u32) u32 {
    return sysregWord(true, rt, op0, op1, crn, crm, op2);
}
fn msr(rt: u32, op0: u32, op1: u32, crn: u32, crm: u32, op2: u32) u32 {
    return sysregWord(false, rt, op0, op1, crn, crm, op2);
}

/// VBAR_EL1 is S3_0_C12_C0_0.
fn msrVbar(rt: u32) u32 {
    return msr(rt, 3, 0, 12, 0, 0);
}
fn mrsVbar(rt: u32) u32 {
    return mrs(rt, 3, 0, 12, 0, 0);
}

/// MSR (immediate) DAIFSet (set = true, op2 = 6) / DAIFClr (op2 = 7).
fn daifImm(set: bool, imm4: u32) u32 {
    return 0xd500_0000 | (3 << 16) | (4 << 12) | (imm4 << 8) | ((if (set) @as(u32, 6) else 7) << 5) | 31;
}

fn expectEv(m: *Machine, want: u32, got: u32) !void {
    if (want != got) {
        std.debug.print("event {d}, want {d} (pc 0x{x})\n", .{ got, want, m.regs.pc });
        return error.TestUnexpectedResult;
    }
}

/// EL0 at el0_va: [svc #0] [add x0, x0, #1] [b .]; handler at VBAR_EL1:
/// [add x1, x1, #1] [eret]. EL1 mode on, DAIF preset to all-masked.
fn setupSvcEret(m: *Machine) void {
    m.mapData(stack_va, 1);
    m.code(el0_va, &.{ svc, addi(0, 0, 1), b(0) });
    m.code(handler_va, &.{ addi(1, 1, 1), eret });
    m.regs.pc = el0_va;
    m.regs.sp = sp_el0_init;
    m.regs.nzcv = nzcv_init;
    const e = &m.cpu.priv.a64.el1;
    e.el1_active = true;
    e.current_el = 0;
    e.vbar_el1 = handler_va;
    e.sp_el1 = sp_el1_init;
    e.daif = 0b1111;
}

fn checkSvcEret(m: *Machine) !void {
    const e = &m.cpu.priv.a64.el1;
    try t.expectEqual(@as(u64, 1), m.regs.x[0]); // returned to svc_pc + 4, then +1
    try t.expectEqual(@as(u64, 1), m.regs.x[1]); // handler ran
    try t.expectEqual(@as(u32, 0), e.current_el); // back at EL0
    try t.expectEqual(nzcv_init, m.regs.nzcv); // preserved across entry/ERET
    try t.expectEqual(el0_va + 4, e.elr_el1);
    // SPSR_EL1 snapshot: NZCV | DAIF<<6 | SPSel(1<<4) | source EL(0<<2).
    try t.expectEqual(@as(u64, nzcv_init), e.spsr_el1 & 0xf000_0000);
    try t.expectEqual(@as(u64, 0b1111), (e.spsr_el1 >> 6) & 0xf);
    try t.expectEqual(@as(u64, 1), (e.spsr_el1 >> 4) & 1);
    try t.expectEqual(@as(u64, 0), (e.spsr_el1 >> 2) & 3);
    try t.expectEqual(@as(u32, 0b1111), e.daif);
    // SP banked on entry and restored on ERET.
    try t.expectEqual(sp_el0_init, e.sp_el0);
    try t.expectEqual(sp_el1_init, e.sp_el1);
    try t.expectEqual(sp_el0_init, m.regs.sp);
}

test "el1: SVC from EL0 enters the VBAR handler and ERET returns (reference loop)" {
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    setupSvcEret(&m);
    try expectEv(&m, mach.EV_BUDGET, m.runRef(100));
    try checkSvcEret(&m);
}

test "el1: SVC from EL0 enters the VBAR handler and ERET returns (decoded-op tier)" {
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    setupSvcEret(&m);
    try expectEv(&m, mach.EV_BUDGET, m.run(100));
    try checkSvcEret(&m);
}

test "el1: with EL1 mode off, SVC still exits to the host and ERET is ILLEGAL" {
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    m.code(el0_va, &.{ addi(0, 0, 1), svc });
    // el1_active is false after cpuInit: unchanged legacy behaviour.
    try expectEv(&m, mach.EV_SYSCALL, m.runRef(100));
    try t.expectEqual(@as(u64, 1), m.regs.x[0]);
    try t.expectEqual(el0_va + 8, m.regs.pc);

    var m2 = try Machine.init(t.allocator);
    defer m2.deinit();
    m2.code(el0_va, &.{ addi(0, 0, 1), svc });
    try expectEv(&m2, mach.EV_SYSCALL, m2.run(100));
    try t.expectEqual(@as(u64, 1), m2.regs.x[0]);

    var m3 = try Machine.init(t.allocator);
    defer m3.deinit();
    m3.code(el0_va, &.{eret});
    try expectEv(&m3, mach.EV_ILLEGAL, m3.runRef(100));
    try t.expectEqual(el0_va, m3.regs.pc);
}

test "el1: MSR/MRS VBAR_EL1 roundtrip only in EL1 mode" {
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    m.cpu.priv.a64.el1.el1_active = true;
    m.code(el0_va, &.{ msrVbar(0), mrsVbar(1), b(0) });
    m.regs.x[0] = handler_va;
    try expectEv(&m, mach.EV_BUDGET, m.runRef(100));
    try t.expectEqual(handler_va, m.cpu.priv.a64.el1.vbar_el1);
    try t.expectEqual(handler_va, m.regs.x[1]);

    // Same tier path (a generic op, no block ending).
    var m2 = try Machine.init(t.allocator);
    defer m2.deinit();
    m2.cpu.priv.a64.el1.el1_active = true;
    m2.code(el0_va, &.{ msrVbar(0), mrsVbar(1), b(0) });
    m2.regs.x[0] = handler_va;
    try expectEv(&m2, mach.EV_BUDGET, m2.run(100));
    try t.expectEqual(handler_va, m2.regs.x[1]);

    var m3 = try Machine.init(t.allocator);
    defer m3.deinit();
    m3.code(el0_va, &.{ msrVbar(0), b(0) }); // EL1 mode off: ILLEGAL, as before
    m3.regs.x[0] = handler_va;
    try expectEv(&m3, mach.EV_ILLEGAL, m3.runRef(100));
    try t.expectEqual(el0_va, m3.regs.pc);
    try t.expectEqual(@as(u64, 0), m3.cpu.priv.a64.el1.vbar_el1);
}

test "el1: MSR DAIFSet/DAIFClr immediate updates stored DAIF only in EL1 mode" {
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    m.cpu.priv.a64.el1.el1_active = true;
    m.cpu.priv.a64.el1.daif = 0b1111;
    m.code(el0_va, &.{ daifImm(false, 0b0010), daifImm(true, 0b0010), b(0) });
    try expectEv(&m, mach.EV_BUDGET, m.runRef(100));
    try t.expectEqual(@as(u32, 0b1111), m.cpu.priv.a64.el1.daif);

    var m2 = try Machine.init(t.allocator);
    defer m2.deinit();
    m2.code(el0_va, &.{daifImm(true, 0b0010)});
    try expectEv(&m2, mach.EV_ILLEGAL, m2.runRef(100));
}
