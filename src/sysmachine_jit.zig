// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 SaibaWaipu <SaibaWaipu@users.noreply.github.com>
// x86-64 native JIT tier for the system-mode driver (sysmachine.zig).
// Instead of only using the decoded-op interpreter tier, hot guest blocks
// are compiled to x86-64 machine code and executed directly.
//
// Differences from a64/jitx86/emit.zig (which is a standalone flat-PA MVP):
//   * guest memory accesses go through the driver-maintained data TLBs
//     (cpu.priv.tlb_r / tlb_w) with the same tag check as readFast/writeFast;
//     a miss exits with a hand-back code and the driver runs the interpreter
//     from that op (which faults/fills the TLB precisely),
//   * the fast emitter supports the integer instruction mix the bench init
//     actually executes (extr/ror, logic_ror, bitfields, madd/maddl, all
//     integer ld/st forms) in addition to the emit.zig MVP set,
//   * blocks are keyed by guest pc and validated against the kwemu block
//     cache's exec generation plus a content fingerprint, so compiled code
//     survives TLB flushes (generation changes) without recompiling unless
//     the guest code itself changed.
//
// Exit code protocol returned by compiled functions (eax):
//   0,1,2  block completed normally; slot 32 (regs.pc) holds the next pc.
//          (0 fallthrough/not-taken terminator, 1 direct branch/side
//          terminator, 2 indirect)
//   0x80+k  early side exit taken at op k: only k+1 instructions retired;
//           slot 32 holds the target pc.
//   0x100+k hand-back before op k (data-TLB miss): slot 32 = pc of op k,
//           ops 0..k-1 retired; driver finishes the block from op k.
// Compiled function ABI: `u32 fn(regs: [*]u64, tlb_r: [*]const u8,
// tlb_w: [*]const u8)` (SysV: rdi=regs, rsi=tlb_r, rdx=tlb_w).  Only
// caller-saved scratch registers rax/rcx/r8/r9/r10/r11 are touched; rdi, rsi
// and rdx are preserved.

const std = @import("std");
const builtin = @import("builtin");
const kwemu = @import("emu/kwemu.zig");
const core = @import("cpu/core.zig");
const c = @import("a64/common.zig");
const ops = @import("a64/ops.zig");
const opexec = @import("a64/opexec.zig");
const decode = @import("a64/decode.zig");
const branch = @import("a64/branch.zig");
const tier = @import("a64/tier.zig");
const run_mod = @import("a64/run.zig");
const state = @import("a64/state.zig");
const Op = ops.Op;
const H = ops.H;
const Cpu = kwemu.Cpu;
const Block = kwemu.Block;
const Regs = state.Regs;

pub var last_error_op: ?H = null;
pub var last_error_aux: u32 = 0;

pub const exit_side_base: u32 = 0x80;
pub const exit_handback_base: u32 = 0x100;
const dtlb_mask: u32 = kwemu.dtlb_n - 1;
const max_block = tier.max_block;

// ---------------------------------------------------------------------------
// x86-64 emitter
// ---------------------------------------------------------------------------

const RAX: u8 = 0;
const RCX: u8 = 1;
const RDX: u8 = 2;
const RBX: u8 = 3;
const RSP: u8 = 4;
const RBP: u8 = 5;
const RSI: u8 = 6;
const RDI: u8 = 7;
const R8: u8 = 8;
const R9: u8 = 9;
const R10: u8 = 10;
const R11: u8 = 11;
const R12: u8 = 12;
const R13: u8 = 13;
const R14: u8 = 14;
const R15: u8 = 15;

const EmitError = error{ UnsupportedOp, BufferTooSmall };
const have_bmi2 = builtin.cpu.arch == .x86_64 and std.Target.x86.featureSetHas(builtin.cpu.features, .bmi2);
const have_fsgsbase = builtin.cpu.arch == .x86_64 and std.Target.x86.featureSetHas(builtin.cpu.features, .fsgsbase);

/// Shared runtime state between the block driver and chained compiled code.
/// Compiled code addresses this through absolute addresses emitted at compile
/// time (single-threaded, one active machine per process).
const Runtime = struct {
    left: u64 = 0,
    last_pc: u64 = 0,
    chain_left: u32 = 0,
    epoch: u32 = 0,
    _pad: u32 = 0,
    tlb_r: u64 = 0,
    tlb_w: u64 = 0,
    el1_ptr: u64 = 0,
    tpidr_el1_ptr: u64 = 0,
    tpidrro_ptr: u64 = 0,
    cpacr_ptr: u64 = 0,
    cpu_ptr: u64 = 0,
    slice_start: u64 = 0,
    helper_event: u32 = 0,
    saved_rsp: u64 = 0,
    saved_fsbase: u64 = 0,
    saved_gsbase: u64 = 0,
    sets_ptr: u64 = 0,
    active_entry: u64 = 0,
};
pub var runtime: Runtime = .{};

fn helperGeneric(cpu: *Cpu, x: [*]u64, word: u32, pc: u64) callconv(.c) u32 {
    const opbytes = [2]u64{ @as(u64, @intFromEnum(H.generic)) | (@as(u64, word) << 32), pc };
    const op: [*]const Op = @ptrCast(&opbytes);
    const nxt = opexec.doOp(.generic, opbytes[0], op, x, cpu, pc +% 4);
    const regs: *Regs = @ptrCast(@alignCast(x));
    switch (nxt) {
        .cont => return 0,
        .counter => {
            const now = cpu.icount +% (runtime.slice_start -% runtime.left);
            const s: c.St = .{ .r = regs, .h = &cpu.priv.hart, .m = cpu };
            branch.finishCounter(s, now);
            return 0;
        },
        .trap => {
            runtime.helper_event = tier.trapEvent(cpu, regs);
            return 1;
        },
        .fault => {
            cpu.priv.smc = 0;
            runtime.helper_event = event(cpu, .fault, cpu.priv.fault_access, cpu.priv.fault_addr, 0);
            return 1;
        },
        .stop, .done, .side => {
            cpu.priv.smc = 0;
            if (nxt == .stop) regs.pc = pc +% 4;
            return 2;
        },
    }
}

const SpecGroup = struct { pin_index: u8, base_slot: u8 = 0, min_off: i32, limit: u32 };
const ConstSnap = struct { mask: u32 = 0, vals: [32]u64 = undefined };
const Patch = struct { rel_pos: usize, imm: u64, code: u32, entry: u64 = 0, refund: i64 = 0, const_snap: u16 = 0xffff, no_spill: bool = false, flush_native: bool = false, saved_flags_rax: bool = false, xmm_flags: bool = false };

const Emitter = struct {
    buf: []u8,
    pos: usize = 0,
    npatch: usize = 0,
    patches: [1024]Patch = undefined,
    op_pc: u64 = 0,
    op_index: usize = 0,
    start_pc: u64 = 0,
    end_pc: u64 = 0,
    chain: bool = false,
    jit: ?*Jit = null,
    rt_addr: u64 = 0,
    rip_rt: bool = false,
    entry_off: usize = 0,
    code32: u32 = 0,
    ninsn: u16 = 0,
    const_valid: u32 = 0,
    const_val: [32]u64 = undefined,
    snaps: [96]ConstSnap = undefined,
    nsnap: usize = 0,
    pin_slots: [15]u8 = [_]u8{0} ** 15,
    pin_written: [15]bool = [_]bool{false} ** 15,
    pin_count: u8 = 0,
    host_ptr_mode: bool = false,
    seg_bases: bool = false,
    no_chain_exit: bool = false,
    head_slots: [15]u8 = [_]u8{255} ** 15,
    abs_slots: bool = false,
    rcx_pinned: bool = false,
    slot_addr: u64 = 0,
    pin_has_rsp: bool = false,
    head_wo_mask: u32 = 0,
    loop_region: bool = false,
    loop_body_pos: usize = 0,
    loop_head_pos: usize = 0,
    region_first_ninsn: u16 = 0,
    use_cache: bool = false,
    hoist_tlb: bool = false,
    has_mem: bool = false,
    op_keep_const: bool = false,
    spec_mode: bool = false,
    spec_groups: [8]SpecGroup = undefined,
    spec_ngroups: u8 = 0,
    hi_zero: u32 = 0,
    fl_native: bool = false,
    mem_suspend_flags: bool = false,
    loop_flags_dead: bool = false,
    ops_slice: []const Op = &.{},
    cur_k: usize = 0,

    fn byte(e: *Emitter, v: u8) EmitError!void {
        if (e.pos >= e.buf.len) return error.BufferTooSmall;
        e.buf[e.pos] = v;
        e.pos += 1;
    }
    fn bytes(e: *Emitter, v: []const u8) EmitError!void {
        if (e.pos + v.len > e.buf.len) return error.BufferTooSmall;
        @memcpy(e.buf[e.pos..][0..v.len], v);
        e.pos += v.len;
    }
    fn u32v(e: *Emitter, v: u32) EmitError!void {
        try e.bytes(std.mem.asBytes(&v));
    }
    fn u64v(e: *Emitter, v: u64) EmitError!void {
        try e.bytes(std.mem.asBytes(&v));
    }
    fn rex(e: *Emitter, w: bool, r: u8, x: u8, b: u8) EmitError!void {
        if (!w and r < 8 and x < 8 and b < 8) return;
        const v: u8 = 0x40 | (@as(u8, @intFromBool(w)) << 3) | ((r >> 3) << 2) | ((x >> 3) << 1) | (b >> 3);
        try e.byte(v);
    }
    fn modrmRR(e: *Emitter, reg: u8, rm: u8) EmitError!void {
        try e.byte(0xc0 | ((reg & 7) << 3) | (rm & 7));
    }
    fn memModrm(e: *Emitter, reg: u8, base: u8, disp: i32) EmitError!void {
        try e.memModrmTail(reg, base, disp, 0);
    }
    fn memModrmTail(e: *Emitter, reg: u8, base: u8, disp: i32, tail: u8) EmitError!void {
        if (e.abs_slots and base == RDI) {
            const target: i64 = @as(i64, @bitCast(e.slot_addr)) + @as(i64, disp);
            const next_ip: i64 = @as(i64, @intCast(@intFromPtr(e.buf.ptr))) + @as(i64, @intCast(e.pos)) + 5 + @as(i64, tail);
            const rel: i64 = target - next_ip;
            if (rel < std.math.minInt(i32) or rel > std.math.maxInt(i32)) return error.BufferTooSmall;
            try e.byte(((reg & 7) << 3) | 5); // mod=00 rm=101 RIP+disp32
            try e.u32v(@bitCast(@as(i32, @intCast(rel))));
            return;
        }
        try e.memModrmPlain(reg, base, disp);
    }
    fn memModrmPlain(e: *Emitter, reg: u8, base: u8, disp: i32) EmitError!void {
        const bl = base & 7;
        const rl = reg & 7;
        if (bl == 4) return error.UnsupportedOp; // no SIB bases used
        if (disp == 0 and bl != 5) {
            try e.byte((rl << 3) | bl);
        } else if (disp >= -128 and disp <= 127) {
            try e.byte(0x40 | (rl << 3) | bl);
            try e.byte(@bitCast(@as(i8, @intCast(disp))));
        } else {
            try e.byte(0x80 | (rl << 3) | bl);
            try e.u32v(@bitCast(disp));
        }
    }
    fn movRR(e: *Emitter, dst: u8, src: u8, w64: bool) EmitError!void {
        try e.rex(w64, src, 0, dst);
        try e.byte(0x89);
        try e.modrmRR(src, dst);
    }
    fn movImm64(e: *Emitter, dst: u8, imm: u64) EmitError!void {
        try e.rex(true, 0, 0, dst);
        try e.byte(0xb8 + (dst & 7));
        try e.u64v(imm);
    }
    fn movImm32(e: *Emitter, dst: u8, imm: u32) EmitError!void {
        try e.rex(false, 0, 0, dst);
        try e.byte(0xb8 + (dst & 7));
        try e.u32v(imm);
    }
    fn aluRR(e: *Emitter, opcode: u8, dst: u8, src: u8, w64: bool) EmitError!void {
        try e.rex(w64, src, 0, dst);
        try e.byte(opcode);
        try e.modrmRR(src, dst);
    }
    fn aluRI(e: *Emitter, ext: u8, dst: u8, imm: i32, w64: bool) EmitError!void {
        try e.rex(w64, 0, 0, dst);
        try e.byte(0x81);
        try e.modrmRR(ext, dst);
        try e.u32v(@bitCast(imm));
    }
    fn aluRegMem(e: *Emitter, opcode: u8, dst: u8, base: u8, disp: i32, w64: bool) EmitError!void {
        try e.rex(w64, dst, 0, base);
        try e.byte(opcode);
        try e.memModrm(dst, base, disp);
    }
    fn rorxReg(e: *Emitter, dst: u8, src: u8, imm: u8, w64: bool) EmitError!void {
        const b1: u8 = 0x43 | (if (dst < 8) @as(u8, 0x80) else 0) | (if (src < 8) @as(u8, 0x20) else 0);
        try e.bytes(&.{ 0xc4, b1, if (w64) @as(u8, 0xfb) else 0x7b, 0xf0 });
        try e.modrmRR(dst, src);
        try e.byte(imm);
    }
    fn andnVex(e: *Emitter, dst: u8, src1: u8, src2: u8, w64: bool) EmitError!void {
        const b2: u8 = (if (dst < 8) @as(u8, 0x80) else 0) | 0x40 | (if (src2 < 8) @as(u8, 0x20) else 0) | 0x02;
        const vv: u8 = @truncate((~src1) & 0xf);
        try e.bytes(&.{ 0xc4, b2, (if (w64) @as(u8, 0x80) else 0) | (vv << 3), 0xf2 });
    }
    /// dst = ~src1 & src2 (BMI1 ANDN, register src2).
    fn andnRR(e: *Emitter, dst: u8, src1: u8, src2: u8, w64: bool) EmitError!void {
        try e.andnVex(dst, src1, src2, w64);
        try e.modrmRR(dst, src2);
    }
    /// dst = ~src1 & guest_slot (slot memory or pinned register).
    fn andnSlot(e: *Emitter, dst: u8, src1: u8, slot: u8, w64: bool) EmitError!void {
        if (e.pinReg(slot)) |ps| return e.andnRR(dst, src1, ps, w64);
        try e.andnVex(dst, src1, RDI, w64);
        try e.memModrmTail(dst, RDI, @as(i32, slot) * 8, 0);
    }
    fn savePinnedRcx(e: *Emitter) EmitError!void {
        if (!e.rcx_pinned) return;
        try e.byte(0x66);
        try e.rex(true, 15, 0, RCX);
        try e.bytes(&.{ 0x0f, 0x6e }); // movq xmm15, rcx
        try e.modrmRR(15, RCX);
    }
    fn restorePinnedRcx(e: *Emitter) EmitError!void {
        if (!e.rcx_pinned) return;
        try e.byte(0x66);
        try e.rex(true, 15, 0, RCX);
        try e.bytes(&.{ 0x0f, 0x7e }); // movq rcx, xmm15
        try e.modrmRR(15, RCX);
    }
    fn saveFlagsXmm15(e: *Emitter) EmitError!void {
        try e.byte(0x9f); // lahf
        try e.bytes(&.{ 0x0f, 0x90, 0xc0 }); // seto al
        try e.byte(0x66);
        try e.rex(true, 15, 0, RAX);
        try e.bytes(&.{ 0x0f, 0x6e }); // movq xmm15, rax
        try e.modrmRR(15, RAX);
    }
    fn restoreFlagsXmm15(e: *Emitter) EmitError!void {
        try e.byte(0x66);
        try e.rex(true, 15, 0, RAX);
        try e.bytes(&.{ 0x0f, 0x7e }); // movq rax, xmm15
        try e.modrmRR(15, RAX);
        try e.bytes(&.{ 0x04, 0x7f }); // add al, 0x7f -> OF
        try e.byte(0x9e); // sahf
    }
    fn mulxReg(e: *Emitter, dhi: u8, dlo: u8, src: u8, w64: bool) EmitError!void {
        const b1: u8 = (if (dhi < 8) @as(u8, 0x80) else 0) | 0x40 | (if (src < 8) @as(u8, 0x20) else 0) | 0x02;
        const vv: u8 = @truncate((~dlo) & 0xf);
        const b2: u8 = (if (w64) @as(u8, 0x80) else 0) | (vv << 3) | 0x03;
        try e.bytes(&.{ 0xc4, b1, b2, 0xf6 });
        try e.modrmRR(dhi, src);
    }
    fn mulxMem(e: *Emitter, dhi: u8, dlo: u8, base: u8, disp: i32, w64: bool) EmitError!void {
        const b1: u8 = (if (dhi < 8) @as(u8, 0x80) else 0) | 0x40 | (if (base < 8) @as(u8, 0x20) else 0) | 0x02;
        const vv: u8 = @truncate((~dlo) & 0xf);
        const b2: u8 = (if (w64) @as(u8, 0x80) else 0) | (vv << 3) | 0x03;
        try e.bytes(&.{ 0xc4, b1, b2, 0xf6 });
        try e.memModrmTail(dhi, base, disp, 0);
    }
    fn emitUmulhMulx(e: *Emitter, o: Op) EmitError!bool {
        if (e.constValid(o.a)) return false;
        const pa = e.pinReg(o.a);
        const b_const = e.constValid(o.b);
        const c_const = e.constValid(o.c);
        const pb: ?u8 = if (b_const or o.b == ops.zr) null else e.pinReg(o.b);
        const pc: ?u8 = if (c_const or o.c == ops.zr) null else e.pinReg(o.c);
        // Helper: emit the explicit (non-RDX) operand.
        const src = struct {
            fn regOrMem(em: *Emitter, dhi: u8, dlo: u8, slot: u8, pinned: ?u8, is_const: bool, scratch: u8) EmitError!bool {
                if (is_const) {
                    try em.loadSlot(scratch, slot, false);
                    try em.mulxReg(dhi, dlo, scratch, true);
                    return true;
                }
                if (slot == ops.zr) {
                    try em.movImm32(scratch, 0);
                    try em.mulxReg(dhi, dlo, scratch, true);
                    return true;
                }
                if (pinned) |pr| {
                    try em.mulxReg(dhi, dlo, pr, true);
                } else {
                    try em.mulxMem(dhi, dlo, RDI, @as(i32, slot) * 8, true);
                }
                return true;
            }
        };
        if (pa) |dst| {
            if (dst == RDX) {
                // Destination overwrites RDX; old pinned RDX value is the
                // destination slot itself (or RDX is free), so no save.
                if (pb != null and pb.? == RDX) {
                    if (c_const) {
                        try e.loadSlot(RAX, o.c, false);
                        try e.mulxReg(RDX, RCX, RAX, true);
                    } else if (pc) |p| {
                        try e.mulxReg(RDX, RCX, p, true);
                    } else {
                        try e.mulxMem(RDX, RCX, RDI, @as(i32, o.c) * 8, true);
                    }
                    return true;
                }
                if (pc != null and pc.? == RDX) {
                    if (b_const) {
                        try e.loadSlot(RAX, o.b, false);
                        try e.mulxReg(RDX, RCX, RAX, true);
                    } else if (pb) |p| {
                        try e.mulxReg(RDX, RCX, p, true);
                    } else {
                        try e.mulxMem(RDX, RCX, RDI, @as(i32, o.b) * 8, true);
                    }
                    return true;
                }
                try e.loadSlot(RDX, o.b, false);
                if (c_const) {
                    try e.loadSlot(RAX, o.c, false);
                    try e.mulxReg(RDX, RCX, RAX, true);
                } else if (pc) |p| {
                    try e.mulxReg(RDX, RCX, p, true);
                } else {
                    try e.mulxMem(RDX, RCX, RDI, @as(i32, o.c) * 8, true);
                }
                return true;
            }
            if (pb != null and pb.? == RDX) {
                // b is already in RDX; keep it intact.
                _ = try src.regOrMem(e, dst, RCX, o.c, pc, c_const, RAX);
                return true;
            }
            if (pc != null and pc.? == RDX) {
                _ = try src.regOrMem(e, dst, RCX, o.b, pb, b_const, RAX);
                return true;
            }
            // Neither operand is in RDX: save old RDX in RAX, compute, restore.
            if (c_const) return false;
            try e.movRR(RAX, RDX, true);
            try e.loadSlot(RDX, o.b, false);
            if (pc) |p| {
                try e.mulxReg(dst, RCX, p, true);
            } else {
                try e.mulxMem(dst, RCX, RDI, @as(i32, o.c) * 8, true);
            }
            try e.movRR(RDX, RAX, true);
            return true;
        }
        // Unpinned destination: high part into RCX then store.
        if (pb != null and pb.? == RDX) {
            if (c_const) return false;
            if (pc) |p| {
                try e.mulxReg(RCX, RAX, p, true);
            } else {
                try e.mulxMem(RCX, RAX, RDI, @as(i32, o.c) * 8, true);
            }
            try e.storeSlot(o.a, RCX);
            return true;
        }
        if (pc != null and pc.? == RDX) {
            if (b_const) return false;
            if (pb) |p| {
                try e.mulxReg(RCX, RAX, p, true);
            } else {
                try e.mulxMem(RCX, RAX, RDI, @as(i32, o.b) * 8, true);
            }
            try e.storeSlot(o.a, RCX);
            return true;
        }
        if (c_const) return false;
        try e.movRR(RAX, RDX, true);
        try e.loadSlot(RDX, o.b, false);
        if (pc) |p| {
            try e.mulxReg(RCX, RDX, p, true);
        } else {
            try e.mulxMem(RCX, RDX, RDI, @as(i32, o.c) * 8, true);
        }
        try e.storeSlot(o.a, RCX);
        try e.movRR(RDX, RAX, true);
        return true;
    }
    fn shiftImm(e: *Emitter, ext: u8, dst: u8, imm: u8, w64: bool) EmitError!void {
        try e.rex(w64, 0, 0, dst);
        try e.byte(0xc1);
        try e.modrmRR(ext, dst);
        try e.byte(imm);
    }
    fn shiftFlagless(e: *Emitter, ext: u8, dst: u8, src: u8, imm: u8, w64: bool) EmitError!void {
        if (imm == 0) {
            if (dst != src) try e.movRR(dst, src, w64);
            return;
        }
        if (e.rcx_pinned) try e.savePinnedRcx();
        try e.movImm32(RCX, imm);
        const pp: u8 = if (ext == 4) 1 else if (ext == 5) 3 else 2;
        const b1: u8 = (if (dst < 8) @as(u8, 0x80) else 0) | 0x40 | (if (src < 8) @as(u8, 0x20) else 0) | 0x02;
        const vv: u8 = @truncate((~RCX) & 0xf);
        const b2: u8 = (if (w64) @as(u8, 0x80) else 0) | (vv << 3) | pp;
        try e.bytes(&.{ 0xc4, b1, b2, 0xf7 });
        try e.modrmRR(dst, src);
        if (e.rcx_pinned) try e.restorePinnedRcx();
    }
    fn leaSumDispW(e: *Emitter, dst: u8, base: u8, index: u8, disp: i32, w64: bool) EmitError!void {
        try e.rex(w64, dst, index, base);
        try e.byte(0x8d);
        const bl = base & 7;
        const mod: u8 = if (disp == 0 and bl != 4 and bl != 5) 0 else if (disp >= -128 and disp <= 127) 1 else 2;
        try e.byte((mod << 6) | ((dst & 7) << 3) | 4);
        try e.byte(((index & 7) << 3) | bl);
        if (mod == 1) {
            try e.byte(@bitCast(@as(i8, @intCast(disp))));
        } else if (mod == 2) {
            try e.u32v(@bitCast(disp));
        }
    }
    fn shiftCL(e: *Emitter, ext: u8, dst: u8, w64: bool) EmitError!void {
        try e.rex(w64, 0, 0, dst);
        try e.byte(0xd3);
        try e.modrmRR(ext, dst);
    }
    fn unary(e: *Emitter, ext: u8, dst: u8, w64: bool) EmitError!void {
        try e.rex(w64, 0, 0, dst);
        try e.byte(0xf7);
        try e.modrmRR(ext, dst);
    }
    fn testSelf(e: *Emitter, reg: u8, w64: bool) EmitError!void {
        try e.rex(w64, reg, 0, reg);
        try e.byte(0x85);
        try e.modrmRR(reg, reg);
    }
    fn imulRR(e: *Emitter, dst: u8, src: u8, w64: bool) EmitError!void {
        try e.rex(w64, dst, 0, src);
        try e.bytes(&.{ 0x0f, 0xaf });
        try e.modrmRR(dst, src);
    }
    fn imulRegMem(e: *Emitter, dst: u8, base: u8, disp: i32) EmitError!void {
        try e.rex(true, dst, 0, base);
        try e.bytes(&.{ 0x0f, 0xaf });
        try e.memModrm(dst, base, disp);
    }
    fn imulDstSlotW(e: *Emitter, dst: u8, slot: u8, w64: bool) EmitError!void {
        if (e.pinReg(slot)) |ps| {
            try e.imulRR(dst, ps, w64);
        } else {
            try e.rex(w64, dst, 0, RDI);
            try e.bytes(&.{ 0x0f, 0xaf });
            try e.memModrm(dst, RDI, @as(i32, slot) * 8);
        }
    }
    /// dst = dst * guest_slot (const, pinned, memory, or XZR).
    fn mulDstSlot(e: *Emitter, dst: u8, slot: u8, w32: bool, w64: bool) EmitError!void {
        if (slot == ops.zr) {
            try e.movImm32(dst, 0);
            return;
        }
        if (e.constValid(slot)) {
            const cv = e.const_val[slot];
            if (w32) {
                const imm: i32 = @bitCast(@as(u32, @truncate(cv)));
                try e.rex(false, dst, 0, dst);
                try e.byte(0x69);
                try e.modrmRR(dst, dst);
                try e.u32v(@bitCast(imm));
            } else {
                const imm32: i32 = @bitCast(@as(u32, @truncate(cv)));
                const sext: u64 = @bitCast(@as(i64, imm32));
                if (cv == sext) {
                    try e.rex(true, dst, 0, dst);
                    try e.byte(0x69);
                    try e.modrmRR(dst, dst);
                    try e.u32v(@bitCast(imm32));
                } else if (dst == RCX and e.rcx_pinned) {
                    try e.movImm64(RAX, cv);
                    try e.imulRR(dst, RAX, true);
                } else {
                    if (e.rcx_pinned) try e.savePinnedRcx();
                    try e.movImm64(RCX, cv);
                    try e.imulRR(dst, RCX, true);
                    if (e.rcx_pinned) try e.restorePinnedRcx();
                }
            }
            return;
        }
        try e.imulDstSlotW(dst, slot, w64);
    }
    fn mulImmSlot(e: *Emitter, dst: u8, slot: u8, imm32: i32, w32: bool, w64: bool) EmitError!void {
        if (slot == ops.zr) {
            try e.movImm32(dst, 0);
            return;
        }
        if (e.constValid(slot)) {
            const cv = e.const_val[slot];
            if (w32) {
                const p: u32 = @as(u32, @truncate(cv)) *% @as(u32, @bitCast(imm32));
                try e.movImm32(dst, p);
            } else {
                const prod: u64 = cv *% @as(u64, @bitCast(@as(i64, imm32)));
                try e.emitImmToReg(dst, prod);
            }
            return;
        }
        try e.imul3Slot(dst, slot, imm32, w64);
    }
    /// dst = dst +/- guest_slot (const, pinned, memory, or XZR).
    fn addDstSlot(e: *Emitter, dst: u8, slot: u8, sub: bool, w32: bool) EmitError!void {
        if (slot == ops.zr) return;
        const w64 = !w32;
        if (e.constValid(slot)) {
            const cv = e.const_val[slot];
            if (w32) {
                const raw: u32 = @truncate(if (sub) 0 -% cv else cv);
                if (raw != 0) try e.aluRI(0, dst, @bitCast(raw), false);
            } else {
                const addend = if (sub) 0 -% cv else cv;
                if (addend != 0) try e.addImm64(dst, addend);
            }
            return;
        }
        if (e.pinReg(slot)) |ps| {
            try e.aluRR(if (sub) @as(u8, 0x29) else 0x01, dst, ps, w64);
        } else {
            try e.aluRegMem(if (sub) @as(u8, 0x2b) else 0x03, dst, RDI, @as(i32, slot) * 8, w64);
        }
    }
    /// dst = guest_slot * imm32 (3-operand imul; register or memory source).
    fn imul3Slot(e: *Emitter, dst: u8, slot: u8, imm: i32, w64: bool) EmitError!void {
        if (slot == ops.zr) {
            try e.movImm32(dst, 0);
            return;
        }
        if (e.pinReg(slot)) |ps| {
            try e.rex(w64, dst, 0, ps);
            try e.byte(0x69);
            try e.modrmRR(dst, ps);
            try e.u32v(@bitCast(imm));
        } else {
            try e.rex(w64, dst, 0, RDI);
            try e.byte(0x69);
            try e.memModrmTail(dst, RDI, @as(i32, slot) * 8, 4);
            try e.u32v(@bitCast(imm));
        }
    }
    /// dst = base + index * 2^scale (scale 0..3), 32- or 64-bit result.
    fn leaSIB(e: *Emitter, dst: u8, base: u8, index: u8, scale: u2, w64: bool) EmitError!void {
        try e.rex(w64, dst, index, base);
        try e.byte(0x8d);
        const bl = base & 7;
        const mod: u8 = if (bl == 5) 1 else 0;
        try e.byte((mod << 6) | ((dst & 7) << 3) | 4);
        try e.byte((@as(u8, scale) << 6) | ((index & 7) << 3) | bl);
        if (mod == 1) try e.byte(0);
    }
    fn leaBaseDispW(e: *Emitter, dst: u8, base: u8, disp: i32, w64: bool) EmitError!void {
        try e.rex(w64, dst, 0, base);
        try e.byte(0x8d);
        const bl = base & 7;
        const mod: u8 = if (disp == 0 and bl != 4 and bl != 5) 0 else if (disp >= -128 and disp <= 127) 1 else 2;
        try e.byte((mod << 6) | ((dst & 7) << 3) | 4);
        try e.byte(0x20 | bl);
        if (mod == 1) {
            try e.byte(@bitCast(@as(i8, @intCast(disp))));
        } else if (mod == 2) {
            try e.u32v(@bitCast(disp));
        }
    }
    /// Like leaSIB, but handles the x86 SIB restriction that RSP cannot be
    /// the index register (it means "no index"). Uses RAX/RCX as a temporary
    /// when needed; callers only invoke this in simple add helpers where one
    /// of those is free.
    fn leaAddScaled(e: *Emitter, dst: u8, base: u8, index: u8, scale: u2, w64: bool) EmitError!void {
        if (index != RSP) return e.leaSIB(dst, base, index, scale, w64);
        if (scale == 0 and base != RSP) return e.leaSIB(dst, index, base, 0, w64);
        const tmp: u8 = if (dst != RAX and base != RAX) RAX else if (dst != RCX and base != RCX) RCX else return error.UnsupportedOp;
        if (tmp == RCX and e.rcx_pinned) try e.savePinnedRcx();
        try e.movRR(tmp, RSP, w64);
        if (scale != 0) try e.shiftImm(4, tmp, @as(u8, scale), w64);
        try e.leaSIB(dst, base, tmp, 0, w64);
        if (tmp == RCX and e.rcx_pinned) try e.restorePinnedRcx();
    }
    /// dst = src(slot or pin) * imm32; w64 false writes the 32-bit result
    /// (zero-extending dst).
    fn imulImmSlot(e: *Emitter, dst: u8, src_slot: u8, imm: i32, w64: bool) EmitError!void {
        if (e.pinReg(src_slot)) |ps| {
            try e.rex(w64, dst, 0, ps);
            try e.byte(0x69);
            try e.modrmRR(dst, ps);
            try e.u32v(@bitCast(imm));
        } else {
            try e.rex(w64, dst, 0, RDI);
            try e.byte(0x69);
            try e.memModrmTail(dst, RDI, @as(i32, src_slot) * 8, 4);
            try e.u32v(@bitCast(imm));
        }
    }
    fn movsxdSelf(e: *Emitter, reg: u8) EmitError!void {
        try e.rex(true, reg, 0, reg);
        try e.byte(0x63);
        try e.modrmRR(reg, reg);
    }
    fn btReg(e: *Emitter, base: u8, bit_reg: u8, w64: bool) EmitError!void {
        try e.rex(w64, bit_reg, 0, base);
        try e.bytes(&.{ 0x0f, 0xa3 });
        try e.modrmRR(bit_reg, base);
    }
    fn constValid(e: *Emitter, slot: u8) bool {
        return slot < 32 and (e.const_valid & (@as(u32, 1) << @intCast(slot))) != 0;
    }
    fn clearConst(e: *Emitter, slot: u8) void {
        if (slot < 32) e.const_valid &= ~(@as(u32, 1) << @intCast(slot));
    }
    fn setConst(e: *Emitter, slot: u8, val: u64) void {
        if (slot < 32) {
            e.const_valid |= @as(u32, 1) << @intCast(slot);
            e.const_val[slot] = val;
        }
    }
    fn hiZero(e: *Emitter, slot: u8) bool {
        return slot < 32 and (e.hi_zero & (@as(u32, 1) << @intCast(slot))) != 0;
    }
    fn setHiZero(e: *Emitter, slot: u8, v: bool) void {
        if (slot < 32) {
            const bit = @as(u32, 1) << @intCast(slot);
            if (v) e.hi_zero |= bit else e.hi_zero &= ~bit;
        }
    }
    fn emitConstFlush(e: *Emitter) EmitError!void {
        if (!e.chain) return;
        var i: u8 = 0;
        while (i < 32) : (i += 1) {
            if (e.constValid(i)) {
                if (e.pinIndex(i)) |pi| {
                    try e.emitImmToReg(pin_regs[pi], e.const_val[i]);
                    e.pin_written[pi] = true;
                } else {
                    try e.emitImmToReg(RAX, e.const_val[i]);
                    try e.rawStoreSlot(i, RAX);
                }
                e.const_valid &= ~(@as(u32, 1) << @intCast(i));
            }
        }
    }
    fn makeConstSnap(e: *Emitter) EmitError!u16 {
        var mask: u32 = 0;
        var i: u8 = 0;
        while (i < 32) : (i += 1) {
            if (e.constValid(i)) mask |= @as(u32, 1) << @intCast(i);
        }
        if (mask == 0) return 0xffff;
        if (e.nsnap >= e.snaps.len) return error.BufferTooSmall;
        const s = &e.snaps[e.nsnap];
        s.mask = mask;
        i = 0;
        while (i < 32) : (i += 1) {
            if (mask & (@as(u32, 1) << @intCast(i)) != 0) s.vals[i] = e.const_val[i];
        }
        const idx: u16 = @intCast(e.nsnap);
        e.nsnap += 1;
        return idx;
    }
    fn emitSnapStores(e: *Emitter, snap_idx: u16) EmitError!void {
        if (snap_idx == 0xffff or snap_idx >= e.nsnap) return;
        const s = &e.snaps[snap_idx];
        var i: u8 = 0;
        while (i < 32) : (i += 1) {
            if (s.mask & (@as(u32, 1) << @intCast(i)) != 0) {
                if (e.pinIndex(i)) |pi| {
                    try e.emitImmToReg(pin_regs[pi], s.vals[i]);
                    e.pin_written[pi] = true;
                } else {
                    try e.emitImmToReg(RAX, s.vals[i]);
                    try e.rawStoreSlot(i, RAX);
                }
            }
        }
    }
    fn emitImmToReg(e: *Emitter, dst: u8, v: u64) EmitError!void {
        if (v <= 0xffff_ffff) {
            try e.movImm32(dst, @truncate(v));
        } else try e.movImm64(dst, v);
    }
    fn invalidateDests(e: *Emitter, o: Op) void {
        switch (o.h) {
            .nop, .b_f, .goto, .b, .br, .bcond, .bcond_x, .cbz, .cbz_x, .tbz, .tbz_x, .movi, .movk, .ccmp, .generic => {},
            .adc => {
                if (o.g & 4 != 0) e.clearConst(o.a);
            },
            .bl, .bl_f, .blr => e.clearConst(30),
            .str8_i, .str16_i, .str32_i, .str64_i, .str8_r, .str16_r, .str32_r, .str64_r => {},
            .str8_w, .str16_w, .str32_w, .str64_w => e.clearConst(o.b),
            .ldr8_i, .ldr16_i, .ldr32_i, .ldr64_i, .ldr8_r, .ldr16_r, .ldr32_r, .ldr64_r => e.clearConst(o.a),
            .ldr8_w, .ldr16_w, .ldr32_w, .ldr64_w => {
                e.clearConst(o.a);
                e.clearConst(o.b);
            },
            .ldp32, .ldp64 => {
                e.clearConst(o.a);
                e.clearConst(o.c);
            },
            .ldp32_w, .ldp64_w => {
                e.clearConst(o.a);
                e.clearConst(o.c);
                e.clearConst(o.b);
            },
            .stp32, .stp64 => {},
            .stp32_w, .stp64_w => e.clearConst(o.b),
            else => e.clearConst(o.a),
        }
    }
    const pin_regs = [15]u8{ RSI, RDX, R11, RBP, R15, R12, RBX, R10, R9, R13, R14, RDI, R8, RSP, RCX };

    fn pinIndex(e: *Emitter, slot: u8) ?usize {
        var i: u8 = 0;
        while (i < e.pin_count) : (i += 1) {
            if (e.pin_slots[i] == slot) return i;
        }
        return null;
    }
    fn pinReg(e: *Emitter, slot: u8) ?u8 {
        if (e.pinIndex(slot)) |i| return pin_regs[i];
        return null;
    }
    fn shrdImm(e: *Emitter, dst: u8, src: u8, imm: u8, w64: bool) EmitError!void {
        try e.rex(w64, src, 0, dst);
        try e.bytes(&.{ 0x0f, 0xac });
        try e.modrmRR(src, dst);
        try e.byte(imm);
    }
    fn bswapReg(e: *Emitter, dst: u8, w64: bool) EmitError!void {
        try e.rex(w64, 0, 0, dst);
        try e.bytes(&.{ 0x0f, 0xc8 + (dst & 7) });
    }
    fn bsrReg(e: *Emitter, dst: u8, src: u8, w64: bool) EmitError!void {
        try e.rex(w64, dst, 0, src);
        try e.bytes(&.{ 0x0f, 0xbd });
        try e.modrmRR(dst, src);
    }
    fn btImm(e: *Emitter, reg: u8, imm: u8, w64: bool) EmitError!void {
        try e.rex(w64, 0, 0, reg);
        try e.bytes(&.{ 0x0f, 0xba });
        try e.modrmRR(4, reg);
        try e.byte(imm);
    }
    fn cmovMem(e: *Emitter, dst: u8, base: u8, disp: i32, cc: u8, w64: bool) EmitError!void {
        try e.rex(w64, dst, 0, base);
        try e.bytes(&.{ 0x0f, 0x40 + (cc & 0x0f) });
        try e.memModrm(dst, base, disp);
    }
    fn loadSlotOrZr(e: *Emitter, dst: u8, slot: u8, w32: bool) EmitError!void {
        if (slot == ops.zr) {
            try e.movImm32(dst, 0);
        } else try e.loadSlot(dst, slot, w32);
    }
    fn loadSlotExt32(e: *Emitter, dst: u8, slot: u8, signed: bool) EmitError!void {
        if (slot == ops.zr) {
            try e.movImm32(dst, 0);
            return;
        }
        if (e.constValid(slot)) {
            const v = e.const_val[slot];
            if (signed) {
                const s32: i32 = @bitCast(@as(u32, @truncate(v)));
                try e.emitImmToReg(dst, @bitCast(@as(i64, s32)));
            } else {
                try e.movImm32(dst, @truncate(v));
            }
            return;
        }
        if (e.pinIndex(slot)) |i| {
            const ps = pin_regs[i];
            if (signed) {
                try e.rex(true, dst, 0, ps);
                try e.byte(0x63);
                try e.modrmRR(dst, ps);
            } else {
                try e.movRR(dst, ps, false);
            }
            return;
        }
        if (signed) {
            try e.rex(true, dst, 0, RDI);
            try e.byte(0x63);
            try e.memModrm(dst, RDI, @as(i32, slot) * 8);
        } else {
            try e.rex(false, dst, 0, RDI);
            try e.byte(0x8b);
            try e.memModrm(dst, RDI, @as(i32, slot) * 8);
        }
    }
    fn addSlotImm(e: *Emitter, slot: u8, imm: u64) EmitError!void {
        if (imm == 0) return;
        const s32: i32 = @bitCast(@as(u32, @truncate(imm)));
        const sext: u64 = @bitCast(@as(i64, s32));
        if (!e.constValid(slot)) {
            if (e.pinReg(slot)) |pr| {
                try e.addImm64(pr, imm);
                return;
            }
            if (imm == sext and slot != ops.zr) {
                try e.addMemImm64(RDI, @as(i32, slot) * 8, s32);
                return;
            }
        }
        try e.loadSlot(RAX, slot, false);
        try e.addImm64(RAX, imm);
        try e.storeSlot(slot, RAX);
    }
    fn rawLoadSlot(e: *Emitter, dst: u8, slot: u8) EmitError!void {
        try e.rex(true, dst, 0, RDI);
        try e.byte(0x8b);
        try e.memModrm(dst, RDI, @as(i32, slot) * 8);
    }
    fn rawStoreSlot(e: *Emitter, slot: u8, src: u8) EmitError!void {
        try e.rex(true, src, 0, RDI);
        try e.byte(0x89);
        try e.memModrm(src, RDI, @as(i32, slot) * 8);
    }
    fn sinkSlot(e: *Emitter, slot: u8, src: u8) EmitError!void {
        // Store into a pinned slot if mapped, else memory.
        if (e.pinIndex(slot)) |i| {
            const pr = pin_regs[i];
            if (pr != src) try e.movRR(pr, src, true);
        } else {
            try e.rawStoreSlot(slot, src);
        }
    }
    fn loadSlot(e: *Emitter, dst: u8, slot: u8, w32: bool) EmitError!void {
        if (e.constValid(slot)) {
            const v = e.const_val[slot];
            if (w32) {
                try e.movImm32(dst, @truncate(v));
            } else try e.emitImmToReg(dst, v);
            return;
        }
        if (e.pinIndex(slot)) |i| {
            try e.movRR(dst, pin_regs[i], !w32);
            return;
        }
        try e.rex(!w32, dst, 0, RDI);
        try e.byte(0x8b);
        try e.memModrm(dst, RDI, @as(i32, slot) * 8);
    }
    fn storeSlot(e: *Emitter, slot: u8, src: u8) EmitError!void {
        try e.sinkSlot(slot, src);
    }
    fn loadPinsRange(e: *Emitter, from: u8, to: u8) EmitError!void {
        var i: u8 = from;
        const end = @min(to, e.pin_count);
        while (i < end) : (i += 1) {
            try e.rawLoadSlot(pin_regs[i], e.pin_slots[i]);
        }
    }
    fn loadPins(e: *Emitter) EmitError!void {
        try e.loadPinsRange(0, e.pin_count);
    }
    fn spillPins(e: *Emitter) EmitError!void {
        if (!e.chain) return;
        var i: u8 = 0;
        while (i < e.pin_count) : (i += 1) {
            if (e.pin_written[i]) try e.rawStoreSlot(e.pin_slots[i], pin_regs[i]);
        }
    }
    fn loadMem64(e: *Emitter, dst: u8, base: u8, disp: i32) EmitError!void {
        try e.rex(true, dst, 0, base);
        try e.byte(0x8b);
        try e.memModrm(dst, base, disp);
    }
    fn sibMem(e: *Emitter, opcode: u8, reg_field: u8, base: u8, disp: i32, w64: bool) EmitError!void {
        try e.rex(w64, reg_field, RAX, base);
        try e.byte(opcode);
        const mod: u8 = if (disp == 0 and (base & 7) != 5) 0 else if (disp >= -128 and disp <= 127) 1 else 2;
        try e.byte((mod << 6) | ((reg_field & 7) << 3) | 4);
        try e.byte(((RAX & 7) << 3) | (base & 7));
        if (mod == 1) {
            try e.byte(@bitCast(@as(i8, @intCast(disp))));
        } else if (mod == 2) {
            try e.u32v(@bitCast(disp));
        }
    }
    fn sibTail(e: *Emitter, reg_field: u8, base: u8, index: u8, disp: i32) EmitError!void {
        const bl = base & 7;
        const special = bl == 4 or bl == 5;
        const mod: u8 = if (disp == 0 and !special) 0 else if (disp >= -128 and disp <= 127) 1 else 2;
        try e.byte((mod << 6) | ((reg_field & 7) << 3) | 4);
        try e.byte(((index & 7) << 3) | bl);
        if (mod == 1) {
            try e.byte(@bitCast(@as(i8, @intCast(disp))));
        } else if (mod == 2) {
            try e.u32v(@bitCast(disp));
        }
    }
    fn sibMemBI(e: *Emitter, opcode: u8, reg_field: u8, base: u8, index: u8, disp: i32, w64: bool) EmitError!void {
        try e.rex(w64, reg_field, index, base);
        try e.byte(opcode);
        try e.sibTail(reg_field, base, index, disp);
    }
    fn loadHostSeg(e: *Emitter, dst: u8, slot: u8, disp: i32, width: u8, d: u8, g: u8) EmitError!void {
        try e.byte(if (slot == 29) @as(u8, 0x64) else 0x65); // FS for x29, GS for sp
        switch (width) {
            1 => {
                if (d == 0) {
                    try e.rex(true, dst, 0, 0);
                    try e.bytes(&.{ 0x0f, 0xb6 });
                } else if (d == 56) {
                    try e.rex((g & 1) == 0, dst, 0, 0);
                    try e.bytes(&.{ 0x0f, 0xbe });
                } else return error.UnsupportedOp;
            },
            2 => {
                if (d == 0) {
                    try e.rex(true, dst, 0, 0);
                    try e.bytes(&.{ 0x0f, 0xb7 });
                } else if (d == 48) {
                    try e.rex((g & 1) == 0, dst, 0, 0);
                    try e.bytes(&.{ 0x0f, 0xbf });
                } else return error.UnsupportedOp;
            },
            4 => {
                if (d == 0 or (d == 32 and (g & 1) != 0)) {
                    try e.rex(false, dst, 0, 0);
                    try e.byte(0x8b);
                } else if (d == 32) {
                    try e.rex(true, dst, 0, 0);
                    try e.byte(0x63);
                } else return error.UnsupportedOp;
            },
            8 => {
                if (d != 0) return error.UnsupportedOp;
                try e.rex(true, dst, 0, 0);
                try e.byte(0x8b);
            },
            else => return error.UnsupportedOp,
        }
        try e.byte(((dst & 7) << 3) | 4);
        try e.byte(0x25);
        try e.u32v(@bitCast(disp));
    }
    fn storeHostSeg(e: *Emitter, slot: u8, disp: i32, src: u8, width: u8) EmitError!void {
        try e.byte(if (slot == 29) @as(u8, 0x64) else 0x65);
        switch (width) {
            1 => {
                try e.rex(false, src, 0, 0);
                try e.byte(0x88);
            },
            2 => {
                try e.byte(0x66);
                try e.rex(false, src, 0, 0);
                try e.byte(0x89);
            },
            4 => {
                try e.rex(false, src, 0, 0);
                try e.byte(0x89);
            },
            8 => {
                try e.rex(true, src, 0, 0);
                try e.byte(0x89);
            },
            else => return error.UnsupportedOp,
        }
        try e.byte(((src & 7) << 3) | 4);
        try e.byte(0x25);
        try e.u32v(@bitCast(disp));
    }
    fn loadHostBI(e: *Emitter, dst: u8, base: u8, index: u8, disp: i32, width: u8, d: u8, g: u8) EmitError!void {
        if (e.host_ptr_mode) return e.loadHost(dst, base, disp, width, d, g);
        switch (width) {
            1 => {
                if (d == 0) {
                    try e.rex(true, dst, index, base);
                    try e.bytes(&.{ 0x0f, 0xb6 });
                } else if (d == 56) {
                    try e.rex((g & 1) == 0, dst, index, base);
                    try e.bytes(&.{ 0x0f, 0xbe });
                } else return error.UnsupportedOp;
            },
            2 => {
                if (d == 0) {
                    try e.rex(true, dst, index, base);
                    try e.bytes(&.{ 0x0f, 0xb7 });
                } else if (d == 48) {
                    try e.rex((g & 1) == 0, dst, index, base);
                    try e.bytes(&.{ 0x0f, 0xbf });
                } else return error.UnsupportedOp;
            },
            4 => {
                if (d == 0 or (d == 32 and (g & 1) != 0)) {
                    try e.rex(false, dst, index, base);
                    try e.byte(0x8b);
                } else if (d == 32) {
                    try e.rex(true, dst, index, base);
                    try e.byte(0x63);
                } else return error.UnsupportedOp;
            },
            8 => {
                if (d != 0) return error.UnsupportedOp;
                try e.rex(true, dst, index, base);
                try e.byte(0x8b);
            },
            else => return error.UnsupportedOp,
        }
        try e.sibTail(dst, base, index, disp);
    }
    fn storeHostBI(e: *Emitter, base: u8, index: u8, disp: i32, src: u8, width: u8) EmitError!void {
        if (e.host_ptr_mode) return e.storeHost(base, disp, src, width);
        switch (width) {
            1 => {
                try e.rex(false, src, index, base);
                try e.byte(0x88);
            },
            2 => {
                try e.byte(0x66);
                try e.rex(false, src, index, base);
                try e.byte(0x89);
            },
            4 => {
                try e.rex(false, src, index, base);
                try e.byte(0x89);
            },
            8 => {
                try e.rex(true, src, index, base);
                try e.byte(0x89);
            },
            else => return error.UnsupportedOp,
        }
        try e.sibTail(src, base, index, disp);
    }
    fn leaRegBaseDisp(e: *Emitter, dst: u8, base: u8, disp: i32) EmitError!void {
        // SIB encoding with no index handles every base including r12/rbp.
        try e.rex(true, dst, 0, base);
        try e.byte(0x8d);
        const bl = base & 7;
        const mod: u8 = if (disp == 0 and bl != 4 and bl != 5) 0 else if (disp >= -128 and disp <= 127) 1 else 2;
        try e.byte((mod << 6) | ((dst & 7) << 3) | 4);
        try e.byte(0x20 | bl);
        if (mod == 1) {
            try e.byte(@bitCast(@as(i8, @intCast(disp))));
        } else if (mod == 2) {
            try e.u32v(@bitCast(disp));
        }
    }
    fn cmpRegMem64(e: *Emitter, reg: u8, base: u8, disp: i32) EmitError!void {
        try e.rex(true, reg, 0, base);
        try e.byte(0x3b);
        try e.memModrm(reg, base, disp);
    }
    fn loadHost(e: *Emitter, dst: u8, base: u8, disp: i32, width: u8, d: u8, g: u8) EmitError!void {
        switch (width) {
            1 => {
                if (d == 0) {
                    try e.rex(true, dst, 0, base);
                    try e.bytes(&.{ 0x0f, 0xb6 });
                } else if (d == 56) {
                    try e.rex((g & 1) == 0, dst, 0, base);
                    try e.bytes(&.{ 0x0f, 0xbe });
                } else return error.UnsupportedOp;
            },
            2 => {
                if (d == 0) {
                    try e.rex(true, dst, 0, base);
                    try e.bytes(&.{ 0x0f, 0xb7 });
                } else if (d == 48) {
                    try e.rex((g & 1) == 0, dst, 0, base);
                    try e.bytes(&.{ 0x0f, 0xbf });
                } else return error.UnsupportedOp;
            },
            4 => {
                if (d == 0 or (d == 32 and (g & 1) != 0)) {
                    try e.rex(false, dst, 0, base);
                    try e.byte(0x8b);
                } else if (d == 32) {
                    try e.rex(true, dst, 0, base);
                    try e.byte(0x63);
                } else return error.UnsupportedOp;
            },
            8 => {
                if (d != 0) return error.UnsupportedOp;
                try e.rex(true, dst, 0, base);
                try e.byte(0x8b);
            },
            else => return error.UnsupportedOp,
        }
        try e.memModrm(dst, base, disp);
    }
    fn storeHost(e: *Emitter, base: u8, disp: i32, src: u8, width: u8) EmitError!void {
        switch (width) {
            1 => {
                try e.rex(false, src, 0, base);
                try e.byte(0x88);
            },
            2 => {
                try e.byte(0x66);
                try e.rex(false, src, 0, base);
                try e.byte(0x89);
            },
            4 => {
                try e.rex(false, src, 0, base);
                try e.byte(0x89);
            },
            8 => {
                try e.rex(true, src, 0, base);
                try e.byte(0x89);
            },
            else => return error.UnsupportedOp,
        }
        try e.memModrm(src, base, disp);
    }
    fn jcc(e: *Emitter, cc: u8) EmitError!usize {
        try e.bytes(&.{ 0x0f, cc });
        const rel = e.pos;
        try e.u32v(0);
        return rel;
    }
    fn jmpRel32(e: *Emitter) EmitError!usize {
        try e.byte(0xe9);
        const rel = e.pos;
        try e.u32v(0);
        return rel;
    }
    fn addPatch(e: *Emitter, rel: usize, imm: u64, code: u32) EmitError!void {
        if (e.npatch >= e.patches.len) return error.BufferTooSmall;
        e.patches[e.npatch] = .{ .rel_pos = rel, .imm = imm, .code = code, .xmm_flags = e.mem_suspend_flags };
        e.npatch += 1;
    }
    fn addEdgePatch(e: *Emitter, rel: usize, imm: u64, code: u32, entry: u64, refund: i64) EmitError!void {
        if (e.npatch >= e.patches.len) return error.BufferTooSmall;
        e.patches[e.npatch] = .{ .rel_pos = rel, .imm = imm, .code = code, .entry = entry, .refund = refund, .xmm_flags = e.mem_suspend_flags };
        e.npatch += 1;
    }
    fn ret(e: *Emitter) EmitError!void {
        try e.byte(0xc3);
    }
    fn pushReg(e: *Emitter, reg: u8) EmitError!void {
        try e.rex(false, 0, 0, reg);
        try e.byte(0x50 + (reg & 7));
    }
    fn popReg(e: *Emitter, reg: u8) EmitError!void {
        try e.rex(false, 0, 0, reg);
        try e.byte(0x58 + (reg & 7));
    }
    fn epilogueEx(e: *Emitter) EmitError!void {
        if (e.chain) {
            if (e.pin_has_rsp) {
                if (e.rip_rt) {
                    try e.loadRip64(RCX, saved_rsp_off);
                } else {
                    try e.movImm64(RCX, e.rt_addr);
                    try e.loadMem64(RCX, RCX, saved_rsp_off);
                }
                try e.movRR(RSP, RCX, true);
            }
            if (e.seg_bases) {
                // Preserve RAX (the function return code) here.
                if (e.rip_rt) {
                    try e.loadRip64(RDX, saved_fsbase_off);
                    try e.fsbaseOp(2, RDX); // wrfsbase rdx
                    try e.loadRip64(RDX, saved_gsbase_off);
                    try e.fsbaseOp(3, RDX); // wrgsbase rdx
                } else {
                    try e.movImm64(RCX, e.rt_addr);
                    try e.loadMem64(RDX, RCX, saved_fsbase_off);
                    try e.fsbaseOp(2, RDX);
                    try e.loadMem64(RDX, RCX, saved_gsbase_off);
                    try e.fsbaseOp(3, RDX);
                }
            }
            try e.popReg(R15);
            try e.popReg(R14);
            try e.popReg(R13);
            try e.popReg(R12);
            try e.popReg(RBP);
            try e.popReg(RBX);
        }
        try e.ret();
    }
    fn epilogue(e: *Emitter) EmitError!void {
        try e.epilogueEx();
    }
    fn exitImmNoSpill(e: *Emitter, imm: u64, code: u32) EmitError!void {
        try e.movImm64(RAX, imm);
        try e.storeSlot(32, RAX);
        try e.movImm32(RAX, code);
        try e.epilogueEx();
    }
    fn exitImm(e: *Emitter, imm: u64, code: u32) EmitError!void {
        try e.spillPins();
        try e.exitImmNoSpill(imm, code);
    }
    /// In chain mode this is the fallback exit used by edge stubs and normal
    /// terminations that could not be linked. The slot32 write is at the top
    /// of the function; the caller has already synced runtime.left.
    fn exitCode(e: *Emitter, code: u32) EmitError!void {
        try e.spillPins();
        try e.movImm32(RAX, code);
        try e.epilogue();
    }
    fn movRegMem64(e: *Emitter, dst: u8, base: u8, disp: i32) EmitError!void {
        try e.rex(true, dst, 0, base);
        try e.byte(0x8b);
        try e.memModrm(dst, base, disp);
    }
    fn movRegMem32(e: *Emitter, dst: u8, base: u8, disp: i32) EmitError!void {
        try e.rex(false, dst, 0, base);
        try e.byte(0x8b);
        try e.memModrm(dst, base, disp);
    }
    fn storeRegMem64(e: *Emitter, base: u8, disp: i32, src: u8) EmitError!void {
        try e.rex(true, src, 0, base);
        try e.byte(0x89);
        try e.memModrm(src, base, disp);
    }
    fn cmpMem32Reg(e: *Emitter, base: u8, disp: i32, reg: u8) EmitError!void {
        try e.rex(false, reg, 0, base);
        try e.byte(0x39);
        try e.memModrm(reg, base, disp);
    }
    fn cmpMemImm32(e: *Emitter, base: u8, disp: i32, imm: u32) EmitError!void {
        try e.rex(false, 0, 0, base);
        try e.byte(0x81);
        try e.memModrmTail(7, base, disp, 4);
        try e.u32v(imm);
    }
    fn addMemImm64(e: *Emitter, base: u8, disp: i32, imm: i32) EmitError!void {
        try e.rex(true, 0, 0, base);
        try e.byte(0x81);
        try e.memModrmTail(0, base, disp, 4);
        try e.u32v(@bitCast(imm));
    }
    fn subMemImm64(e: *Emitter, base: u8, disp: i32, imm: i32) EmitError!void {
        try e.rex(true, 0, 0, base);
        try e.byte(0x81);
        try e.memModrmTail(5, base, disp, 4);
        try e.u32v(@bitCast(imm));
    }
    fn aluMemReg(e: *Emitter, opcode: u8, base: u8, disp: i32, src: u8, w64: bool) EmitError!void {
        try e.rex(w64, src, 0, base);
        try e.byte(opcode);
        try e.memModrm(src, base, disp);
    }
    fn aluMemImm(e: *Emitter, ext: u8, base: u8, disp: i32, imm: i32, w64: bool) EmitError!void {
        try e.rex(w64, 0, 0, base);
        try e.byte(0x81);
        try e.memModrmTail(ext, base, disp, 4);
        try e.u32v(@bitCast(imm));
    }
    fn storeZeroHigh(e: *Emitter, slot: u8) EmitError!void {
        try e.rex(false, 0, 0, RDI);
        try e.byte(0xc7);
        try e.memModrmTail(0, RDI, @as(i32, slot) * 8 + 4, 4);
        try e.u32v(0);
    }
    fn decMem32(e: *Emitter, base: u8, disp: i32) EmitError!void {
        try e.rex(false, 0, 0, base);
        try e.byte(0xff);
        try e.memModrm(1, base, disp);
    }
    fn jmpReg(e: *Emitter, reg: u8) EmitError!void {
        try e.rex(false, 0, 0, reg);
        try e.byte(0xff);
        try e.modrmRR(4, reg);
    }
    fn leaSum(e: *Emitter, dst: u8, base: u8, index: u8) EmitError!void {
        try e.rex(true, dst, index, base);
        try e.byte(0x8d);
        const mod: u8 = if ((base & 7) == 5) 1 else 0;
        try e.byte((mod << 6) | ((dst & 7) << 3) | 4);
        try e.byte(((index & 7) << 3) | (base & 7));
        if (mod == 1) try e.byte(0);
    }
    fn leaSumDisp(e: *Emitter, dst: u8, base: u8, index: u8, disp: i32) EmitError!void {
        try e.rex(true, dst, index, base);
        try e.byte(0x8d);
        const bl = base & 7;
        const mod: u8 = if (disp == 0 and bl != 4 and bl != 5) 0 else if (disp >= -128 and disp <= 127) 1 else 2;
        try e.byte((mod << 6) | ((dst & 7) << 3) | 4);
        try e.byte(((index & 7) << 3) | bl);
        if (mod == 1) {
            try e.byte(@bitCast(@as(i8, @intCast(disp))));
        } else if (mod == 2) {
            try e.u32v(@bitCast(disp));
        }
    }
    fn ripModrm(e: *Emitter, reg_field: u8, target_off: i32, tail: u8) EmitError!void {
        const target: i64 = @as(i64, @bitCast(e.rt_addr)) + @as(i64, target_off);
        const next_ip: i64 = @as(i64, @intCast(@intFromPtr(e.buf.ptr))) + @as(i64, @intCast(e.pos)) + 5 + @as(i64, tail);
        const rel = target - next_ip;
        if (rel < std.math.minInt(i32) or rel > std.math.maxInt(i32)) return error.BufferTooSmall;
        try e.byte(((reg_field & 7) << 3) | 5);
        try e.u32v(@bitCast(@as(i32, @intCast(rel))));
    }
    fn loadRip64(e: *Emitter, dst: u8, off: i32) EmitError!void {
        try e.rex(true, dst, 0, 0);
        try e.byte(0x8b);
        try e.ripModrm(dst, off, 0);
    }
    fn loadRip32(e: *Emitter, dst: u8, off: i32) EmitError!void {
        try e.rex(false, dst, 0, 0);
        try e.byte(0x8b);
        try e.ripModrm(dst, off, 0);
    }
    fn storeRip64(e: *Emitter, off: i32, src: u8) EmitError!void {
        try e.rex(true, src, 0, 0);
        try e.byte(0x89);
        try e.ripModrm(src, off, 0);
    }
    fn subRipImm64(e: *Emitter, off: i32, imm: i32) EmitError!void {
        try e.rex(true, 0, 0, 0);
        try e.byte(0x81);
        try e.ripModrm(5, off, 4);
        try e.u32v(@bitCast(imm));
    }
    fn addRipImm64(e: *Emitter, off: i32, imm: i32) EmitError!void {
        try e.rex(true, 0, 0, 0);
        try e.byte(0x81);
        try e.ripModrm(0, off, 4);
        try e.u32v(@bitCast(imm));
    }
    fn patchRelTo(e: *Emitter, rel_pos: usize, target_pos: usize) void {
        const rel: i32 = @intCast(@as(i64, @intCast(target_pos)) - (@as(i64, @intCast(rel_pos)) + 4));
        std.mem.writeInt(u32, e.buf[rel_pos..][0..4], @bitCast(rel), .little);
    }
    fn fsbaseOp(e: *Emitter, op: u8, reg: u8) EmitError!void {
        try e.byte(0xf3);
        try e.rex(true, 0, 0, reg);
        try e.bytes(&.{ 0x0f, 0xae });
        try e.byte(0xc0 | ((op & 7) << 3) | (reg & 7));
    }
    fn emitPrologue(e: *Emitter) EmitError!void {
        try e.pushReg(RBX);
        try e.pushReg(RBP);
        try e.pushReg(R12);
        try e.pushReg(R13);
        try e.pushReg(R14);
        try e.pushReg(R15);
        if (e.pin_has_rsp) {
            if (e.rip_rt) {
                try e.storeRip64(saved_rsp_off, RSP);
            } else {
                try e.movImm64(RAX, e.rt_addr);
                try e.storeRegMem64(RAX, saved_rsp_off, RSP);
            }
        }
        if (e.seg_bases) {
            try e.fsbaseOp(0, RAX); // rdfsbase rax
            if (e.rip_rt) {
                try e.storeRip64(saved_fsbase_off, RAX);
                try e.fsbaseOp(1, RAX); // rdgsbase rax
                try e.storeRip64(saved_gsbase_off, RAX);
            } else {
                try e.movImm64(RCX, e.rt_addr);
                try e.storeRegMem64(RCX, saved_fsbase_off, RAX);
                try e.fsbaseOp(1, RAX); // rdgsbase rax
                try e.storeRegMem64(RCX, saved_gsbase_off, RAX);
            }
        }
        // Initialize the read and write page caches from the guest stack
        // pointer. Missing translations are represented by an invalid page
        // base sentinel; the first access's slow path fills them correctly.
        if (e.has_mem and (e.use_cache or e.spec_mode or e.host_ptr_mode)) try e.emitCacheInitShared();
    }
    /// Initialize the shared read/write translation cache from the guest
    /// stack pointer, only when both TLBs map the page to the same host
    /// address (so stores cannot bypass code-flagged/write-protected pages).
    fn emitCacheInitShared(e: *Emitter) EmitError!void {
        try e.rawLoadSlot(R10, 31); // guest sp (pins not loaded yet)
        try e.movRR(R9, R10, true);
        try e.movRR(RAX, R10, false);
        try e.shiftImm(5, RAX, 8, false);
        try e.aluRI(4, RAX, @intCast(dtlb_mask << 4), false);
        if (e.rip_rt) {
            try e.loadRip64(R11, tlb_r_off);
        } else {
            try e.movImm64(RDX, e.rt_addr);
            try e.loadMem64(R11, RDX, tlb_r_off);
        }
        try e.movRR(RCX, R10, true);
        try e.shiftImm(5, RCX, 12, true);
        try e.sibMem(0x3b, RCX, R11, 0, true); // cmp tag, [tlb_r+rax]
        const rmiss1 = try e.jcc(0x85);
        try e.sibMem(0x8b, R8, R11, 8, true); // r8 = read add
        if (e.rip_rt) {
            try e.loadRip64(R11, tlb_w_off);
        } else {
            try e.loadMem64(R11, RDX, tlb_w_off);
        }
        try e.movRR(RCX, R10, true);
        try e.shiftImm(5, RCX, 12, true);
        try e.sibMem(0x3b, RCX, R11, 0, true); // cmp tag, [tlb_w+rax]
        const rmiss2 = try e.jcc(0x85);
        try e.sibMem(0x8b, RCX, R11, 8, true); // rcx = write add
        try e.aluRR(0x39, R8, RCX, true); // cmp read add, write add
        const rmiss3 = try e.jcc(0x85);
        try e.movRR(R13, R8, true);
        try e.movRR(R14, R9, true);
        try e.aluRI(4, R14, @bitCast(@as(i32, -4096)), true);
        try e.unary(3, R14, true); // -page_base
        const rdone = try e.jmpRel32();
        e.patchRelTo(rmiss1, e.pos);
        e.patchRelTo(rmiss2, e.pos);
        e.patchRelTo(rmiss3, e.pos);
        try e.movImm64(R14, 0x8000_0000_0000_0000);
        e.patchRelTo(rdone, e.pos);
    }
    const saved_rsp_off: i32 = @offsetOf(Runtime, "saved_rsp");
    const saved_fsbase_off: i32 = @offsetOf(Runtime, "saved_fsbase");
    const saved_gsbase_off: i32 = @offsetOf(Runtime, "saved_gsbase");
    const sets_ptr_off: i32 = @offsetOf(Runtime, "sets_ptr");
    const left_off: i32 = @offsetOf(Runtime, "left");
    const last_pc_off: i32 = @offsetOf(Runtime, "last_pc");
    const chain_left_off: i32 = @offsetOf(Runtime, "chain_left");
    const epoch_off: i32 = @offsetOf(Runtime, "epoch");
    const en_pc_off: i32 = @offsetOf(Entry, "pc");
    const en_epoch_off: i32 = @offsetOf(Entry, "epoch");
    const en_chain_off: i32 = @offsetOf(Entry, "chain_code");

    /// Emit an indirect chained jump through a Jit.Entry. Checks epoch,
    /// non-zero chain_code, and entry.pc == target_pc; falls back to the
    /// current exit code on any mismatch. Clobbers rax, r11 (and flags).
    fn emitChainJump(e: *Emitter, entry: u64, target_pc: u64, code: u32) EmitError!void {
        try e.movImm64(R9, entry);
        if (e.rip_rt) {
            try e.loadRip32(RAX, epoch_off);
        } else {
            try e.movImm64(R10, e.rt_addr);
            try e.movRegMem32(RAX, R10, epoch_off);
        }
        try e.cmpMem32Reg(R9, en_epoch_off, RAX);
        const r1 = try e.jcc(0x85);
        try e.addPatch(r1, target_pc, code);
        try e.loadMem64(RAX, R9, en_chain_off);
        try e.testSelf(RAX, true);
        const r2 = try e.jcc(0x84);
        try e.addPatch(r2, target_pc, code);
        try e.cmpMemImm32(R9, en_pc_off, @truncate(target_pc));
        const r3 = try e.jcc(0x85);
        try e.addPatch(r3, target_pc, code);
        try e.cmpMemImm32(R9, en_pc_off + 4, @truncate(target_pc >> 32));
        const r4 = try e.jcc(0x85);
        try e.addPatch(r4, target_pc, code);
        try e.jmpReg(RAX);
    }
    /// Inline indirect branch dispatch for compiled-to-compiled jumps when
    /// the target register is only known at run time (RET / BR). Target pc
    /// must be in RAX and all pins already spilled. Preserves RDI, RSP and
    /// the R13/R14 page-cache registers; falls back to a normal exit on a
    /// table miss, epoch mismatch, or uncompiled target.
    fn emitFastIndirectExit(e: *Emitter, code: u32) EmitError!void {
        try e.movImm64(R8, e.rt_addr);
        try e.movRR(RCX, RAX, true);
        try e.shiftImm(5, RCX, 2, true);
        try e.movImm64(RSI, 0x9e37_79b9_7f4a_7c15);
        try e.imulRR(RCX, RSI, true);
        try e.shiftImm(5, RCX, 50, true);
        try e.rex(true, RCX, 0, RCX);
        try e.byte(0x69);
        try e.modrmRR(RCX, RCX);
        try e.u32v(@intCast(@sizeOf(EntrySet)));
        try e.loadMem64(RSI, R8, sets_ptr_off);
        try e.aluRR(0x01, RCX, RSI, true);
        const e_off = @offsetOf(EntrySet, "e");
        if (e_off != 0) try e.aluRI(0, RCX, @intCast(e_off), true);
        const entry_sz = @sizeOf(Entry);
        const pc_off = @offsetOf(Entry, "pc");
        const chain_off = @offsetOf(Entry, "chain_code");
        const ep_off = @offsetOf(Entry, "epoch");
        // way 0
        try e.loadMem64(RDX, RCX, chain_off);
        try e.testSelf(RDX, true);
        const r1 = try e.jcc(0x84); // jz way1
        try e.movRegMem32(RSI, R8, epoch_off);
        try e.cmpMem32Reg(RCX, ep_off, RSI);
        const r2 = try e.jcc(0x85); // jne way1
        try e.movRegMem64(RSI, RCX, pc_off);
        try e.aluRR(0x39, RSI, RAX, true);
        const r3 = try e.jcc(0x85);
        try e.jmpReg(RDX);
        const way1 = e.pos;
        e.patchRelTo(r1, way1);
        e.patchRelTo(r2, way1);
        e.patchRelTo(r3, way1);
        try e.aluRI(0, RCX, @intCast(entry_sz), true);
        try e.loadMem64(RDX, RCX, chain_off);
        try e.testSelf(RDX, true);
        const r4 = try e.jcc(0x84); // jz miss
        try e.movRegMem32(RSI, R8, epoch_off);
        try e.cmpMem32Reg(RCX, ep_off, RSI);
        const r5 = try e.jcc(0x85);
        try e.movRegMem64(RSI, RCX, pc_off);
        try e.aluRR(0x39, RSI, RAX, true);
        const r6 = try e.jcc(0x85);
        try e.jmpReg(RDX);
        const miss = e.pos;
        e.patchRelTo(r4, miss);
        e.patchRelTo(r5, miss);
        e.patchRelTo(r6, miss);
        try e.storeSlot(32, RAX);
        try e.movImm32(RAX, code);
        try e.epilogue();
    }
    fn emitEdgeBody(e: *Emitter, target_pc: u64, code: u32) EmitError!void {
        if (e.no_chain_exit) {
            try e.emitConstFlush();
            try e.exitImm(target_pc, code);
            return;
        }
        if (e.chain) {
            try e.emitConstFlush();
            try e.spillPins();
        }
        if (e.chain) if (e.jit) |j| {
            if (j.linkEntryFor(target_pc)) |entry| {
                try e.emitChainJump(entry, target_pc, code);
                return;
            }
        };
        if (e.chain) try e.exitImmNoSpill(target_pc, code) else try e.exitImm(target_pc, code);
    }
    fn emitEdge(e: *Emitter, target_pc: u64, code: u32) EmitError!void {
        try e.flushFlags();
        try e.emitEdgeBody(target_pc, code);
    }
    fn emitEdgeLive(e: *Emitter, target_pc: u64, code: u32) EmitError!void {
        if (e.fl_native) {
            try e.materializeNzcvLive();
            e.fl_native = false;
            defer e.fl_native = true;
            try e.emitEdgeBody(target_pc, code);
        } else {
            try e.emitEdgeBody(target_pc, code);
        }
    }
    fn edgeFor(e: *Emitter, target_pc: u64) EmitError!u64 {
        if (!e.chain) return 0;
        if (e.jit) |j| return j.linkEntryFor(target_pc) orelse 0;
        return 0;
    }
    /// Cold stub tail: optional side-exit refund, then either chained edge or
    /// plain fallback exit.
    fn emitEdgeStub(e: *Emitter, target_pc: u64, code: u32, entry: u64, refund: i64, snap_idx: u16, no_spill: bool, flush_native: bool, saved_flags_rax: bool, xmm_flags: bool) EmitError!void {
        if (xmm_flags) {
            try e.restoreFlagsXmm15();
            try e.materializeNzcvLive();
        }
        if (saved_flags_rax) {
            try e.materializeNzcvPackedRax();
        } else if (flush_native) {
            try e.materializeNzcvLive();
        }
        if (no_spill) {
            if (code >= exit_handback_base or code == 5) {
                try e.movImm64(RCX, e.start_pc);
                if (e.rip_rt) {
                    try e.storeRip64(Emitter.last_pc_off, RCX);
                } else {
                    try e.movImm64(RAX, e.rt_addr);
                    try e.storeRegMem64(RAX, Emitter.last_pc_off, RCX);
                }
            }
            if (refund != 0) {
                if (e.rip_rt) {
                    try e.addRipImm64(left_off, @intCast(refund));
                } else {
                    try e.movImm64(RAX, e.rt_addr);
                    try e.addMemImm64(RAX, left_off, @intCast(refund));
                }
            }
            if (code < exit_handback_base) {
                try e.movImm64(RAX, target_pc);
                try e.storeSlot(32, RAX);
            }
            try e.movImm32(RAX, code);
            try e.epilogueEx();
            return;
        }
        try e.emitSnapStores(snap_idx);
        try e.spillPins();
        if (code >= exit_handback_base) {
            try e.movImm64(RCX, e.start_pc);
            if (e.rip_rt) {
                try e.storeRip64(Emitter.last_pc_off, RCX);
            } else {
                try e.movImm64(RAX, e.rt_addr);
                try e.storeRegMem64(RAX, Emitter.last_pc_off, RCX);
            }
        }
        if (refund != 0) {
            if (e.rip_rt) {
                try e.addRipImm64(left_off, @intCast(refund));
            } else {
                try e.movImm64(RAX, e.rt_addr);
                try e.addMemImm64(RAX, left_off, @intCast(refund));
            }
        }
        if (entry != 0) {
            try e.emitChainJump(entry, target_pc, code);
        } else {
            try e.exitImmNoSpill(target_pc, code);
        }
    }
    fn addImm64(e: *Emitter, dst: u8, imm: u64) EmitError!void {
        const s32: i32 = @bitCast(@as(u32, @truncate(imm)));
        const sext: u64 = @bitCast(@as(i64, s32));
        if (imm == sext) {
            try e.aluRI(0, dst, s32, true);
        } else if (dst == RCX and e.rcx_pinned) {
            try e.movImm64(RAX, imm);
            try e.aluRR(0x01, dst, RAX, true);
        } else {
            if (e.rcx_pinned) try e.savePinnedRcx();
            try e.movImm64(RCX, imm);
            try e.aluRR(0x01, dst, RCX, true);
            if (e.rcx_pinned) try e.restorePinnedRcx();
        }
    }
    fn rawStoreSlot32(e: *Emitter, slot: u8, src: u8) EmitError!void {
        try e.rex(false, src, 0, RDI);
        try e.byte(0x89);
        try e.memModrm(src, RDI, @as(i32, slot) * 8);
    }
    /// Materialize saved RFLAGS (in `flags`, currently r8) into slot 33.
    /// Internal native representation: N=SF, Z=ZF, V=OF, and CF = !ARM_C
    /// (borrow-style) so x86 Jcc conditions match AArch64 conditions.
    /// Stores only the low 32 bits so the high half (fpcr) is preserved.
    fn materializeNzcv(e: *Emitter, flags: u8) EmitError!void {
        if (have_bmi2 and flags == R8) {
            try e.movImm32(RCX, 0x8c1);
            try e.bytes(&.{ 0xc4, 0xe2, 0x3a, 0xf5, 0xc1 }); // pext eax,r8d,ecx
            try e.bytes(&.{ 0x8d, 0x0c, 0x00 }); // lea ecx,[rax+rax]
            try e.shiftImm(5, RAX, 3, false); // shr eax,3
            try e.aluRR(0x09, RCX, RAX, false); // or ecx,eax
            try e.aluRI(6, RCX, 2, false); // xor ecx,2: CF=!C -> C
            try e.shiftImm(4, RCX, 28, false); // shl ecx,28
            try e.rawStoreSlot32(33, RCX);
            return;
        }
        try e.movRR(RAX, flags, false);
        try e.aluRI(4, RAX, 0xc0, false);
        try e.shiftImm(4, RAX, 24, false);
        try e.movRR(RCX, flags, false);
        try e.aluRI(4, RCX, 1, false);
        try e.aluRI(6, RCX, 1, false);
        try e.shiftImm(4, RCX, 29, false);
        try e.aluRR(0x09, RAX, RCX, false);
        try e.movRR(RCX, flags, false);
        try e.aluRI(4, RCX, 0x800, false);
        try e.shiftImm(4, RCX, 17, false);
        try e.aluRR(0x09, RAX, RCX, false);
        try e.rawStoreSlot32(33, RAX);
    }
    fn popFlags(e: *Emitter, flags: u8) EmitError!void {
        try e.byte(0x9c); // pushfq
        try e.rex(false, 0, 0, flags);
        try e.byte(0x58 + (flags & 7)); // pop flags
    }
    fn materializeNzcvFromEax(e: *Emitter) EmitError!void {
        if (e.rcx_pinned) try e.savePinnedRcx();
        try e.movImm32(RCX, 0xc101);
        try e.bytes(&.{ 0xc4, 0xe2, 0x7a, 0xf5, 0xc1 }); // pext eax,eax,ecx
        try e.aluRI(6, RAX, 2, false); // xor eax,2: CF=!C -> C
        try e.shiftImm(4, RAX, 28, false);
        try e.rawStoreSlot32(33, RAX);
        if (e.rcx_pinned) try e.restorePinnedRcx();
    }
    fn materializeNzcvLive(e: *Emitter) EmitError!void {
        if (have_bmi2) {
            try e.byte(0x9f); // lahf: AH = SF ZF 0 AF 0 PF 1 CF
            try e.bytes(&.{ 0x0f, 0x90, 0xc0 }); // seto al
            try e.materializeNzcvFromEax();
            return;
        }
        try e.popFlags(R8);
        try e.materializeNzcv(R8);
    }
    fn materializeNzcvPackedRax(e: *Emitter) EmitError!void {
        if (have_bmi2) try e.materializeNzcvFromEax();
    }
    fn flushFlags(e: *Emitter) EmitError!void {
        if (e.fl_native) {
            try e.materializeNzcvLive();
            e.fl_native = false;
        }
    }
    fn x86ccFromMask(mask: u16) ?u8 {
        const cc = [15]u8{ 0x84, 0x85, 0x83, 0x82, 0x88, 0x89, 0x80, 0x81, 0x87, 0x86, 0x8d, 0x8c, 0x8f, 0x8e, 0x85 };
        var cond: u8 = 0;
        while (cond < 15) : (cond += 1) {
            if (ops.condMask(@intCast(cond)) == mask) return cc[cond];
        }
        return null;
    }
    fn setNativeFlagsFromNzcv(e: *Emitter, nzcv: u8) EmitError!void {
        const n = (nzcv >> 3) & 1;
        const z = (nzcv >> 2) & 1;
        const cy = (nzcv >> 1) & 1;
        const v = nzcv & 1;
        // AH = SF ZF x x x x 1 CF with host CF = !ARM_C; AL bit0 = OF.
        const ah: u32 = (@as(u32, n) << 7) | (@as(u32, z) << 6) | 2 | (@as(u32, cy ^ 1));
        try e.movImm32(RAX, (ah << 8) | @as(u32, v));
        try e.bytes(&.{ 0x04, 0x7f }); // add al,0x7f -> OF from bit0
        try e.byte(0x9e); // sahf (leaves OF)
    }
    fn ccmpImm32(w32: bool, v: u64) ?i32 {
        const s32: i32 = @bitCast(@as(u32, @truncate(v)));
        if (w32) return s32;
        const sext: u64 = @bitCast(@as(i64, s32));
        if (v == sext) return s32;
        return null;
    }
    /// Try to lower a CCMP subtraction directly to a single x86 CMP when one
    /// operand is pinned/constant/memory. Internal CF (borrow) matches x86 CF.
    fn tryEmitCcmpCmp(e: *Emitter, o: Op, w32: bool, imm5: u64) EmitError!bool {
        const w64 = !w32;
        const bslot = o.b;
        // c is added to imm5; only the immediate-form (c == zr) folds into
        // a single immediate operand here.
        if (imm5 != 0 and o.c != ops.zr) return false;
        const cslot = o.c;
        const cimm: u64 = if (o.c == ops.zr) imm5 else 0;
        const c_is_imm = cslot == ops.zr;
        // Classify b.
        const b_zero = bslot == ops.zr;
        const b_const = !b_zero and e.constValid(bslot);
        const b_pin: ?u8 = if (!b_zero and !b_const) e.pinReg(bslot) else null;
        // Classify c.
        const c_zero = c_is_imm and cimm == 0;
        const c_const = c_is_imm or (!c_is_imm and e.constValid(cslot));
        const cval: u64 = if (c_is_imm) cimm else if (e.constValid(cslot)) e.const_val[cslot] else 0;
        const c_pin: ?u8 = if (!c_const) e.pinReg(cslot) else null;
        if (b_zero and c_zero) {
            try e.aluRR(0x31, RAX, RAX, w64); // xor: 0 - 0 flags (CF=0)
            return true;
        }
        if (c_const) {
            const ic = ccmpImm32(w32, cval) orelse return false;
            if (b_pin) |bp| {
                try e.aluRI(7, bp, ic, w64);
                return true;
            }
            if (b_const) {
                const bv = e.const_val[bslot];
                const ib = ccmpImm32(w32, bv) orelse return false;
                // Need flags of bv - cval: materialize bv - cval? flags differ
                // from result value only via carry/overflow, so fall back.
                _ = ib;
                return false;
            }
            // b is memory (including cslide? bslot memory)
            if (!b_zero) {
                try e.aluMemImm(7, RDI, @as(i32, bslot) * 8, ic, w64);
                return true;
            }
            return false;
        }
        if (b_const) {
            // materialize b into RAX (doesn't affect later cmp flags)
            const bv = e.const_val[bslot];
            try e.emitImmToReg(RAX, if (w32) @as(u64, @truncate(bv)) else bv);
            if (c_pin) |cp| {
                try e.aluRR(0x39, RAX, cp, w64);
                return true;
            }
            try e.aluRegMem(0x3b, RAX, RDI, @as(i32, cslot) * 8, w64);
            return true;
        }
        if (b_zero) {
            try e.loadSlotOrZr(RAX, cslot, w32);
            try e.unary(3, RAX, w64); // neg sets flags of 0 - c
            return true;
        }
        if (b_pin) |bp| {
            if (c_pin) |cp| {
                try e.aluRR(0x39, bp, cp, w64);
            } else {
                try e.aluRegMem(0x3b, bp, RDI, @as(i32, cslot) * 8, w64);
            }
            return true;
        }
        if (c_pin) |cp| {
            try e.aluMemReg(0x39, RDI, @as(i32, bslot) * 8, cp, w64);
            return true;
        }
        // Both in memory/other: load b then compare against c memory.
        if (bslot == cslot) {
            try e.aluRR(0x31, RAX, RAX, w64);
            return true;
        }
        try e.loadSlot(RAX, bslot, w32);
        try e.aluRegMem(0x3b, RAX, RDI, @as(i32, cslot) * 8, w64);
        return true;
    }
    fn emitCcmpCompute(e: *Emitter, o: Op, w32: bool, sub: bool, imm5: u64) EmitError!void {
        if (sub and try e.tryEmitCcmpCmp(o, w32, imm5)) return;
        try e.loadSlotOrZr(RAX, o.b, w32);
        if (w32) try e.shiftImm(4, RAX, 32, true);
        try e.loadSlotOrZr(RCX, o.c, w32);
        if (imm5 != 0) try e.aluRI(0, RCX, @intCast(imm5), if (w32) false else true);
        if (w32) try e.shiftImm(4, RCX, 32, true);
        if (sub) {
            try e.aluRR(0x29, RAX, RCX, true);
        } else {
            try e.aluRR(0x01, RAX, RCX, true);
            try e.byte(0xf5); // cmc: CF=carry -> CF=!ARM_C
        }
    }
    const tlb_r_off: i32 = @offsetOf(Runtime, "tlb_r");
    const tlb_w_off: i32 = @offsetOf(Runtime, "tlb_w");
    /// TLB check: r10 = va, base_reg = table pointer -> on hit r10 = host
    /// address and rcx = add bias; on miss jump to a cold stub exiting with
    /// 0x100+op_index. Clobbers rax, rcx. Preserves r8, r9, r10-before.
    fn tlbCheck(e: *Emitter, base_reg: u8, size: u8, add_host: bool) EmitError!void {
        // VA is in R8; base_reg holds the TLB table pointer.
        const hb_code: u32 = exit_handback_base + @as(u32, @intCast(e.op_index));
        try e.movRR(RAX, R8, false); // eax = va low32
        try e.shiftImm(5, RAX, 8, false);
        try e.aluRI(4, RAX, @intCast(dtlb_mask << 4), false);
        if (size == 1) {
            try e.movRR(RCX, R8, true);
            try e.shiftImm(5, RCX, 12, true);
        } else {
            try e.leaRegBaseDisp(RCX, R8, @intCast(size - 1));
            try e.shiftImm(5, RCX, 12, true);
        }
        try e.sibMem(0x3b, RCX, base_reg, 0, true); // cmp rcx, [base + rax]
        const rel = try e.jcc(0x85); // jne miss
        try e.addPatch(rel, e.op_pc, hb_code);
        if (e.chain) e.patches[e.npatch - 1].const_snap = try e.makeConstSnap();
        try e.sibMem(0x8b, RCX, base_reg, 8, true); // mov rcx, [base+rax+8]
        if (add_host) try e.aluRR(0x01, R8, RCX, true); // r8 = host addr
    }
    /// Data address translation with separate read/write page caches:
    /// r14/r13 = read page base/bias, r12/rbx = write page base/bias.
    /// Hit path: 5 instructions; on a miss falls through to the full TLB
    /// check and refreshes the matching cache.
    fn memCheck(e: *Emitter, is_write: bool, size: u8, leave_va: bool) EmitError!void {
        // Address/VA is in R8; R9 is scratch for TLB pointers. R10 may be a pin.
        if (!e.use_cache) {
            if (e.hoist_tlb) {
                try e.tlbCheck(if (is_write) R14 else R13, size, true);
            } else {
                if (e.rip_rt) {
                    try e.loadRip64(R9, if (is_write) tlb_w_off else tlb_r_off);
                } else {
                    try e.movImm64(R9, e.rt_addr);
                    try e.loadMem64(R9, R9, if (is_write) tlb_w_off else tlb_r_off);
                }
                try e.tlbCheck(R9, size, true);
            }
            return;
        }
        try e.leaSum(RCX, R8, R14); // va - page_base (r14 = -page_base)
        try e.aluRI(7, RCX, @intCast(4096 - @as(u32, size)), true); // cmp rcx, limit
        const rfast = try e.jcc(0x86); // jbe fast
        // Slow path: full check for the requested TLB, then install the
        // shared cache only if the other TLB maps the same page identically.
        if (e.rip_rt) {
            try e.loadRip64(R9, if (is_write) tlb_w_off else tlb_r_off);
        } else {
            try e.movImm64(R9, e.rt_addr);
            try e.loadMem64(R9, R9, if (is_write) tlb_w_off else tlb_r_off);
        }
        try e.tlbCheck(R9, size, !leave_va); // rcx = bias, rax = index
        try e.byte(0x51); // push rcx (bias)
        if (e.rip_rt) {
            try e.loadRip64(R9, if (is_write) tlb_r_off else tlb_w_off);
        } else {
            try e.movImm64(R9, e.rt_addr);
            try e.loadMem64(R9, R9, if (is_write) tlb_r_off else tlb_w_off);
        }
        try e.movRR(RCX, R8, true);
        try e.shiftImm(5, RCX, 12, true);
        try e.sibMem(0x3b, RCX, R9, 0, true);
        const rbad1 = try e.jcc(0x85);
        try e.sibMem(0x8b, RCX, R9, 8, true); // other add
        try e.byte(0x58); // pop rax (bias)
        try e.aluRR(0x39, RCX, RAX, true); // cmp other add, bias
        const rbad2 = try e.jcc(0x85);
        try e.movRR(R13, RAX, true);
        try e.movRR(R14, R8, true);
        try e.aluRI(4, R14, @bitCast(@as(i32, -4096)), true);
        try e.unary(3, R14, true);
        const rdone = try e.jmpRel32();
        e.patchRelTo(rbad1, e.pos);
        try e.byte(0x58); // pop rax (bias)
        e.patchRelTo(rbad2, e.pos);
        if (leave_va) try e.movRR(R13, RAX, true);
        try e.movImm64(R14, 0x8000_0000_0000_0000);
        const rdone2 = try e.jmpRel32();
        e.patchRelTo(rfast, e.pos);
        if (!leave_va) try e.aluRR(0x01, R8, R13, true); // host = va + bias
        const after_fast = e.pos;
        e.patchRelTo(rdone, after_fast);
        e.patchRelTo(rdone2, after_fast);
    }
    /// Fused address computation and translation check for a pinned base
    /// register plus constant offset. On completion R13 holds the page bias
    /// (fast path hits [base+R13+disp] directly).
    /// Fused address computation and translation check for a pinned base
    /// register plus constant offset: r10 = host address on completion.
    fn memAddrPinned(e: *Emitter, base: u8, disp: i32, is_write: bool, size: u8) EmitError!void {
        try e.leaSumDisp(RCX, base, R14, disp);
        try e.aluRI(7, RCX, @intCast(4096 - @as(u32, size)), true);
        const rfast = try e.jcc(0x86);
        try e.leaRegBaseDisp(R8, base, disp);
        if (e.rip_rt) {
            try e.loadRip64(R9, if (is_write) tlb_w_off else tlb_r_off);
        } else {
            try e.movImm64(R9, e.rt_addr);
            try e.loadMem64(R9, R9, if (is_write) tlb_w_off else tlb_r_off);
        }
        try e.tlbCheck(R9, size, false);
        try e.byte(0x51); // push rcx (bias)
        if (e.rip_rt) {
            try e.loadRip64(R9, if (is_write) tlb_r_off else tlb_w_off);
        } else {
            try e.movImm64(R9, e.rt_addr);
            try e.loadMem64(R9, R9, if (is_write) tlb_r_off else tlb_w_off);
        }
        try e.movRR(RCX, R8, true);
        try e.shiftImm(5, RCX, 12, true);
        try e.sibMem(0x3b, RCX, R9, 0, true);
        const rbad1 = try e.jcc(0x85);
        try e.sibMem(0x8b, RCX, R9, 8, true);
        try e.byte(0x58); // pop rax
        try e.aluRR(0x39, RCX, RAX, true);
        const rbad2 = try e.jcc(0x85);
        try e.movRR(R13, RAX, true);
        try e.movRR(R14, R8, true);
        try e.aluRI(4, R14, @bitCast(@as(i32, -4096)), true);
        try e.unary(3, R14, true);
        const rdone = try e.jmpRel32();
        e.patchRelTo(rbad1, e.pos);
        try e.byte(0x58); // pop rax
        e.patchRelTo(rbad2, e.pos);
        try e.movRR(R13, RAX, true);
        try e.movImm64(R14, 0x8000_0000_0000_0000);
        const rdone2 = try e.jmpRel32();
        e.patchRelTo(rfast, e.pos);
        const after_fast = e.pos;
        e.patchRelTo(rdone, after_fast);
        e.patchRelTo(rdone2, after_fast);
    }
    fn op2ToReg(e: *Emitter, reg: u8, slot_c: u8, s1: u8, s2: u8, mask: u64) EmitError!void {
        if (slot_c == ops.zr) {
            try e.movImm32(reg, 0);
            return;
        }
        if (s2 == 0 and mask == std.math.maxInt(u64) and s1 < 64) {
            try e.loadSlot(reg, slot_c, false);
            if (s1 != 0) {
                if (e.fl_native and have_bmi2) try e.shiftFlagless(4, reg, reg, s1, true) else try e.shiftImm(4, reg, s1, true);
            }
            return;
        }
        if (s1 == 32 and s2 > 0 and s2 <= 32) {
            const k: u8 = 32 - s2;
            if (mask == std.math.maxInt(u64)) {
                try e.loadSlotExt32(reg, slot_c, true);
                if (k != 0) {
                    if (e.fl_native and have_bmi2) try e.shiftFlagless(4, reg, reg, k, true) else try e.shiftImm(4, reg, k, true);
                }
                return;
            }
            const umask: u64 = @as(u64, 0xffff_ffff) << @intCast(k);
            if (mask == umask) {
                try e.loadSlotExt32(reg, slot_c, false);
                if (k != 0) {
                    if (e.fl_native and have_bmi2) try e.shiftFlagless(4, reg, reg, k, true) else try e.shiftImm(4, reg, k, true);
                }
                return;
            }
        }
        try e.loadSlot(reg, slot_c, false);
        if (s1 != 0) {
            if (e.fl_native and have_bmi2) try e.shiftFlagless(4, reg, reg, s1, true) else try e.shiftImm(4, reg, s1, true);
        }
        if (s2 != 0) {
            const asr = mask == std.math.maxInt(u64);
            if (e.fl_native and have_bmi2) {
                try e.shiftFlagless(if (asr) 7 else 5, reg, reg, s2, true);
                if (!asr) {
                    const sh6: u6 = if (s2 >= 64) 63 else @intCast(s2);
                    const lsr_mask: u64 = if (s2 >= 64) 0 else @as(u64, std.math.maxInt(u64)) >> sh6;
                    if (mask == lsr_mask) return;
                }
            } else {
                try e.shiftImm(7, reg, s2, true);
            }
        }
        if (mask != std.math.maxInt(u64)) {
            if (e.fl_native) try e.flushFlags();
            try e.movImm64(RCX, mask);
            try e.aluRR(0x21, reg, RCX, true);
        }
    }

    fn widthOf(h: H) EmitError!u8 {
        return switch (h) {
            .ldr8_i, .ldr8_w, .ldr8_r, .str8_i, .str8_w, .str8_r => 1,
            .ldr16_i, .ldr16_w, .ldr16_r, .str16_i, .str16_w, .str16_r => 2,
            .ldr32_i, .ldr32_w, .ldr32_r, .str32_i, .str32_w, .str32_r => 4,
            .ldr64_i, .ldr64_w, .ldr64_r, .str64_i, .str64_w, .str64_r => 8,
            else => error.UnsupportedOp,
        };
    }
    fn isLoad(h: H) bool {
        return switch (h) {
            .ldr8_i, .ldr16_i, .ldr32_i, .ldr64_i, .ldr8_w, .ldr16_w, .ldr32_w, .ldr64_w, .ldr8_r, .ldr16_r, .ldr32_r, .ldr64_r => true,
            else => false,
        };
    }
    fn isPostIndex(h: H) bool {
        return switch (h) {
            .ldr8_w, .ldr16_w, .ldr32_w, .ldr64_w, .str8_w, .str16_w, .str32_w, .str64_w => true,
            else => false,
        };
    }
    fn isRegOffset(h: H) bool {
        return switch (h) {
            .ldr8_r, .ldr16_r, .ldr32_r, .ldr64_r, .str8_r, .str16_r, .str32_r, .str64_r => true,
            else => false,
        };
    }
    fn addSubReg(e: *Emitter, sub: bool, dst: u8, src: u8, width64: bool) EmitError!void {
        try e.aluRR(if (sub) @as(u8, 0x29) else 0x01, dst, src, width64);
    }
    fn addSubMem(e: *Emitter, sub: bool, dst: u8, base: u8, disp: i32, width64: bool) EmitError!void {
        try e.aluRegMem(if (sub) @as(u8, 0x2b) else 0x03, dst, base, disp, width64);
    }
    fn addSubImm(e: *Emitter, sub: bool, dst: u8, cv: u64, w32: bool) EmitError!void {
        if (w32) {
            const raw: u32 = @truncate(if (sub) 0 -% cv else cv);
            try e.aluRI(0, dst, @bitCast(raw), false);
        } else {
            try e.addImm64(dst, if (sub) 0 -% cv else cv);
        }
    }
    fn logicReg(e: *Emitter, opc: u8, ext: u8, dst: u8, src: u8, width64: bool) EmitError!void {
        _ = ext;
        try e.aluRR(opc, dst, src, width64);
    }
    fn logicMem(e: *Emitter, opc_r: u8, dst: u8, base: u8, disp: i32, width64: bool) EmitError!void {
        try e.aluRegMem(opc_r, dst, base, disp, width64);
    }
    fn logicImm(e: *Emitter, opc_rr: u8, ext: u8, dst: u8, imm: u64, w32: bool, width64: bool) EmitError!void {
        _ = width64;
        if (w32) {
            try e.aluRI(ext, dst, @bitCast(@as(u32, @truncate(imm))), false);
        } else {
            const s: i64 = @bitCast(imm);
            if (s >= std.math.minInt(i32) and s <= std.math.maxInt(i32)) {
                try e.aluRI(ext, dst, @intCast(s), true);
            } else if (dst == RCX and e.rcx_pinned) {
                try e.movImm64(RAX, imm);
                try e.aluRR(opc_rr, dst, RAX, true);
            } else {
                if (e.rcx_pinned) try e.savePinnedRcx();
                try e.movImm64(RCX, imm);
                try e.aluRR(opc_rr, dst, RCX, true);
                if (e.rcx_pinned) try e.restorePinnedRcx();
            }
        }
    }
    fn isSide(h: H) bool {
        return h == .bcond_x or h == .cbz_x or h == .tbz_x;
    }

    fn emitLoopBack(e: *Emitter) EmitError!void {
        try e.emitLoopBackEx(true);
    }
    fn emitLoopBackEx(e: *Emitter, emit_jmp: bool) EmitError!void {
        if (e.fl_native and e.loop_flags_dead) {
            // Guest flags are dead at the loop header, so skip packing them
            // on the hot path; the budget-exit path does not need NZCV.
            if (!e.rip_rt) try e.movImm64(RCX, e.rt_addr);
            if (e.rip_rt) {
                try e.subRipImm64(left_off, @intCast(e.ninsn));
            } else {
                try e.subMemImm64(RCX, left_off, @intCast(e.ninsn));
            }
            const rj = try e.jcc(0x88);
            try e.addEdgePatch(rj, e.start_pc, 3, 0, @intCast(e.ninsn));
            e.fl_native = false;
        } else {
            try e.flushFlags();
            if (e.rip_rt) {
                try e.subRipImm64(left_off, @intCast(e.ninsn));
            } else {
                try e.movImm64(RAX, e.rt_addr);
                try e.subMemImm64(RAX, left_off, @intCast(e.ninsn));
            }
            const rj = try e.jcc(0x88);
            try e.addEdgePatch(rj, e.start_pc, 3, 0, @intCast(e.ninsn));
        }
        if (e.host_ptr_mode) {
            try e.emitConstFlush();
            var present = [_]bool{false} ** 32;
            for (e.pin_slots) |sl| {
                if (sl < 32) present[sl] = true;
            }
            // Store dropped slots that are not carried over into the head map.
            var i: usize = 0;
            while (i < e.pin_count) : (i += 1) {
                const sl = e.pin_slots[i];
                if (sl >= 32) continue;
                var in_head = false;
                for (e.head_slots) |hs| if (hs == sl) {
                    in_head = true;
                    break;
                };
                if (in_head) continue;
                if (e.pin_written[i] and (e.head_wo_mask & (@as(u32, 1) << @intCast(sl))) == 0) {
                    try e.rawStoreSlot(sl, pin_regs[i]);
                }
            }
            // Overlap slots present in both maps: move register-to-register
            // where possible instead of spill+reload.
            var cur = e.pin_slots;
            var done = [_]bool{false} ** 15;
            for (0..15) |ti| {
                const hs = e.head_slots[ti];
                if (hs >= 32) {
                    done[ti] = true;
                    continue;
                }
                const wo = (e.head_wo_mask & (@as(u32, 1) << @intCast(hs))) != 0;
                if (wo or !present[hs]) done[ti] = true;
            }
            while (true) {
                var progress = false;
                for (0..15) |ti| {
                    if (done[ti]) continue;
                    const hs = e.head_slots[ti];
                    var src: ?usize = null;
                    for (0..15) |jj| if (cur[jj] == hs) {
                        src = jj;
                        break;
                    };
                    if (src == null) {
                        done[ti] = true;
                        progress = true;
                        continue;
                    }
                    if (src.? == ti) {
                        done[ti] = true;
                        progress = true;
                        continue;
                    }
                    var needed = false;
                    const old_sl = cur[ti];
                    if (old_sl < 32) {
                        for (0..15) |k| {
                            if (!done[k] and k != ti and e.head_slots[k] == old_sl) {
                                needed = true;
                                break;
                            }
                        }
                    }
                    if (needed) continue;
                    try e.movRR(pin_regs[ti], pin_regs[src.?], true);
                    cur[src.?] = 255;
                    cur[ti] = hs;
                    done[ti] = true;
                    progress = true;
                }
                if (!progress) break;
            }
            // Remaining overlap moves are cycles: spill sources, then load.
            var has_cycle = false;
            for (done) |d| if (!d) {
                has_cycle = true;
                break;
            };
            if (has_cycle) {
                for (0..15) |ti| {
                    if (done[ti]) continue;
                    const hs = e.head_slots[ti];
                    var src: ?usize = null;
                    for (0..15) |jj| if (cur[jj] == hs) {
                        src = jj;
                        break;
                    };
                    if (src) |sj| {
                        if (e.pin_written[sj]) try e.rawStoreSlot(hs, pin_regs[sj]);
                    }
                }
                for (0..15) |ti| {
                    if (done[ti]) continue;
                    const hs = e.head_slots[ti];
                    try e.rawLoadSlot(pin_regs[ti], hs);
                    done[ti] = true;
                }
            }
            // Load incoming head slots not present in the tail mapping.
            for (0..15) |ti| {
                const hs = e.head_slots[ti];
                if (hs >= 32 or present[hs]) continue;
                if ((e.head_wo_mask & (@as(u32, 1) << @intCast(hs))) != 0) continue;
                try e.rawLoadSlot(pin_regs[ti], hs);
            }
        }
        if (emit_jmp) {
            const r = try e.jmpRel32();
            e.patchRelTo(r, e.loop_body_pos);
        }
    }
    const rt_cpu_off: i32 = @offsetOf(Runtime, "cpu_ptr");
    fn emitHelperGeneric(e: *Emitter, word: u32) EmitError!void {
        try e.emitConstFlush();
        try e.spillPins();
        try e.pushReg(RDI);
        try e.movRR(RSI, RDI, true); // arg2: x
        if (e.rip_rt) {
            try e.loadRip64(RDI, rt_cpu_off);
        } else {
            try e.movImm64(RAX, e.rt_addr);
            try e.loadMem64(RDI, RAX, rt_cpu_off);
        } // arg1: cpu
        try e.movImm32(RDX, word); // arg3: word
        try e.movImm64(RCX, e.op_pc); // arg4: pc
        try e.movImm64(RAX, @intFromPtr(&helperGeneric));
        try e.rex(false, 0, 0, RAX);
        try e.byte(0xff);
        try e.modrmRR(2, RAX); // call rax
        try e.popReg(RDI);
        try e.testSelf(RAX, false);
        const rj = try e.jcc(0x85); // jne slow
        try e.loadPins();
        e.hi_zero = 0;
        const rjdone = try e.jmpRel32();
        e.patchRelTo(rj, e.pos);
        try e.aluRI(7, RAX, 2, false); // cmp eax,2 (stop/done)
        const rjstop = try e.jcc(0x84); // je stop
        try e.movImm32(RAX, 4);
        try e.epilogue();
        e.patchRelTo(rjstop, e.pos);
        try e.movImm32(RAX, 0);
        try e.epilogue();
        e.patchRelTo(rjdone, e.pos);
    }
    fn emitGenericRegLoad(e: *Emitter, dst: u8, rt: u8, w32: bool) EmitError!void {
        if (rt == 31) {
            try e.movImm32(dst, 0);
        } else try e.loadSlot(dst, rt, w32);
    }
    fn emitGenericConstSlot(e: *Emitter, rt: u8, v: u64) EmitError!void {
        if (rt == 31) return;
        try e.emitImmToReg(RAX, v);
        try e.storeSlot(rt, RAX);
        e.clearConst(rt);
    }
    fn emitPtrFieldLoad(e: *Emitter, rt: u8, ptr_off: i32, field_off: i32) EmitError!void {
        if (rt == 31) return;
        try e.movImm64(RAX, e.rt_addr);
        try e.loadMem64(RAX, RAX, ptr_off);
        if (field_off != 0) {
            try e.loadMem64(RAX, RAX, field_off);
        } else {
            try e.loadMem64(RAX, RAX, 0);
        }
        try e.storeSlot(rt, RAX);
        e.clearConst(rt);
    }
    fn emitPtrFieldStore(e: *Emitter, rt: u8, ptr_off: i32, field_off: i32) EmitError!void {
        try e.emitGenericRegLoad(RAX, rt, false);
        try e.movImm64(RCX, e.rt_addr);
        try e.loadMem64(RCX, RCX, ptr_off);
        try e.storeHost(RCX, field_off, RAX, 8);
    }
    const rt_el1_off: i32 = @offsetOf(Runtime, "el1_ptr");
    const rt_tpidr_el1_off: i32 = @offsetOf(Runtime, "tpidr_el1_ptr");
    const rt_tpidrro_off: i32 = @offsetOf(Runtime, "tpidrro_ptr");
    const rt_cpacr_off: i32 = @offsetOf(Runtime, "cpacr_ptr");
    fn el1Off(e: *Emitter, comptime name: []const u8) i32 {
        _ = e;
        return @offsetOf(state.El1State, name);
    }
    fn idRegConstJit(crm: u32, op2: u32) u64 {
        if (crm == 4 and op2 == 0) return 0x0000_0000_0011_0011;
        if (crm == 5 and op2 == 0) return 6;
        if (crm == 7 and op2 == 0) return 0x0000_0000_0010_0025;
        if (crm == 7 and op2 == 1) return 1 << 20;
        return 0;
    }
    fn emitDcZva(e: *Emitter, rt: u8) EmitError!void {
        try e.emitGenericRegLoad(R8, rt, false);
        try e.aluRI(4, R8, -64, true);
        try e.memCheck(true, 64, false);
        try e.bytes(&.{ 0x66, 0x0f, 0xef, 0xc0 }); // pxor xmm0, xmm0
        try e.bytes(&.{ 0x41, 0x0f, 0x11, 0x00 }); // movups [r8], xmm0
        try e.bytes(&.{ 0x41, 0x0f, 0x11, 0x40, 16 });
        try e.bytes(&.{ 0x41, 0x0f, 0x11, 0x40, 32 });
        try e.bytes(&.{ 0x41, 0x0f, 0x11, 0x40, 48 });
    }
    fn emitEret(e: *Emitter) EmitError!void {
        // e = runtime.el1_ptr -> rcx
        try e.movImm64(RAX, e.rt_addr);
        try e.loadMem64(RCX, RAX, rt_el1_off);
        // spsr -> r8
        try e.loadMem64(R8, RCX, el1Off(e, "spsr_el1"));
        // NZCV slot33: preserve upper 28 bits of existing slot, insert spsr[31:28]
        try e.loadSlot(R9, 33, true);
        try e.movRR(RAX, R8, false);
        try e.aluRI(4, RAX, @bitCast(@as(u32, 0xf000_0000)), false);
        try e.movImm32(R10, 0x0fff_ffff);
        try e.aluRR(0x21, R9, R10, false);
        try e.aluRR(0x09, R9, RAX, false);
        try e.rawStoreSlot32(33, R9);
        // daif = (spsr >> 6) & 0xf
        try e.movRR(RAX, R8, false);
        try e.shiftImm(5, RAX, 6, false);
        try e.aluRI(4, RAX, 0xf, false);
        try e.storeHost(RCX, el1Off(e, "daif"), RAX, 4);
        // to_el = (spsr >> 2) & 3
        try e.movRR(RAX, R8, false);
        try e.shiftImm(5, RAX, 2, false);
        try e.aluRI(4, RAX, 3, false);
        try e.storeHost(RCX, el1Off(e, "current_el"), RAX, 4);
        // sp_el1 = old guest sp
        try e.loadSlot(R9, 31, false);
        try e.storeHost(RCX, el1Off(e, "sp_el1"), R9, 8);
        // if to_el == 0 or spsel (bit4) == 0: sp = sp_el0
        try e.testSelf(RAX, false);
        const rje = try e.jcc(0x84); // je to setsp
        try e.btImm(R8, 4, false);
        const rjnc = try e.jcc(0x83); // jnc to setsp
        const rjmp = try e.jmpRel32();
        e.patchRelTo(rje, e.pos);
        e.patchRelTo(rjnc, e.pos);
        try e.loadMem64(RAX, RCX, el1Off(e, "sp_el0"));
        try e.storeSlot(31, RAX);
        e.clearConst(31);
        e.patchRelTo(rjmp, e.pos);
        // redirect to elr_el1
        try e.loadMem64(RAX, RCX, el1Off(e, "elr_el1"));
        try e.storeSlot(32, RAX);
        try e.emitConstFlush();
        try e.exitCode(2);
    }
    fn emitGeneric(e: *Emitter, o: Op) EmitError!void {
        const w = o.aux();
        if (!genericSupported(w)) {
            if (!e.chain or e.jit == null) return error.UnsupportedOp;
            return e.emitHelperGeneric(w);
        }
        if (w == 0xd69f_03e0) return e.emitEret();
        const l = (w >> 21) & 1;
        const op0 = (w >> 19) & 3;
        const op1 = (w >> 16) & 7;
        const crn = (w >> 12) & 15;
        const crm = (w >> 8) & 15;
        const op2 = (w >> 5) & 7;
        const rt: u8 = @intCast(w & 31);
        if (op0 == 0) {
            if (l != 0) return error.UnsupportedOp;
            if (op1 == 3 and crn == 2) return; // hints
            if (op1 == 3 and crn == 3 and (op2 == 4 or op2 == 5 or op2 == 6)) return; // DSB/DMB/ISB
            if (op1 == 3 and crn == 4 and (op2 == 6 or op2 == 7)) {
                // MSR DAIFSet/Clr, imm4 in crm (u32 field; keep widths exact)
                try e.movImm64(RAX, e.rt_addr);
                try e.loadMem64(RAX, RAX, rt_el1_off);
                try e.movRegMem32(RCX, RAX, el1Off(e, "daif"));
                if (op2 == 6) {
                    try e.aluRI(1, RCX, @intCast(crm), false);
                } else {
                    try e.movImm32(R8, ~@as(u32, @intCast(crm)));
                    try e.aluRR(0x21, RCX, R8, false);
                }
                try e.storeHost(RAX, el1Off(e, "daif"), RCX, 4);
                return;
            }
            return error.UnsupportedOp;
        }
        if (op0 == 3) {
            if (l == 1) {
                // MRS
                if (op1 == 3 and crn == 0 and crm == 0 and op2 == 7) { try e.emitGenericConstSlot(rt, 4); return; }
                if (op1 == 3 and crn == 0 and crm == 0 and op2 == 1) { try e.emitGenericConstSlot(rt, 0x8444_c004); return; }
                if (op1 == 3 and crn == 14 and crm == 0 and op2 == 0) { try e.emitGenericConstSlot(rt, 1_000_000_000); return; }
                if (op1 == 3 and crn == 15 and crm == 0 and op2 == 3) { try e.emitPtrFieldLoad(rt, rt_tpidrro_off, 0); return; }
                if (op1 == 3 and crn == 13 and crm == 0 and op2 == 2) {
                    if (rt != 31) { try e.loadSlot(RAX, ops.tpidr_slot, false); try e.storeSlot(rt, RAX); e.clearConst(rt); }
                    return;
                }
                if (op1 == 3 and crn == 4 and crm == 2 and op2 == 0) { // NZCV
                    if (rt != 31) { try e.loadSlot(RAX, 33, true); try e.storeSlot(rt, RAX); e.clearConst(rt); }
                    return;
                }
                if (op1 == 3 and crn == 4 and crm == 2 and op2 == 1) { // DAIF
                    if (rt != 31) {
                        try e.movImm64(RAX, e.rt_addr);
                        try e.loadMem64(RAX, RAX, rt_el1_off);
                        try e.movRegMem32(RAX, RAX, el1Off(e, "daif"));
                        try e.shiftImm(4, RAX, 6, false);
                        try e.storeSlot(rt, RAX);
                        e.clearConst(rt);
                    }
                    return;
                }
                if (op1 == 0 and crn == 15) {
                    if (crm == 1 and op2 == 0) {
                        try e.emitPtrFieldLoad(rt, rt_el1_off, el1Off(e, "sp_el0"));
                    } else {
                        try e.emitGenericConstSlot(rt, idRegConstJit(crm, op2));
                    }
                    return;
                }
                if (op1 == 0 and crn == 1 and crm == 0 and op2 == 0) { try e.emitPtrFieldLoad(rt, rt_el1_off, el1Off(e, "sctlr_el1")); return; }
                if (op1 == 0 and crn == 2 and crm == 0 and op2 == 0) { try e.emitPtrFieldLoad(rt, rt_el1_off, el1Off(e, "ttbr0_el1")); return; }
                if (op1 == 0 and crn == 2 and crm == 0 and op2 == 1) { try e.emitPtrFieldLoad(rt, rt_el1_off, el1Off(e, "ttbr1_el1")); return; }
                if (op1 == 0 and crn == 2 and crm == 0 and op2 == 2) { try e.emitPtrFieldLoad(rt, rt_el1_off, el1Off(e, "tcr_el1")); return; }
                if (op1 == 0 and crn == 12 and crm == 0 and op2 == 0) { try e.emitPtrFieldLoad(rt, rt_el1_off, el1Off(e, "vbar_el1")); return; }
                if (op1 == 0 and crn == 4 and crm == 0 and op2 == 0) { try e.emitPtrFieldLoad(rt, rt_el1_off, el1Off(e, "spsr_el1")); return; }
                if (op1 == 0 and crn == 4 and crm == 0 and op2 == 1) { try e.emitPtrFieldLoad(rt, rt_el1_off, el1Off(e, "elr_el1")); return; }
                if (op1 == 0 and crn == 10 and crm == 2 and op2 == 0) { try e.emitPtrFieldLoad(rt, rt_el1_off, el1Off(e, "mair_el1")); return; }
                if (op1 == 0 and crn == 13 and crm == 0 and op2 == 4) { try e.emitPtrFieldLoad(rt, rt_tpidr_el1_off, 0); return; }
                if (op1 == 0 and crn == 1 and crm == 0 and op2 == 2) { try e.emitPtrFieldLoad(rt, rt_cpacr_off, 0); return; }
                if (op1 == 0 and crn == 4 and crm == 1 and op2 == 1) {
                    if (rt != 31) { try e.loadSlot(RAX, 31, false); try e.storeSlot(rt, RAX); e.clearConst(rt); }
                    return;
                }
                if (op1 == 0 and crn == 4 and crm == 2 and op2 == 2) {
                    if (rt != 31) {
                        try e.movImm64(RAX, e.rt_addr);
                        try e.loadMem64(RAX, RAX, rt_el1_off);
                        try e.loadMem64(RAX, RAX, el1Off(e, "current_el"));
                        try e.shiftImm(4, RAX, 2, false);
                        try e.storeSlot(rt, RAX);
                        e.clearConst(rt);
                    }
                    return;
                }
                return error.UnsupportedOp;
            } else {
                // MSR register
                if (op1 == 3 and crn == 15 and crm == 0 and op2 == 3) { try e.emitPtrFieldStore(rt, rt_tpidrro_off, 0); return; }
                if (op1 == 3 and crn == 13 and crm == 0 and op2 == 2) {
                    try e.emitGenericRegLoad(RAX, rt, false);
                    try e.storeSlot(ops.tpidr_slot, RAX);
                    e.clearConst(ops.tpidr_slot);
                    return;
                }
                if (op1 == 3 and crn == 4 and crm == 2 and op2 == 0) { // NZCV
                    try e.emitGenericRegLoad(RAX, rt, true);
                    try e.aluRI(4, RAX, @bitCast(@as(u32, 0xf000_0000)), false);
                    try e.rawStoreSlot32(33, RAX);
                    return;
                }
                if (op1 == 3 and crn == 4 and crm == 2 and op2 == 1) { // DAIF
                    try e.emitGenericRegLoad(RAX, rt, false);
                    try e.shiftImm(5, RAX, 6, false);
                    try e.aluRI(4, RAX, 0xf, false);
                    try e.movImm64(RCX, e.rt_addr);
                    try e.loadMem64(RCX, RCX, rt_el1_off);
                    try e.storeHost(RCX, el1Off(e, "daif"), RAX, 4);
                    return;
                }
                if (op1 == 0 and crn == 15) {
                    if (crm == 1 and op2 == 0) {
                        try e.emitPtrFieldStore(rt, rt_el1_off, el1Off(e, "sp_el0"));
                    }
                    return;
                }
                if (op1 == 0 and crn == 1 and crm == 0 and op2 == 0) { try e.emitPtrFieldStore(rt, rt_el1_off, el1Off(e, "sctlr_el1")); return; }
                if (op1 == 0 and crn == 2 and crm == 0 and op2 == 0) { try e.emitPtrFieldStore(rt, rt_el1_off, el1Off(e, "ttbr0_el1")); return; }
                if (op1 == 0 and crn == 2 and crm == 0 and op2 == 1) { try e.emitPtrFieldStore(rt, rt_el1_off, el1Off(e, "ttbr1_el1")); return; }
                if (op1 == 0 and crn == 2 and crm == 0 and op2 == 2) { try e.emitPtrFieldStore(rt, rt_el1_off, el1Off(e, "tcr_el1")); return; }
                if (op1 == 0 and crn == 12 and crm == 0 and op2 == 0) { try e.emitPtrFieldStore(rt, rt_el1_off, el1Off(e, "vbar_el1")); return; }
                if (op1 == 0 and crn == 4 and crm == 0 and op2 == 0) { try e.emitPtrFieldStore(rt, rt_el1_off, el1Off(e, "spsr_el1")); return; }
                if (op1 == 0 and crn == 4 and crm == 0 and op2 == 1) { try e.emitPtrFieldStore(rt, rt_el1_off, el1Off(e, "elr_el1")); return; }
                if (op1 == 0 and crn == 10 and crm == 2 and op2 == 0) { try e.emitPtrFieldStore(rt, rt_el1_off, el1Off(e, "mair_el1")); return; }
                if (op1 == 0 and crn == 13 and crm == 0 and op2 == 4) { try e.emitPtrFieldStore(rt, rt_tpidr_el1_off, 0); return; }
                if (op1 == 0 and crn == 1 and crm == 0 and op2 == 2) { try e.emitPtrFieldStore(rt, rt_cpacr_off, 0); return; }
                if (op1 == 0 and crn == 4 and crm == 1 and op2 == 1) {
                    try e.emitGenericRegLoad(RAX, rt, false);
                    try e.storeSlot(31, RAX);
                    try e.movImm64(RCX, e.rt_addr);
                    try e.loadMem64(RCX, RCX, rt_el1_off);
                    try e.storeHost(RCX, el1Off(e, "sp_el1"), RAX, 8);
                    return;
                }
                return error.UnsupportedOp;
            }
        }
        if (op0 == 1 and l == 0) {
            if (op1 == 3 and crn == 7 and crm == 4 and op2 == 1) { try e.emitDcZva(rt); return; }
            return error.UnsupportedOp;
        }
        return error.UnsupportedOp;
    }

    fn tryEmitAddRrLea(e: *Emitter, o: Op, w32: bool, width64: bool, sub: bool) EmitError!bool {
        const dst = e.pinReg(o.a) orelse return false;
        if (!e.fl_native and (o.a == o.b or o.a == o.c) and !e.constValid(o.a)) {
            // Host flags are dead; a plain two-operand ADD/SUB avoids AGU
            // pressure and code size from three-operand LEA.
            return false;
        }
        const Val = union(enum) { reg: u8, imm: u64, mem: u8 };
        const getVal = struct {
            fn f(em: *Emitter, slot: u8, dst_reg: u8, dst_slot: u8) Val {
                if (slot == ops.zr) return .{ .imm = 0 };
                if (slot == dst_slot) {
                    if (em.constValid(slot)) return .{ .imm = em.const_val[slot] };
                    return .{ .reg = dst_reg };
                }
                if (em.constValid(slot)) return .{ .imm = em.const_val[slot] };
                if (em.pinReg(slot)) |pr| return .{ .reg = pr };
                return .{ .mem = slot };
            }
        }.f;
        const vb = getVal(e, o.b, dst, o.a);
        const vc = getVal(e, o.c, dst, o.a);
        const fitImm = struct {
            fn f(cv: u64, is32: bool) ?i32 {
                const s32: i32 = @bitCast(@as(u32, @truncate(cv)));
                if (is32) return s32;
                const sext: u64 = @bitCast(@as(i64, s32));
                if (cv == sext) return s32;
                return null;
            }
        }.f;
        if (!sub) {
            switch (vb) {
                .reg => |r1| switch (vc) {
                    .reg => |r2| {
                        try e.leaAddScaled(dst, r1, r2, 0, width64);
                        return true;
                    },
                    .imm => |cv| {
                        if (fitImm(cv, w32)) |s32| {
                            try e.leaBaseDispW(dst, r1, s32, width64);
                            return true;
                        }
                        return false;
                    },
                    .mem => return false,
                },
                .imm => |cv1| switch (vc) {
                    .reg => |r2| {
                        if (fitImm(cv1, w32)) |s32| {
                            try e.leaBaseDispW(dst, r2, s32, width64);
                            return true;
                        }
                        return false;
                    },
                    .imm => |cv2| {
                        const sum: u64 = if (w32) @as(u64, @as(u32, @truncate(cv1)) +% @as(u32, @truncate(cv2))) else cv1 +% cv2;
                        try e.emitImmToReg(dst, sum);
                        return true;
                    },
                    .mem => return false,
                },
                .mem => return false,
            }
        } else {
            switch (vb) {
                .reg => |r1| switch (vc) {
                    .imm => |cv| {
                        const neg: u64 = if (w32) @as(u64, 0 -% @as(u32, @truncate(cv))) else 0 -% cv;
                        if (fitImm(neg, w32)) |s32| {
                            try e.leaBaseDispW(dst, r1, s32, width64);
                            return true;
                        }
                        return false;
                    },
                    else => return false,
                },
                .imm => |cv1| switch (vc) {
                    .imm => |cv2| {
                        const diff: u64 = if (w32) @as(u64, @as(u32, @truncate(cv1)) -% @as(u32, @truncate(cv2))) else cv1 -% cv2;
                        try e.emitImmToReg(dst, diff);
                        return true;
                    },
                    else => return false,
                },
                .mem => return false,
            }
        }
    }
    fn flagsLiveAfter(e: *Emitter) bool {
        var i = e.cur_k + 1;
        while (i < e.ops_slice.len) : (i += 1) {
            const h = e.ops_slice[i].h;
            switch (h) {
                .nop, .movi => continue,
                .adds_i, .adds_rr, .addsubs_r, .ands_i, .ands_r => return false,
                .ccmp, .adc, .csel, .bcond, .bcond_x, .generic, .cbz, .cbz_x, .tbz, .tbz_x, .br, .blr, .bl, .bl_f, .b, .b_f, .goto => return true,
                else => {
                    if (isMemKind(h) and !e.host_ptr_mode) return true;
                    continue;
                },
            }
        }
        return true;
    }
    fn emitOp(e: *Emitter, o: Op) EmitError!void {
        e.op_keep_const = false;
        if (e.fl_native) {
            const keep = switch (o.h) {
                .nop, .movi => true,
                .adds_i, .adds_rr, .addsubs_r, .ands_i, .ands_r, .ccmp, .csel, .adc, .bcond, .bcond_x => true,
                .add_rr, .add_i, .addsub_r => true, // handlers preserve flags via LEA or flush
                else => false,
            };
            if (!keep) {
                const force_flush = switch (o.h) {
                    .generic, .cbz, .cbz_x, .tbz, .tbz_x, .br, .blr, .bl, .bl_f, .b, .b_f, .goto => true,
                    else => false,
                };
                const may_exit = isMemKind(o.h) and !e.host_ptr_mode;
                const live = force_flush or may_exit or e.flagsLiveAfter();
                if (may_exit) {
                    e.mem_suspend_flags = true;
                } else if (!live) e.fl_native = false else try e.flushFlags();
            }
        }
        try e.emitOpInner(o);
        if (e.mem_suspend_flags) {
            e.mem_suspend_flags = false;
            try e.restoreFlagsXmm15();
        }
        e.updateHiZero(o);
        if (o.h != .movi and o.h != .movk and !e.op_keep_const) e.invalidateDests(o);
    }
    fn updateHiZero(e: *Emitter, o: Op) void {
        switch (o.h) {
            .nop, .b_f, .goto, .b, .bcond, .bcond_x, .cbz, .cbz_x, .tbz, .tbz_x => {},
            .movi, .movk => e.setHiZero(o.a, false),
            .mov => {
                if (e.op_keep_const) {
                    e.setHiZero(o.a, false);
                } else if (o.imm == 0xffff_ffff) {
                    e.setHiZero(o.a, true);
                } else if (o.imm == std.math.maxInt(u64) and e.hiZero(o.b)) {
                    e.setHiZero(o.a, true);
                } else e.setHiZero(o.a, false);
            },
            .add_rr, .addsub_r => e.setHiZero(o.a, (o.g & 8) != 0),
            .add_i => e.setHiZero(o.a, o.d == 32),
            .adds_i => if (o.f != 0) e.setHiZero(o.a, o.d == 32),
            .adds_rr, .addsubs_r => if ((o.g >> 1) & 1 != 0) e.setHiZero(o.a, (o.g & 8) != 0),
            .logic_i => e.setHiZero(o.a, o.d == 32),
            .ands_i => if (o.f != 0) e.setHiZero(o.a, o.d == 32),
            .logic_r, .logic_ror => e.setHiZero(o.a, (o.g & 8) != 0),
            .ands_r => if ((o.g >> 1) & 1 != 0) e.setHiZero(o.a, (o.g & 8) != 0),
            .madd => e.setHiZero(o.a, o.f == 32),
            .maddl, .umulh, .smulh, .bfm, .sbfm, .ubfm, .lslv, .lsrv, .asrv, .rorv => e.setHiZero(o.a, false),
            .extr => e.setHiZero(o.a, o.e == 32),
            .csel => e.setHiZero(o.a, ((o.imm >> 18) & 1) != 0),
            .rev1 => e.setHiZero(o.a, o.e == 32),
            .adc => if ((o.g & 4) != 0) e.setHiZero(o.a, (o.g & 8) != 0),
            .ccmp => {},
            .ldr8_i, .ldr16_i, .ldr32_i, .ldr8_r, .ldr16_r, .ldr32_r => if (o.a != ops.zr) e.setHiZero(o.a, true),
            .ldr64_i, .ldr64_r => if (o.a != ops.zr) e.setHiZero(o.a, false),
            .ldr8_w, .ldr16_w, .ldr32_w => {
                if (o.a != ops.zr) e.setHiZero(o.a, true);
                e.setHiZero(o.b, false);
            },
            .ldr64_w => {
                if (o.a != ops.zr) e.setHiZero(o.a, false);
                e.setHiZero(o.b, false);
            },
            .ldp32 => {
                if (o.a != ops.zr) e.setHiZero(o.a, o.d == 0);
                if (o.c != ops.zr) e.setHiZero(o.c, o.d == 0);
            },
            .ldp64 => {
                if (o.a != ops.zr) e.setHiZero(o.a, false);
                if (o.c != ops.zr) e.setHiZero(o.c, false);
            },
            .ldp32_w, .ldp64_w => {
                if (o.a != ops.zr) e.setHiZero(o.a, false);
                if (o.c != ops.zr) e.setHiZero(o.c, false);
                e.setHiZero(o.b, false);
            },
            .str8_w, .str16_w, .str32_w, .str64_w, .stp32_w, .stp64_w => e.setHiZero(o.b, false),
            .bl, .bl_f, .blr => e.setHiZero(30, false),
            .generic => {
                const w = o.aux();
                if (w == 0xd69f_03e0) {
                    e.setHiZero(31, false);
                } else {
                    const rt: u8 = @intCast(w & 31);
                    if (genericWritesGpr(w) and rt < 31) e.setHiZero(rt, false);
                }
            },
            else => e.hi_zero = 0,
        }
    }
    fn emitOpInner(e: *Emitter, o: Op) EmitError!void {
        switch (o.h) {
            .nop => {},
            .movi => {
                e.setConst(o.a, o.imm);
            },
            .movk => {
                const lane: u64 = @as(u64, o.e) | (@as(u64, o.f) << 8);
                const val: u64 = lane << @intCast(o.d);
                if (e.constValid(o.a)) {
                    const nv = (e.const_val[o.a] & o.imm) | val;
                    e.setConst(o.a, nv);
                } else if (o.imm <= 0xffff_ffff) {
                    const mask32: u32 = @truncate(o.imm);
                    const val32: u32 = @truncate(val);
                    if (e.pinReg(o.a)) |dst| {
                        try e.aluRI(4, dst, @bitCast(mask32), false);
                        try e.aluRI(1, dst, @bitCast(val32), false);
                    } else {
                        try e.loadSlot(RAX, o.a, true);
                        try e.aluRI(4, RAX, @bitCast(mask32), false);
                        try e.aluRI(1, RAX, @bitCast(val32), false);
                        try e.storeSlot(o.a, RAX);
                    }
                } else if (e.pinReg(o.a)) |dst| {
                    try e.emitImmToReg(RCX, o.imm);
                    try e.aluRR(0x21, dst, RCX, true);
                    try e.emitImmToReg(RCX, val);
                    try e.aluRR(0x09, dst, RCX, true);
                } else {
                    try e.loadSlot(RAX, o.a, false);
                    try e.emitImmToReg(RCX, o.imm);
                    try e.aluRR(0x21, RAX, RCX, true);
                    try e.emitImmToReg(RCX, val);
                    try e.aluRR(0x09, RAX, RCX, true);
                    try e.storeSlot(o.a, RAX);
                }
            },
            .mov => {
                const w32 = o.imm == 0xffff_ffff;
                const all64 = o.imm == std.math.maxInt(u64);
                const src_const: ?u64 = if (e.constValid(o.b)) e.const_val[o.b] else null;
                const src_pin: ?u8 = e.pinReg(o.b);
                const dst_pin: ?u8 = e.pinReg(o.a);
                if (src_const) |v| {
                    const nv = if (all64) v else if (w32) @as(u64, @truncate(v)) else v & o.imm;
                    e.setConst(o.a, nv);
                    e.op_keep_const = true;
                    return;
                }
                if ((all64 or w32) and src_pin != null and dst_pin != null) {
                    if (dst_pin.? != src_pin.? or w32) try e.movRR(dst_pin.?, src_pin.?, !w32);
                    return;
                }
                if (all64 or w32) {
                    if (dst_pin) |dst| {
                        try e.loadSlot(dst, o.b, w32);
                    } else if (all64 and src_pin != null) {
                        try e.rawStoreSlot(o.a, src_pin.?);
                    } else {
                        try e.loadSlot(RAX, o.b, w32);
                        try e.storeSlot(o.a, RAX);
                    }
                } else {
                    if (dst_pin) |dst| {
                        try e.loadSlot(dst, o.b, false);
                        try e.movImm64(RCX, o.imm);
                        try e.aluRR(0x21, dst, RCX, true);
                    } else {
                        try e.loadSlot(RAX, o.b, false);
                        try e.movImm64(RCX, o.imm);
                        try e.aluRR(0x21, RAX, RCX, true);
                        try e.storeSlot(o.a, RAX);
                    }
                }
            },
            .add_i => {
                const w32 = o.d == 32;
                if (e.fl_native) {
                    if (e.pinReg(o.a)) |dst| {
                        if (!e.constValid(o.a)) {
                            if (o.a == o.b) {
                                if (w32) {
                                    const imm32: i32 = @bitCast(@as(u32, @truncate(o.imm)));
                                    try e.leaBaseDispW(dst, dst, imm32, false);
                                    return;
                                } else {
                                    const s32: i32 = @bitCast(@as(u32, @truncate(o.imm)));
                                    const sext: u64 = @bitCast(@as(i64, s32));
                                    if (o.imm == sext) {
                                        try e.leaBaseDispW(dst, dst, s32, true);
                                        return;
                                    }
                                }
                            } else if (!e.constValid(o.b) and e.pinReg(o.b) != null) {
                                const pb = e.pinReg(o.b).?;
                                if (w32) {
                                    const imm32: i32 = @bitCast(@as(u32, @truncate(o.imm)));
                                    try e.leaBaseDispW(dst, pb, imm32, false);
                                    return;
                                } else {
                                    const s32: i32 = @bitCast(@as(u32, @truncate(o.imm)));
                                    const sext: u64 = @bitCast(@as(i64, s32));
                                    if (o.imm == sext) {
                                        try e.leaBaseDispW(dst, pb, s32, true);
                                        return;
                                    }
                                }
                            }
                        }
                    }
                    try e.flushFlags();
                }
                if (e.pinReg(o.a)) |dst| {
                    if (e.constValid(o.a) and o.a == o.b) {
                        try e.emitImmToReg(dst, e.const_val[o.a]);
                        e.clearConst(o.a);
                    }
                    if (o.a == o.b) {
                        if (w32) {
                            try e.aluRI(0, dst, @bitCast(@as(u32, @truncate(o.imm))), false);
                        } else try e.addImm64(dst, o.imm);
                    } else {
                        try e.loadSlot(dst, o.b, w32);
                        if (w32) {
                            try e.aluRI(0, dst, @bitCast(@as(u32, @truncate(o.imm))), false);
                        } else try e.addImm64(dst, o.imm);
                    }
                    return;
                }
                if (o.a == o.b and !e.constValid(o.a)) {
                    const s32: i32 = @bitCast(@as(u32, @truncate(o.imm)));
                    const sext: u64 = @bitCast(@as(i64, s32));
                    if (!w32 and o.imm == sext) {
                        try e.addMemImm64(RDI, @as(i32, o.a) * 8, s32);
                        return;
                    }
                    if (w32) {
                        try e.aluMemImm(0, RDI, @as(i32, o.a) * 8, @bitCast(@as(u32, @truncate(o.imm))), false);
                        try e.storeZeroHigh(o.a);
                        return;
                    }
                }
                try e.loadSlot(RAX, o.b, w32);
                if (w32) {
                    const imm32: u32 = @truncate(o.imm);
                    try e.aluRI(0, RAX, @bitCast(imm32), false);
                } else try e.addImm64(RAX, o.imm);
                try e.storeSlot(o.a, RAX);
            },
            .add_rr => {
                const w32 = o.g & 8 != 0;
                const width64 = !w32;
                const sub = o.g & 1 != 0;
                if (try e.tryEmitAddRrLea(o, w32, width64, sub)) return;
                if (e.fl_native) try e.flushFlags();
                if (e.constValid(o.a) and (o.a == o.b or o.a == o.c)) if (e.pinReg(o.a)) |pa| {
                    try e.emitImmToReg(pa, e.const_val[o.a]);
                    e.clearConst(o.a);
                };
                const c_const: ?u64 = if (e.constValid(o.c)) e.const_val[o.c] else null;
                const pc: ?u8 = if (c_const != null) null else e.pinReg(o.c);
                if (e.pinReg(o.a)) |dst| {
                    if (o.a == o.b) {
                        if (pc) |pr| {
                            try e.addSubReg(sub, dst, pr, width64);
                        } else if (c_const) |cv0| {
                            try e.addSubImm(sub, dst, if (w32) @truncate(cv0) else cv0, w32);
                        } else {
                            try e.addSubMem(sub, dst, RDI, @as(i32, o.c) * 8, width64);
                        }
                    } else if (o.a == o.c) {
                        // result = b +/- old_a (old_a in dst)
                        if (!sub) {
                            if (e.constValid(o.b)) {
                                try e.addSubImm(false, dst, if (w32) @truncate(e.const_val[o.b]) else e.const_val[o.b], w32);
                            } else if (e.pinReg(o.b)) |pb| {
                                try e.addSubReg(false, dst, pb, width64);
                            } else {
                                try e.addSubMem(false, dst, RDI, @as(i32, o.b) * 8, width64);
                            }
                        } else {
                            // dst = b - old_a = b + (-old_a)
                            try e.unary(3, dst, width64);
                            if (e.constValid(o.b)) {
                                try e.addSubImm(false, dst, if (w32) @truncate(e.const_val[o.b]) else e.const_val[o.b], w32);
                            } else if (e.pinReg(o.b)) |pb| {
                                try e.addSubReg(false, dst, pb, width64);
                            } else {
                                try e.addSubMem(false, dst, RDI, @as(i32, o.b) * 8, width64);
                            }
                        }
                    } else if (!sub and pc != null and !e.constValid(o.b) and e.pinReg(o.b) != null) {
                        try e.leaAddScaled(dst, e.pinReg(o.b).?, pc.?, 0, width64);
                    } else {
                        try e.loadSlot(dst, o.b, w32);
                        if (pc) |pr| {
                            try e.addSubReg(sub, dst, pr, width64);
                        } else if (c_const) |cv0| {
                            try e.addSubImm(sub, dst, if (w32) @truncate(cv0) else cv0, w32);
                        } else {
                            try e.addSubMem(sub, dst, RDI, @as(i32, o.c) * 8, width64);
                        }
                    }
                    return;
                }
                if (!sub and pc != null and !e.constValid(o.b) and e.pinReg(o.b) != null) {
                    try e.leaAddScaled(RAX, e.pinReg(o.b).?, pc.?, 0, width64);
                    try e.storeSlot(o.a, RAX);
                    return;
                }
                // Unpinned destination: use memory operand RMW or rax.
                if (false and o.a == o.b and !e.constValid(o.a)) {
                    const disp: i32 = @as(i32, o.a) * 8;
                    if (!w32) {
                        if (c_const) |cv| {
                            const addend = if (sub) 0 -% cv else cv;
                            const s32: i32 = @bitCast(@as(u32, @truncate(addend)));
                            const sext: u64 = @bitCast(@as(i64, s32));
                            if (addend == sext) {
                                try e.addMemImm64(RDI, disp, s32);
                                return;
                            }
                        } else if (pc) |pr| {
                            try e.aluMemReg(if (sub) @as(u8, 0x29) else 0x01, RDI, disp, pr, true);
                            return;
                        } else {
                            try e.loadSlot(RCX, o.c, false);
                            try e.aluMemReg(if (sub) @as(u8, 0x29) else 0x01, RDI, disp, RCX, true);
                            return;
                        }
                    } else {
                        const sub_ext: u8 = if (sub) 5 else 0;
                        if (c_const) |cv| {
                            try e.aluMemImm(sub_ext, RDI, disp, @bitCast(@as(u32, @truncate(cv))), false);
                            if (!e.hiZero(o.a)) try e.storeZeroHigh(o.a);
                            e.setHiZero(o.a, true);
                            return;
                        } else if (pc) |pr| {
                            try e.aluMemReg(if (sub) @as(u8, 0x29) else 0x01, RDI, disp, pr, false);
                            if (!e.hiZero(o.a)) try e.storeZeroHigh(o.a);
                            e.setHiZero(o.a, true);
                            return;
                        } else {
                            try e.loadSlot(RCX, o.c, true);
                            try e.aluMemReg(if (sub) @as(u8, 0x29) else 0x01, RDI, disp, RCX, false);
                            if (!e.hiZero(o.a)) try e.storeZeroHigh(o.a);
                            e.setHiZero(o.a, true);
                            return;
                        }
                    }
                }
                try e.loadSlot(RAX, o.b, w32);
                if (pc) |pr| {
                    try e.addSubReg(sub, RAX, pr, width64);
                } else if (c_const) |cv0| {
                    try e.addSubImm(sub, RAX, if (w32) @truncate(cv0) else cv0, w32);
                } else {
                    try e.addSubMem(sub, RAX, RDI, @as(i32, o.c) * 8, width64);
                }
                try e.storeSlot(o.a, RAX);
            },
            .adds_i => {
                const cw = o.d;
                try e.loadSlot(RAX, o.b, false);
                if (cw == 32) try e.shiftImm(4, RAX, 32, true);
                if (o.e != 0) {
                    // SUBS/CMP immediate: o.imm = ~B, so B = ~o.imm.
                    try e.movImm64(RCX, ~o.imm);
                    try e.aluRR(0x29, RAX, RCX, true); // sub rax, rcx
                } else {
                    try e.movImm64(RCX, o.imm);
                    try e.aluRR(0x01, RAX, RCX, true);
                    try e.byte(0xf5); // cmc: CF=carry -> CF=!ARM_C
                }
                if (!have_bmi2) try e.popFlags(R8);
                if (cw == 32) {
                    if (have_bmi2) {
                        try e.rorxReg(RAX, RAX, 32, true);
                        try e.movRR(RAX, RAX, false); // zero high32 (flag-preserving)
                    } else try e.shiftImm(5, RAX, 32, true);
                }
                if (o.f != 0) try e.storeSlot(o.a, RAX);
                if (have_bmi2) e.fl_native = true else try e.materializeNzcv(R8);
            },
            .adds_rr => {
                const cw: u8 = @intCast((o.g & 8) << 2);
                const sub = o.g & 1 != 0;
                try e.loadSlot(RAX, o.b, false);
                if (cw == 32) try e.shiftImm(4, RAX, 32, true);
                if (cw == 0 and (o.c == ops.zr or e.constValid(o.c))) {
                    const cv: u64 = if (o.c == ops.zr) 0 else e.const_val[o.c];
                    if (sub) {
                        const s32: i32 = @bitCast(@as(u32, @truncate(cv)));
                        const sext: u64 = @bitCast(@as(i64, s32));
                        if (cv == sext) {
                            try e.aluRI(5, RAX, s32, true); // sub rax, imm32
                        } else {
                            if (e.rcx_pinned) try e.savePinnedRcx();
                            try e.movImm64(RCX, cv);
                            try e.aluRR(0x29, RAX, RCX, true);
                            if (e.rcx_pinned) try e.restorePinnedRcx();
                        }
                    } else {
                        try e.addSubImm(false, RAX, cv, false);
                    }
                } else if (cw == 0 and !e.constValid(o.c) and o.c != ops.zr) {
                    if (e.pinReg(o.c)) |pr| {
                        try e.aluRR(if (sub) @as(u8, 0x29) else 0x01, RAX, pr, true);
                    } else {
                        try e.addSubMem(sub, RAX, RDI, @as(i32, o.c) * 8, true);
                    }
                } else {
                    try e.loadSlot(RCX, o.c, false);
                    if (cw == 32) try e.shiftImm(4, RCX, 32, true);
                    if (sub) {
                        try e.aluRR(0x29, RAX, RCX, true); // sub rax, rcx
                    } else {
                        try e.aluRR(0x01, RAX, RCX, true);
                    }
                }
                if (!sub) try e.byte(0xf5); // cmc: CF=carry -> CF=!ARM_C
                if (!have_bmi2) try e.popFlags(R8);
                if (cw == 32) {
                    if (have_bmi2) try e.rorxReg(RAX, RAX, 32, true) else try e.shiftImm(5, RAX, 32, true);
                }
                if ((o.g >> 1) & 1 != 0) try e.storeSlot(o.a, RAX);
                if (have_bmi2) e.fl_native = true else try e.materializeNzcv(R8);
            },
            .addsub_r => {
                const w32 = o.g & 8 != 0;
                const width64 = !w32;
                const inv = o.g & 1 != 0;
                const simple = o.e == 0 and o.imm == std.math.maxInt(u64) and o.d <= 3;
                if (e.fl_native and (inv or !simple or !have_bmi2)) try e.flushFlags();
                if (simple) {
                    const sc: u2 = @intCast(o.d);
                    if (e.pinReg(o.a)) |pa| {
                        if (e.constValid(o.a) and (o.a == o.b or o.a == o.c)) {
                            try e.emitImmToReg(pa, e.const_val[o.a]);
                            e.clearConst(o.a);
                        }
                    }
                    const pb = if (e.constValid(o.b) or o.b == ops.zr) null else e.pinReg(o.b);
                    const pcv = if (e.constValid(o.c) or o.c == ops.zr) null else e.pinReg(o.c);
                    if (!inv) {
                        // result = b + (c << d), directly via LEA.
                        if (e.pinReg(o.a)) |dst| {
                            if (o.a == o.b) {
                                if (pcv) |pc| {
                                    try e.leaAddScaled(dst, dst, pc, sc, width64);
                                } else if (o.c == ops.zr) {
                                    // no-op
                                } else {
                                    try e.loadSlot(RAX, o.c, false);
                                    try e.leaAddScaled(dst, dst, RAX, sc, width64);
                                }
                            } else if (o.a == o.c) {
                                if (pb) |pbp| {
                                    try e.leaAddScaled(dst, pbp, dst, sc, width64);
                                } else if (o.b == ops.zr) {
                                    try e.shiftImm(4, dst, o.d, width64);
                                } else {
                                    try e.loadSlot(RAX, o.b, w32);
                                    try e.leaAddScaled(dst, RAX, dst, sc, width64);
                                }
                            } else {
                                if (pb) |pbp| {
                                    if (pcv) |pc| {
                                        try e.leaAddScaled(dst, pbp, pc, sc, width64);
                                    } else if (o.c == ops.zr) {
                                        try e.loadSlot(dst, o.b, w32);
                                    } else {
                                        try e.loadSlot(RAX, o.c, false);
                                        try e.leaAddScaled(dst, pbp, RAX, sc, width64);
                                    }
                                } else if (pcv) |pc| {
                                    if (o.b == ops.zr) {
                                        if (o.d == 1) {
                                            try e.leaAddScaled(dst, pc, pc, 0, width64);
                                        } else {
                                            try e.movRR(dst, pc, width64);
                                            if (o.d > 0) { if (e.fl_native and have_bmi2) try e.shiftFlagless(4, dst, dst, o.d, width64) else try e.shiftImm(4, dst, o.d, width64); }
                                        }
                                    } else {
                                        try e.loadSlot(dst, o.b, w32);
                                        try e.leaAddScaled(dst, dst, pc, sc, width64);
                                    }
                                } else {
                                    if (o.b == ops.zr) {
                                        if (o.c == ops.zr) {
                                            try e.movImm32(RAX, 0);
                                        } else {
                                            try e.loadSlot(RAX, o.c, false);
                                            try e.shiftImm(4, RAX, o.d, width64);
                                        }
                                        try e.storeSlot(o.a, RAX);
                                    } else if (o.c == ops.zr) {
                                        try e.loadSlot(dst, o.b, w32);
                                    } else {
                                        try e.loadSlot(RAX, o.c, false);
                                        try e.loadSlot(dst, o.b, w32);
                                        try e.leaAddScaled(dst, dst, RAX, sc, width64);
                                    }
                                }
                            }
                            return;
                        }
                        // Unpinned destination.
                        if (pb) |pbp| {
                            if (pcv) |pc| {
                                try e.leaAddScaled(RAX, pbp, pc, sc, width64);
                            } else if (o.c == ops.zr) {
                                try e.loadSlot(RAX, o.b, w32);
                            } else {
                                try e.loadSlot(RAX, o.c, false);
                                try e.leaAddScaled(RAX, pbp, RAX, sc, width64);
                            }
                        } else if (pcv) |pc| {
                            try e.loadSlot(RAX, o.b, w32);
                            try e.leaAddScaled(RAX, RAX, pc, sc, width64);
                        } else if (o.c != ops.zr and o.b != ops.zr) {
                            try e.loadSlot(RCX, o.c, false);
                            try e.loadSlot(RAX, o.b, w32);
                            try e.leaAddScaled(RAX, RAX, RCX, sc, width64);
                        } else {
                            try e.loadSlot(RAX, o.b, w32);
                        }
                        try e.storeSlot(o.a, RAX);
                        return;
                    }
                    // Subtract (SUB/NEG with shifted operand): compute
                    // shifted c into RAX/RCX then subtract in place.
                    if (e.pinReg(o.a)) |dst| {
                        const c_slot = o.c;
                        const pc: ?u8 = if (e.constValid(c_slot) or c_slot == ops.zr) null else e.pinReg(c_slot);
                        // Compute shifted c into a scratch.
                        const shreg: u8 = RAX;
                        if (c_slot == ops.zr) {
                            try e.movImm32(shreg, 0);
                        } else if (pc) |pcr| {
                            if (o.d == 1) {
                                try e.leaAddScaled(shreg, pcr, pcr, 0, width64);
                            } else if (o.d == 0) {
                                try e.movRR(shreg, pcr, width64);
                            } else {
                                try e.movRR(shreg, pcr, width64);
                                try e.shiftImm(4, shreg, o.d, width64);
                            }
                        } else {
                            try e.loadSlot(shreg, c_slot, w32);
                            if (o.d > 0) try e.shiftImm(4, shreg, o.d, width64);
                        }
                        if (o.a == o.b and o.a == o.c) {
                            // dst - (dst << d): need old dst; shreg computed from pcr=dst.
                            // Note pc==dst here, and shreg != dst.
                            try e.aluRR(0x29, dst, shreg, width64);
                            return;
                        }
                        if (o.a == o.b) {
                            try e.aluRR(0x29, dst, shreg, width64);
                            return;
                        }
                        // dest doesn't hold b: load b into dst then subtract.
                        try e.loadSlot(dst, o.b, w32);
                        try e.aluRR(0x29, dst, shreg, width64);
                        return;
                    }
                    // unpinned dest: fall through to generic path below
                }
                try e.op2ToReg(RAX, o.c, o.d, o.e, o.imm);
                if (inv) try e.unary(2, RAX, true);
                try e.loadSlot(RCX, o.b, false);
                if (inv) {
                    try e.leaSumDispW(RCX, RCX, RAX, 1, width64);
                } else {
                    try e.leaAddScaled(RCX, RCX, RAX, 0, width64);
                }
                try e.storeSlot(o.a, RCX);
            },
            .addsubs_r => {
                const w32 = o.g & 8 != 0;
                const sub = o.g & 1 != 0;
                const cw: u8 = if (w32) 32 else 0;
                try e.op2ToReg(RAX, o.c, o.d, o.e, o.imm);
                if (cw == 32) try e.shiftImm(4, RAX, 32, true);
                try e.loadSlot(RCX, o.b, false);
                if (cw == 32) try e.shiftImm(4, RCX, 32, true);
                if (sub) {
                    try e.aluRR(0x29, RCX, RAX, true); // sub rcx, rax
                } else {
                    try e.aluRR(0x01, RCX, RAX, true);
                    try e.byte(0xf5); // cmc: CF=carry -> CF=!ARM_C
                }
                if (!have_bmi2) try e.popFlags(R8);
                if (cw == 32) {
                    if (have_bmi2) try e.rorxReg(RCX, RCX, 32, true) else try e.shiftImm(5, RCX, 32, true);
                }
                if ((o.g >> 1) & 1 != 0) try e.storeSlot(o.a, RCX);
                if (have_bmi2) e.fl_native = true else try e.materializeNzcv(R8);
            },
            .logic_i => {
                const w32 = o.d == 32;
                const use_and = o.e & 1 != 0;
                const use_xor = (o.e >> 1) & 1 != 0;
                const ext: u8 = if (use_and and use_xor) 1 else if (use_xor) 6 else 4;
                const opc: u8 = if (use_and and use_xor) 0x09 else if (use_xor) 0x31 else 0x21;
                const dst: u8 = if (e.pinReg(o.a)) |pa| blk: {
                    if (e.constValid(o.a) and o.a == o.b) {
                        try e.emitImmToReg(pa, e.const_val[o.a]);
                        e.clearConst(o.a);
                    }
                    break :blk pa;
                } else RAX;
                if (e.pinReg(o.a) == null or o.a != o.b) {
                    if (!(e.pinReg(o.a) != null and o.a == o.b)) try e.loadSlot(dst, o.b, w32);
                }
                if (w32) {
                    try e.aluRI(ext, dst, @bitCast(@as(u32, @truncate(o.imm))), false);
                } else {
                    const sv: i64 = @bitCast(o.imm);
                    if (sv >= std.math.minInt(i32) and sv <= std.math.maxInt(i32)) {
                        try e.aluRI(ext, dst, @intCast(sv), true);
                    } else {
                        try e.movImm64(RCX, o.imm);
                        try e.aluRR(opc, dst, RCX, true);
                    }
                }
                if (e.pinReg(o.a) == null) try e.storeSlot(o.a, RAX);
            },
            .ands_i => {
                const w32 = o.d == 32;
                try e.loadSlot(RAX, o.b, w32);
                if (w32) {
                    try e.aluRI(4, RAX, @bitCast(@as(u32, @truncate(o.imm))), false);
                } else {
                    const s: i64 = @bitCast(o.imm);
                    if (s >= std.math.minInt(i32) and s <= std.math.maxInt(i32)) {
                        try e.aluRI(4, RAX, @intCast(s), true);
                    } else {
                        try e.movImm64(RCX, o.imm);
                        try e.aluRR(0x21, RAX, RCX, true);
                    }
                }
                if (have_bmi2) try e.byte(0xf9); // stc: CF=1 = !ARM_C for logical ops
                if (o.f != 0) try e.storeSlot(o.a, RAX);
                if (have_bmi2) e.fl_native = true else {
                    try e.popFlags(R8);
                    try e.materializeNzcv(R8);
                }
            },
            .logic_r => {
                if (e.constValid(o.a) and (o.a == o.b or o.a == o.c)) if (e.pinReg(o.a)) |pa| {
                    try e.emitImmToReg(pa, e.const_val[o.a]);
                    e.clearConst(o.a);
                };
                const w32 = o.g & 8 != 0;
                const plain = o.d == 0 and o.e == 0 and
                    (o.imm == std.math.maxInt(u64) or (w32 and o.imm == 0xffff_ffff));
                const inv = (o.g >> 2) & 1 != 0;
                const m1 = o.g & 1 != 0;
                const m2 = (o.g >> 1) & 1 != 0;
                // result = a op b' with op selected by (m1,m2):
                // (1,0)=AND, (0,1)=XOR, (1,1)=OR.
                const opc: u8 = if (m1 and m2) 0x09 else if (m1) 0x21 else if (m2) 0x31 else 0;
                const opc_r: u8 = if (m1 and m2) 0x0b else if (m1) 0x23 else if (m2) 0x33 else 0;
                const ext: u8 = if (m1 and m2) 1 else if (m1) 4 else if (m2) 6 else 0;
                const width64 = !w32;
                if (plain and inv and m1 and !m2 and have_bmi2 and !e.constValid(o.b) and !e.constValid(o.c)) {
                    const b_zr = o.b == ops.zr;
                    const c_zr = o.c == ops.zr;
                    const pc = if (c_zr) null else e.pinReg(o.c);
                    const pb = if (b_zr) null else e.pinReg(o.b);
                    if (e.pinReg(o.a)) |dst| {
                        if (o.a == o.c) {
                            if (b_zr) {
                                try e.movImm32(dst, 0);
                            } else if (pb) |pbr| {
                                try e.andnRR(dst, dst, pbr, width64);
                            } else {
                                try e.andnSlot(dst, dst, o.b, width64);
                            }
                        } else if (o.a == o.b) {
                            if (c_zr) {
                                try e.movImm32(dst, 0);
                            } else if (pc) |pcr| {
                                try e.andnRR(dst, pcr, dst, width64);
                            } else {
                                try e.loadSlot(RAX, o.c, w32);
                                try e.andnRR(dst, RAX, dst, width64);
                            }
                        } else {
                            if (c_zr or b_zr) {
                                try e.movImm32(dst, 0);
                            } else if (pc) |pcr| {
                                if (pb) |pbr| {
                                    try e.andnRR(dst, pcr, pbr, width64);
                                } else {
                                    try e.andnSlot(dst, pcr, o.b, width64);
                                }
                            } else {
                                try e.loadSlot(RAX, o.c, w32);
                                if (pb) |pbr| {
                                    try e.andnRR(dst, RAX, pbr, width64);
                                } else {
                                    try e.andnSlot(dst, RAX, o.b, width64);
                                }
                            }
                        }
                        return;
                    }
                    if (o.a == o.c) {
                        if (b_zr or c_zr) {
                            try e.movImm32(RAX, 0);
                        } else {
                            try e.loadSlot(RAX, o.a, w32);
                            if (pb) |pbr| {
                                try e.andnRR(RAX, RAX, pbr, width64);
                            } else {
                                try e.andnSlot(RAX, RAX, o.b, width64);
                            }
                        }
                    } else if (pc) |pcr| {
                        if (b_zr or c_zr) {
                            try e.movImm32(RAX, 0);
                        } else {
                            try e.andnSlot(RAX, pcr, o.b, width64);
                        }
                    } else if (b_zr or c_zr) {
                        try e.movImm32(RAX, 0);
                    } else {
                        try e.loadSlot(RAX, o.c, w32);
                        try e.andnSlot(RAX, RAX, o.b, width64);
                    }
                    try e.storeSlot(o.a, RAX);
                    return;
                }
                if (plain and !inv) {
                    const c_const: ?u64 = if (e.constValid(o.c)) e.const_val[o.c] else null;
                    const pc: ?u8 = if (c_const != null) null else e.pinReg(o.c);
                    if (opc == 0) {
                        if (e.pinReg(o.a)) |dst| {
                            try e.movRR(dst, dst, false);
                            try e.aluRR(0x31, dst, dst, width64);
                        } else {
                            try e.movImm32(RAX, 0);
                            try e.storeSlot(o.a, RAX);
                        }
                        return;
                    }
                    if (e.pinReg(o.a)) |dst| {
                        if (o.a == o.b) {
                            if (pc) |pr| {
                                try e.logicReg(opc, ext, dst, pr, width64);
                            } else if (c_const) |cv0| {
                                try e.logicImm(opc, ext, dst, if (w32) @truncate(cv0) else cv0, w32, width64);
                            } else {
                                try e.logicMem(opc_r, dst, RDI, @as(i32, o.c) * 8, width64);
                            }
                        } else if (o.a == o.c) {
                            if (e.constValid(o.b)) {
                                try e.logicImm(opc, ext, dst, if (w32) @truncate(e.const_val[o.b]) else e.const_val[o.b], w32, width64);
                            } else if (e.pinReg(o.b)) |pb| {
                                try e.logicReg(opc, ext, dst, pb, width64);
                            } else {
                                try e.logicMem(opc_r, dst, RDI, @as(i32, o.b) * 8, width64);
                            }
                        } else {
                            try e.loadSlot(dst, o.b, w32);
                            if (pc) |pr| {
                                try e.logicReg(opc, ext, dst, pr, width64);
                            } else if (c_const) |cv0| {
                                try e.logicImm(opc, ext, dst, if (w32) @truncate(cv0) else cv0, w32, width64);
                            } else {
                                try e.logicMem(opc_r, dst, RDI, @as(i32, o.c) * 8, width64);
                            }
                        }
                        return;
                    }
                    if (false and o.a == o.b and !e.constValid(o.a) and opc != 0) {
                        const disp: i32 = @as(i32, o.a) * 8;
                        if (c_const) |cv0| {
                            if (w32) {
                                try e.aluMemImm(ext, RDI, disp, @bitCast(@as(u32, @truncate(cv0))), false);
                                if (!e.hiZero(o.a)) try e.storeZeroHigh(o.a);
                                e.setHiZero(o.a, true);
                                return;
                            } else {
                                const s: i64 = @bitCast(cv0);
                                if (s >= std.math.minInt(i32) and s <= std.math.maxInt(i32)) {
                                    try e.aluMemImm(ext, RDI, disp, @intCast(s), true);
                                    e.setHiZero(o.a, false);
                                    return;
                                }
                            }
                        } else if (pc) |pr| {
                            try e.aluMemReg(opc, RDI, disp, pr, width64);
                            if (w32) {
                                if (!e.hiZero(o.a)) try e.storeZeroHigh(o.a);
                                e.setHiZero(o.a, true);
                            } else e.setHiZero(o.a, false);
                            return;
                        } else {
                            try e.loadSlot(RCX, o.c, w32);
                            try e.aluMemReg(opc, RDI, disp, RCX, width64);
                            if (w32) {
                                if (!e.hiZero(o.a)) try e.storeZeroHigh(o.a);
                                e.setHiZero(o.a, true);
                            } else e.setHiZero(o.a, false);
                            return;
                        }
                    }
                    try e.loadSlot(RAX, o.b, w32);
                    if (pc) |pr| {
                        try e.logicReg(opc, ext, RAX, pr, width64);
                    } else if (c_const) |cv0| {
                        try e.logicImm(opc, ext, RAX, if (w32) @truncate(cv0) else cv0, w32, width64);
                    } else {
                        try e.logicMem(opc_r, RAX, RDI, @as(i32, o.c) * 8, width64);
                    }
                    try e.storeSlot(o.a, RAX);
                    return;
                }
                if (plain) {
                    try e.loadSlot(RCX, o.b, w32);
                    try e.loadSlot(RAX, o.c, w32);
                    if (inv) try e.unary(2, RAX, width64);
                } else {
                    try e.op2ToReg(RAX, o.c, o.d, o.e, o.imm);
                    if (inv) try e.unary(2, RAX, true);
                    try e.loadSlot(RCX, o.b, w32);
                }
                if (opc == 0) {
                    try e.movImm32(RCX, 0);
                } else {
                    try e.aluRR(opc, RCX, RAX, width64);
                }
                try e.storeSlot(o.a, RCX);
            },
            .logic_ror => {
                const w32 = o.g & 8 != 0;
                const inv = (o.g >> 2) & 1 != 0;
                const m1 = o.g & 1 != 0;
                const m2 = (o.g >> 1) & 1 != 0;
                const opc: u8 = if (m1 and m2) 0x09 else if (m1) 0x21 else if (m2) 0x31 else 0;
                const opc_r: u8 = if (m1 and m2) 0x0b else if (m1) 0x23 else if (m2) 0x33 else 0;
                const ext: u8 = if (m1 and m2) 1 else if (m1) 4 else if (m2) 6 else 0;
                const width64 = !w32;
                const b_const: ?u64 = if (e.constValid(o.b)) e.const_val[o.b] else null;
                const b_pin: ?u8 = if (b_const != null) null else e.pinReg(o.b);
                const c_pin: ?u8 = if (e.constValid(o.c)) null else e.pinReg(o.c);
                if (e.pinReg(o.a)) |dst| {
                    if (e.constValid(o.a) and (o.a == o.b or o.a == o.c)) {
                        try e.emitImmToReg(dst, e.const_val[o.a]);
                        e.clearConst(o.a);
                    }
                    if (o.a == o.c and o.a != o.b) {
                        try e.shiftImm(1, dst, o.d, width64);
                        if (inv) try e.unary(2, dst, width64);
                        if (opc == 0) {
                            try e.movImm32(dst, 0);
                        } else if (b_const) |cv| {
                            try e.logicImm(opc, ext, dst, if (w32) @truncate(cv) else cv, w32, width64);
                        } else if (b_pin) |pb| {
                            try e.aluRR(opc, dst, pb, width64);
                        } else {
                            try e.logicMem(opc_r, dst, RDI, @as(i32, o.b) * 8, width64);
                        }
                    } else if (o.a == o.b and o.a != o.c) {
                        if (have_bmi2 and c_pin != null) {
                            try e.rorxReg(RAX, c_pin.?, o.d, width64);
                        } else {
                            try e.loadSlot(RAX, o.c, w32);
                            try e.shiftImm(1, RAX, o.d, width64);
                        }
                        if (inv) try e.unary(2, RAX, width64);
                        if (opc == 0) {
                            try e.movImm32(dst, 0);
                        } else {
                            try e.aluRR(opc, dst, RAX, width64);
                        }
                    } else if (o.a != o.b and o.a != o.c) {
                        if (have_bmi2 and c_pin != null) {
                            try e.rorxReg(dst, c_pin.?, o.d, width64);
                        } else {
                            try e.loadSlot(dst, o.c, w32);
                            try e.shiftImm(1, dst, o.d, width64);
                        }
                        if (inv) try e.unary(2, dst, width64);
                        if (opc == 0) {
                            try e.movImm32(dst, 0);
                        } else if (b_const) |cv| {
                            try e.logicImm(opc, ext, dst, if (w32) @truncate(cv) else cv, w32, width64);
                        } else if (b_pin) |pb| {
                            try e.aluRR(opc, dst, pb, width64);
                        } else {
                            try e.logicMem(opc_r, dst, RDI, @as(i32, o.b) * 8, width64);
                        }
                    } else {
                        // a == b == c: b op ror(b)
                        try e.loadSlot(RAX, o.c, w32);
                        try e.shiftImm(1, RAX, o.d, width64);
                        if (inv) try e.unary(2, RAX, width64);
                        if (opc == 0) {
                            try e.movImm32(dst, 0);
                        } else {
                            try e.aluRR(opc, dst, RAX, width64);
                        }
                    }
                    return;
                }
                if (have_bmi2 and c_pin != null) {
                    try e.rorxReg(RAX, c_pin.?, o.d, width64);
                } else {
                    try e.loadSlot(RAX, o.c, w32);
                    try e.shiftImm(1, RAX, o.d, width64); // ror
                }
                if (inv) try e.unary(2, RAX, width64);
                if (opc == 0) {
                    try e.movImm32(RAX, 0);
                } else if (b_const) |cv| {
                    try e.logicImm(opc, ext, RAX, if (w32) @truncate(cv) else cv, w32, width64);
                } else if (b_pin) |pb| {
                    try e.aluRR(opc, RAX, pb, width64);
                } else {
                    try e.logicMem(opc_r, RAX, RDI, @as(i32, o.b) * 8, width64);
                }
                try e.storeSlot(o.a, RAX);
            },
            .ands_r => {
                const w32 = o.g & 8 != 0;
                const inv = (o.g >> 2) & 1 != 0;
                try e.op2ToReg(RAX, o.c, o.d, o.e, o.imm);
                if (inv) try e.unary(2, RAX, true);
                try e.loadSlot(RCX, o.b, false);
                try e.aluRR(0x21, RCX, RAX, !w32);
                if (have_bmi2) try e.byte(0xf9); // stc: CF=1 = !ARM_C for logical ops
                if ((o.g >> 1) & 1 != 0) try e.storeSlot(o.a, RCX);
                if (have_bmi2) e.fl_native = true else {
                    try e.popFlags(R8);
                    try e.materializeNzcv(R8);
                }
            },
            .rev1 => {
                const w32 = o.e == 32;
                const width64 = !w32;
                switch (o.d) {
                    0, 5 => return error.UnsupportedOp, // RBIT/CLS rare, stay refused
                    1 => { // REV16
                        try e.loadSlot(RAX, o.b, w32);
                        if (w32) {
                            try e.movImm32(RCX, 0x00ff_00ff);
                            try e.movRR(R8, RAX, false);
                            try e.aluRR(0x21, R8, RCX, false);
                            try e.shiftImm(4, R8, 8, false);
                            try e.shiftImm(5, RAX, 8, false);
                            try e.aluRR(0x21, RAX, RCX, false);
                            try e.aluRR(0x09, R8, RAX, false);
                            try e.storeSlot(o.a, R8);
                        } else {
                            try e.movImm64(RCX, 0x00ff_00ff_00ff_00ff);
                            try e.movRR(R8, RAX, true);
                            try e.aluRR(0x21, R8, RCX, true);
                            try e.shiftImm(4, R8, 8, true);
                            try e.shiftImm(5, RAX, 8, true);
                            try e.aluRR(0x21, RAX, RCX, true);
                            try e.aluRR(0x09, R8, RAX, true);
                            try e.storeSlot(o.a, R8);
                        }
                    },
                    2 => { // REV32 (X) / REV (W)
                        try e.loadSlot(RAX, o.b, w32);
                        try e.bswapReg(RAX, width64);
                        if (!w32) try e.shiftImm(1, RAX, 32, true);
                        try e.storeSlot(o.a, RAX);
                    },
                    3 => { // REV X
                        try e.loadSlot(RAX, o.b, false);
                        try e.bswapReg(RAX, true);
                        try e.storeSlot(o.a, RAX);
                    },
                    4 => { // CLZ
                        try e.loadSlot(RAX, o.b, w32);
                        try e.testSelf(RAX, width64);
                        const rzero = try e.jcc(0x84);
                        try e.bsrReg(RCX, RAX, width64);
                        try e.movImm32(RAX, if (w32) 31 else 63);
                        try e.aluRR(0x29, RAX, RCX, false);
                        const rdone = try e.jmpRel32();
                        e.patchRelTo(rzero, e.pos);
                        try e.movImm32(RAX, if (w32) 32 else 64);
                        e.patchRelTo(rdone, e.pos);
                        try e.storeSlot(o.a, RAX);
                    },
                    else => return error.UnsupportedOp,
                }
            },
            .udiv, .sdiv => {
                const w32 = o.d == 32;
                const width64 = !w32;
                const signed = o.h == .sdiv;
                try e.loadSlot(RAX, o.b, w32);
                try e.loadSlotOrZr(RCX, o.c, w32);
                try e.testSelf(RCX, width64);
                const rzero = try e.jcc(0x84);
                var store_jumps: [3]usize = undefined;
                var nj: usize = 0;
                if (signed) {
                    // divisor == -1: result = -b (also gives INT_MIN for
                    // INT_MIN/-1, avoiding the x86 #DE overflow trap).
                    if (w32) {
                        try e.aluRI(7, RCX, @bitCast(@as(u32, 0xffff_ffff)), false);
                    } else {
                        try e.aluRI(7, RCX, -1, true);
                    }
                    const rdo = try e.jcc(0x85); // jne do_div
                    try e.unary(3, RAX, width64); // neg
                    store_jumps[nj] = try e.jmpRel32();
                    nj += 1;
                    e.patchRelTo(rdo, e.pos);
                    try e.byte(0x52); // push rdx (pinned guest register)
                    if (w32) {
                        try e.byte(0x99); // cdq
                    } else {
                        try e.bytes(&.{ 0x48, 0x99 }); // cqo
                    }
                    try e.rex(width64, 0, 0, RCX);
                    try e.byte(0xf7);
                    try e.modrmRR(7, RCX); // idiv rcx
                    try e.byte(0x5a); // pop rdx
                } else {
                    try e.byte(0x52); // push rdx
                    try e.bytes(&.{ 0x31, 0xd2 }); // xor edx, edx
                    try e.rex(width64, 0, 0, RCX);
                    try e.byte(0xf7);
                    try e.modrmRR(6, RCX); // div rcx
                    try e.byte(0x5a); // pop rdx
                }
                store_jumps[nj] = try e.jmpRel32();
                nj += 1;
                const zero_pos = e.pos;
                e.patchRelTo(rzero, zero_pos);
                try e.movImm32(RAX, 0);
                const store_pos = e.pos;
                var sj: usize = 0;
                while (sj < nj) : (sj += 1) e.patchRelTo(store_jumps[sj], store_pos);
                try e.storeSlot(o.a, RAX);
            },
            .adc => {
                const g = o.g;
                const w32 = g & 8 != 0;
                const width64 = !w32;
                const sub = g & 1 != 0;
                if (e.fl_native) {
                    if (e.rcx_pinned) {
                        try e.flushFlags();
                    } else {
                        try e.byte(0x9f); // lahf
                        try e.bytes(&.{ 0x0f, 0x90, 0xc0 }); // seto al
                        try e.movRR(RCX, RAX, true);
                        try e.loadSlotOrZr(RAX, o.b, w32);
                        try e.loadSlotOrZr(R8, o.c, w32);
                        if (sub) try e.unary(2, R8, width64);
                        try e.byte(0xf5); // cmc: CF = ARM_C
                        try e.aluRR(0x11, RAX, R8, width64);
                        if (g & 4 != 0) try e.storeSlot(o.a, RAX);
                        if (g & 2 == 0) {
                            try e.movRR(RAX, RCX, false);
                            try e.bytes(&.{ 0x04, 0x7f });
                            try e.byte(0x9e);
                        } else {
                            try e.byte(0xf5);
                        }
                        return;
                    }
                }
                try e.loadSlotOrZr(RAX, o.b, w32);
                try e.loadSlotOrZr(R8, o.c, w32);
                if (sub) try e.unary(2, R8, width64);
                try e.loadSlot(RCX, 33, true);
                try e.btImm(RCX, 29, false);
                try e.aluRR(0x11, RAX, R8, width64);
                if (g & 4 != 0) try e.storeSlot(o.a, RAX);
                if (g & 2 != 0) {
                    try e.byte(0xf5);
                    if (have_bmi2) e.fl_native = true else try e.materializeNzcvLive();
                }
            },
            .ccmp => {
                const w32 = o.d == 32;
                const sub = (o.imm >> 20) & 1 != 0;
                const imm5: u64 = o.imm >> 24;
                const mask: u16 = @intCast(o.imm & 0xffff);
                const def4: u8 = @intCast((o.imm >> 16) & 15);
                const def: u32 = @as(u32, def4) << 28;
                if (e.pin_has_rsp) {
                    try e.flushFlags();
                    try e.loadSlot(RAX, 33, true);
                    try e.shiftImm(5, RAX, 28, false);
                    try e.movImm32(RCX, mask);
                    try e.btReg(RCX, RAX, false);
                    const rdef = try e.jcc(0x83);
                    try e.emitCcmpCompute(o, w32, sub, imm5);
                    try e.materializeNzcvLive();
                    const rdone = try e.jmpRel32();
                    e.patchRelTo(rdef, e.pos);
                    try e.movImm32(RCX, def);
                    try e.rawStoreSlot32(33, RCX);
                    e.patchRelTo(rdone, e.pos);
                    return;
                }
                if (mask == 0xffff) {
                    try e.emitCcmpCompute(o, w32, sub, imm5);
                    e.fl_native = true;
                    return;
                }
                const cc_opt = x86ccFromMask(mask);
                if (e.fl_native and cc_opt != null) {
                    const rdef = try e.jcc(cc_opt.? ^ 1);
                    try e.emitCcmpCompute(o, w32, sub, imm5);
                    const rdone = try e.jmpRel32();
                    e.patchRelTo(rdef, e.pos);
                    try e.setNativeFlagsFromNzcv(def4);
                    e.patchRelTo(rdone, e.pos);
                    e.fl_native = true;
                    return;
                }
                if (e.fl_native) try e.flushFlags();
                var rdef: usize = 0;
                var simple = false;
                var simple_imm: u32 = 0;
                var simple_taken_nonzero = true;
                var q: u5 = 0;
                while (q < 4) : (q += 1) {
                    var mt: u16 = 0;
                    for (0..16) |idx| {
                        if (((idx >> q) & 1) != 0) mt |= @as(u16, 1) << @intCast(idx);
                    }
                    if (mask == mt) {
                        simple = true;
                        simple_taken_nonzero = true;
                        simple_imm = @as(u32, 1) << @intCast(28 + q);
                        break;
                    } else if (mask == ~mt) {
                        simple = true;
                        simple_taken_nonzero = false;
                        simple_imm = @as(u32, 1) << @intCast(28 + q);
                        break;
                    }
                }
                if (simple) {
                    try e.byte(0xf7);
                    try e.memModrmTail(0, RDI, 33 * 8, 4);
                    try e.u32v(simple_imm);
                    rdef = try e.jcc(if (simple_taken_nonzero) @as(u8, 0x84) else 0x85);
                } else {
                    try e.loadSlot(RAX, 33, true);
                    try e.shiftImm(5, RAX, 28, false);
                    try e.movImm32(RCX, mask);
                    try e.btReg(RCX, RAX, false);
                    rdef = try e.jcc(0x83);
                }
                try e.emitCcmpCompute(o, w32, sub, imm5);
                const rdone = try e.jmpRel32();
                e.patchRelTo(rdef, e.pos);
                try e.setNativeFlagsFromNzcv(def4);
                e.patchRelTo(rdone, e.pos);
                e.fl_native = true;
            },
            .ubfm => {
                if (o.f != 0 and o.d == o.e and (o.f == o.d or o.d == 32 + o.f)) {
                    const is_w32 = o.d == 32 + o.f;
                    if (e.pinReg(o.a)) |dst| {
                        if (!(o.a == o.b and !e.constValid(o.a))) {
                            try e.loadSlotOrZr(dst, o.b, is_w32);
                        }
                        try e.shiftImm(4, dst, o.f, !is_w32);
                    } else {
                        try e.loadSlotOrZr(RAX, o.b, is_w32);
                        try e.shiftImm(4, RAX, o.f, !is_w32);
                        try e.storeSlot(o.a, RAX);
                    }
                    return;
                }
                try e.loadSlot(RAX, o.b, false);
                if (o.d != 0) try e.shiftImm(4, RAX, o.d, true);
                if (o.e != 0) try e.shiftImm(5, RAX, o.e, true);
                if (o.f != 0) try e.shiftImm(4, RAX, o.f, true);
                try e.storeSlot(o.a, RAX);
            },
            .sbfm => {
                try e.loadSlot(RAX, o.b, false);
                if (o.d != 0) try e.shiftImm(4, RAX, o.d, true);
                if (o.e != 0) try e.shiftImm(7, RAX, o.e, true);
                if (o.f != 0) try e.shiftImm(4, RAX, o.f, true);
                if (o.g != 0) {
                    const sh: u6 = @intCast(o.g);
                    const mask: u64 = @as(u64, std.math.maxInt(u64)) >> sh;
                    try e.movImm64(RCX, mask);
                    try e.aluRR(0x21, RAX, RCX, true);
                }
                try e.storeSlot(o.a, RAX);
            },
            .bfm => {
                try e.loadSlot(RCX, o.a, false);
                try e.movImm64(R8, ~o.imm);
                try e.aluRR(0x21, RCX, R8, true);
                try e.loadSlot(RAX, o.b, false);
                if (o.d != 0) try e.shiftImm(4, RAX, o.d, true);
                if (o.e != 0) try e.shiftImm(5, RAX, o.e, true);
                if (o.f != 0) try e.shiftImm(4, RAX, o.f, true);
                try e.aluRR(0x09, RCX, RAX, true);
                if (o.g != 0) {
                    const sh: u6 = @intCast(o.g);
                    const mask: u64 = @as(u64, std.math.maxInt(u64)) >> sh;
                    try e.movImm64(R8, mask);
                    try e.aluRR(0x21, RCX, R8, true);
                }
                try e.storeSlot(o.a, RCX);
            },
            .extr => {
                const lsb = o.d;
                if (o.e != 0 and o.e != 32) return error.UnsupportedOp;
                if (lsb == 0 or lsb >= 64) return error.UnsupportedOp;
                const w32 = o.e == 32;
                const width64 = !w32;
                if (o.b == o.c) {
                    // ROR (register, #imm) alias.
                    if (have_bmi2 and !e.constValid(o.b)) if (e.pinReg(o.b)) |pb| {
                        if (e.pinReg(o.a)) |dst| {
                            try e.rorxReg(dst, pb, lsb, width64);
                        } else {
                            try e.rorxReg(RAX, pb, lsb, width64);
                            try e.storeSlot(o.a, RAX);
                        }
                    } else {
                        if (e.pinReg(o.a)) |dst| {
                            try e.loadSlot(dst, o.b, w32);
                            try e.shiftImm(1, dst, lsb, width64);
                        } else {
                            try e.loadSlot(RAX, o.b, w32);
                            try e.shiftImm(1, RAX, lsb, width64);
                            try e.storeSlot(o.a, RAX);
                        }
                    } else {
                        if (e.pinReg(o.a)) |dst| {
                            try e.loadSlot(dst, o.b, w32);
                            try e.shiftImm(1, dst, lsb, width64);
                        } else {
                            try e.loadSlot(RAX, o.b, w32);
                            try e.shiftImm(1, RAX, lsb, width64);
                            try e.storeSlot(o.a, RAX);
                        }
                    }
                } else {
                    try e.loadSlot(RAX, o.c, w32); // rm low
                    try e.loadSlot(RCX, o.b, w32); // rn high
                    // dst = (dst >> lsb) | (src << (width - lsb))
                    try e.shrdImm(RAX, RCX, lsb, width64);
                    try e.storeSlot(o.a, RAX);
                }
            },
            .lslv, .lsrv, .asrv, .rorv => {
                const w32 = o.d == 32;
                const ext: u8 = switch (o.h) {
                    .lslv => 4,
                    .lsrv => 5,
                    .asrv => 7,
                    else => 1,
                };
                try e.loadSlot(RCX, o.c, false);
                try e.loadSlot(RAX, o.b, w32);
                try e.shiftCL(ext, RAX, !w32);
                try e.storeSlot(o.a, RAX);
            },
            .csel => {
                const mask: u16 = @intCast(o.imm & 0xffff);
                const inc: u1 = @intCast((o.imm >> 16) & 1);
                const inv: u1 = @intCast((o.imm >> 17) & 1);
                const w32 = (o.imm >> 18) & 1 != 0;
                if (e.fl_native) {
                    if (mask == 0xffff) {
                        try e.loadSlot(RAX, o.b, w32);
                        try e.storeSlot(o.a, RAX);
                        return;
                    }
                    if (x86ccFromMask(mask)) |cc| {
                        if (o.a != o.b) {
                            const dst_pin: ?u8 = if (!e.constValid(o.a)) e.pinReg(o.a) else e.pinReg(o.a);
                            const dst: u8 = dst_pin orelse RAX;
                            const c_pin: ?u8 = e.pinReg(o.c);
                            if (!(c_pin != null and c_pin.? == dst and !e.constValid(o.c))) {
                                try e.loadSlot(dst, o.c, w32);
                            }
                            if (inv != 0) try e.unary(2, dst, !w32);
                            if (inc != 0) try e.leaBaseDispW(dst, dst, 1, !w32);
                            const bv_const: ?u64 = if (e.constValid(o.b)) e.const_val[o.b] else null;
                            if (o.b == ops.zr) {
                                try e.movImm32(RCX, 0);
                                try e.rex(!w32, dst, 0, RCX);
                                try e.bytes(&.{ 0x0f, 0x40 + (cc & 0x0f) });
                                try e.modrmRR(dst, RCX);
                            } else if (bv_const) |v| {
                                if (w32) try e.movImm32(RCX, @truncate(v)) else try e.emitImmToReg(RCX, v);
                                try e.rex(!w32, dst, 0, RCX);
                                try e.bytes(&.{ 0x0f, 0x40 + (cc & 0x0f) });
                                try e.modrmRR(dst, RCX);
                            } else if (e.pinReg(o.b)) |pb| {
                                try e.rex(!w32, dst, 0, pb);
                                try e.bytes(&.{ 0x0f, 0x40 + (cc & 0x0f) });
                                try e.modrmRR(dst, pb);
                            } else {
                                try e.cmovMem(dst, RDI, @as(i32, o.b) * 8, cc, !w32);
                            }
                            if (dst_pin == null) try e.storeSlot(o.a, RAX);
                            return;
                        }
                        try e.loadSlot(RAX, o.c, false);
                        if (inv != 0) try e.unary(2, RAX, true);
                        if (inc != 0) try e.leaRegBaseDisp(RAX, RAX, 1);
                        if (w32) try e.movRR(RAX, RAX, false);
                        try e.loadSlot(RCX, o.b, false);
                        if (w32) try e.movRR(RCX, RCX, false);
                        try e.rex(!w32, RAX, 0, RCX);
                        try e.bytes(&.{ 0x0f, 0x40 + (cc & 0x0f) });
                        try e.modrmRR(RAX, RCX);
                        try e.storeSlot(o.a, RAX);
                        return;
                    }
                    try e.flushFlags();
                }
                if (mask == 0xffff) {
                    try e.loadSlot(RAX, o.b, false);
                    if (w32) try e.movRR(RAX, RAX, false);
                    try e.storeSlot(o.a, RAX);
                    return;
                }
                var cc: u8 = 0x82; // JB: CF=1 means condition true
                var simple = false;
                var simple_imm: u32 = 0;
                var simple_taken_nonzero = true;
                var q: u5 = 0;
                while (q < 4) : (q += 1) {
                    var mt: u16 = 0;
                    for (0..16) |idx| {
                        if (((idx >> q) & 1) != 0) mt |= @as(u16, 1) << @intCast(idx);
                    }
                    if (mask == mt) {
                        simple = true;
                        simple_taken_nonzero = true;
                        simple_imm = @as(u32, 1) << @intCast(28 + q);
                        break;
                    } else if (mask == ~mt) {
                        simple = true;
                        simple_taken_nonzero = false;
                        simple_imm = @as(u32, 1) << @intCast(28 + q);
                        break;
                    }
                }
                if (simple) {
                    try e.byte(0xf7);
                    try e.memModrmTail(0, RDI, 33 * 8, 4);
                    try e.u32v(simple_imm);
                    cc = if (simple_taken_nonzero) @as(u8, 0x85) else 0x84;
                } else {
                    try e.loadSlot(RAX, 33, true);
                    try e.shiftImm(5, RAX, 28, false);
                    try e.movImm32(RCX, mask);
                    try e.btReg(RCX, RAX, false);
                }
                // mov/not/lea preserve flags for cmovcc.
                try e.loadSlot(RAX, o.c, false);
                if (inv != 0) try e.unary(2, RAX, true);
                if (inc != 0) try e.leaRegBaseDisp(RAX, RAX, 1);
                if (w32) try e.movRR(RAX, RAX, false);
                try e.loadSlot(RCX, o.b, false);
                if (w32) try e.movRR(RCX, RCX, false);
                try e.rex(!w32, RAX, 0, RCX);
                try e.bytes(&.{ 0x0f, 0x40 + (cc & 0x0f) });
                try e.modrmRR(RAX, RCX);
                try e.storeSlot(o.a, RAX);
            },
            .madd => {
                const sub = o.e != 0;
                const w32 = o.f == 32;
                const w64 = !w32;
                const d_zr = o.d == ops.zr;
                if (e.pinReg(o.a)) |dst| {
                    const ab = o.a == o.b;
                    const ac = o.a == o.c;
                    const ad = !d_zr and o.a == o.d;
                    if (d_zr and e.constValid(o.a) and (ab or ac)) {
                        const cv = e.const_val[o.a];
                        const imm32: i32 = @bitCast(@as(u32, @truncate(cv)));
                        const sext: u64 = @bitCast(@as(i64, imm32));
                        if (w32 or cv == sext) {
                            const other: u8 = if (ab) o.c else o.b;
                            try e.mulImmSlot(dst, other, imm32, w32, w64);
                            if (sub) try e.unary(3, dst, w64);
                            e.clearConst(o.a);
                            return;
                        }
                    }
                    if (d_zr and !ab and !ac) {
                        if (e.constValid(o.c) and o.c != ops.zr) {
                            const cv = e.const_val[o.c];
                            const imm32: i32 = @bitCast(@as(u32, @truncate(cv)));
                            const sext: u64 = @bitCast(@as(i64, imm32));
                            if (w32 or cv == sext) {
                                try e.mulImmSlot(dst, o.b, imm32, w32, w64);
                                if (sub) try e.unary(3, dst, w64);
                                return;
                            }
                        }
                        if (e.constValid(o.b) and o.b != ops.zr) {
                            const cv = e.const_val[o.b];
                            const imm32: i32 = @bitCast(@as(u32, @truncate(cv)));
                            const sext: u64 = @bitCast(@as(i64, imm32));
                            if (w32 or cv == sext) {
                                try e.mulImmSlot(dst, o.c, imm32, w32, w64);
                                if (sub) try e.unary(3, dst, w64);
                                return;
                            }
                        }
                    }
                    if (e.constValid(o.a) and (o.a == o.b or o.a == o.c or (!d_zr and o.a == o.d))) {
                        try e.emitImmToReg(dst, e.const_val[o.a]);
                        e.clearConst(o.a);
                    }
                    if (d_zr) {
                        if (ab) {
                            try e.mulDstSlot(dst, o.c, w32, w64);
                        } else if (ac) {
                            try e.mulDstSlot(dst, o.b, w32, w64);
                        } else {
                            try e.loadSlotOrZr(dst, o.b, w32);
                            try e.mulDstSlot(dst, o.c, w32, w64);
                        }
                        if (sub) try e.unary(3, dst, w64);
                        return;
                    }
                    if (ad) {
                        if (ab or ac) {
                            try e.movRR(RAX, dst, w64);
                            const other: u8 = if (ab) o.c else o.b;
                            try e.mulDstSlot(RAX, other, w32, w64);
                            try e.aluRR(if (sub) @as(u8, 0x29) else 0x01, dst, RAX, w64);
                        } else {
                            var did3 = false;
                            if (!e.constValid(o.b) and o.b != ops.zr and e.constValid(o.c)) {
                                const cv = e.const_val[o.c];
                                const imm32: i32 = @bitCast(@as(u32, @truncate(cv)));
                                const sext: u64 = @bitCast(@as(i64, imm32));
                                if (w32 or cv == sext) {
                                    try e.imul3Slot(RAX, o.b, imm32, w64);
                                    did3 = true;
                                }
                            }
                            if (!did3 and !e.constValid(o.c) and o.c != ops.zr and e.constValid(o.b)) {
                                const cv = e.const_val[o.b];
                                const imm32: i32 = @bitCast(@as(u32, @truncate(cv)));
                                const sext: u64 = @bitCast(@as(i64, imm32));
                                if (w32 or cv == sext) {
                                    try e.imul3Slot(RAX, o.c, imm32, w64);
                                    did3 = true;
                                }
                            }
                            if (!did3) {
                                try e.loadSlotOrZr(RAX, o.b, w32);
                                try e.mulDstSlot(RAX, o.c, w32, w64);
                            }
                            try e.aluRR(if (sub) @as(u8, 0x29) else 0x01, dst, RAX, w64);
                        }
                        return;
                    }
                    if (ab) {
                        try e.mulDstSlot(dst, o.c, w32, w64);
                        if (sub) try e.unary(3, dst, w64);
                        try e.addDstSlot(dst, o.d, false, w32);
                        return;
                    }
                    if (ac) {
                        try e.mulDstSlot(dst, o.b, w32, w64);
                        if (sub) try e.unary(3, dst, w64);
                        try e.addDstSlot(dst, o.d, false, w32);
                        return;
                    }
                    // a distinct from b, c, d: try 3-operand immediate form.
                    if (e.constValid(o.c) and !e.constValid(o.b) and o.b != ops.zr) {
                        const cv = e.const_val[o.c];
                        const imm32: i32 = @bitCast(@as(u32, @truncate(cv)));
                        const sext: u64 = @bitCast(@as(i64, imm32));
                        if (w32 or cv == sext) {
                            try e.imul3Slot(dst, o.b, imm32, w64);
                            if (sub) try e.unary(3, dst, w64);
                            try e.addDstSlot(dst, o.d, false, w32);
                            return;
                        }
                    }
                    if (e.constValid(o.b) and !e.constValid(o.c) and o.c != ops.zr) {
                        const cv = e.const_val[o.b];
                        const imm32: i32 = @bitCast(@as(u32, @truncate(cv)));
                        const sext: u64 = @bitCast(@as(i64, imm32));
                        if (w32 or cv == sext) {
                            try e.imul3Slot(dst, o.c, imm32, w64);
                            if (sub) try e.unary(3, dst, w64);
                            try e.addDstSlot(dst, o.d, false, w32);
                            return;
                        }
                    }
                    try e.loadSlotOrZr(dst, o.b, w32);
                    try e.mulDstSlot(dst, o.c, w32, w64);
                    if (sub) try e.unary(3, dst, w64);
                    try e.addDstSlot(dst, o.d, false, w32);
                    return;
                }
                // Unpinned destination: product in RAX, combine d, store.
                var unp3 = false;
                if (!e.constValid(o.b) and o.b != ops.zr and e.constValid(o.c)) {
                    const cv = e.const_val[o.c];
                    const imm32: i32 = @bitCast(@as(u32, @truncate(cv)));
                    const sext: u64 = @bitCast(@as(i64, imm32));
                    if (w32 or cv == sext) {
                        try e.imul3Slot(RAX, o.b, imm32, w64);
                        unp3 = true;
                    }
                }
                if (!unp3 and !e.constValid(o.c) and o.c != ops.zr and e.constValid(o.b)) {
                    const cv = e.const_val[o.b];
                    const imm32: i32 = @bitCast(@as(u32, @truncate(cv)));
                    const sext: u64 = @bitCast(@as(i64, imm32));
                    if (w32 or cv == sext) {
                        try e.imul3Slot(RAX, o.c, imm32, w64);
                        unp3 = true;
                    }
                }
                if (!unp3) {
                    try e.loadSlotOrZr(RAX, o.b, w32);
                    try e.mulDstSlot(RAX, o.c, w32, w64);
                }
                if (d_zr) {
                    if (sub) try e.unary(3, RAX, w64);
                } else if (!sub) {
                    try e.addDstSlot(RAX, o.d, false, w32);
                } else {
                    try e.unary(3, RAX, w64);
                    try e.addDstSlot(RAX, o.d, false, w32);
                }
                try e.storeSlot(o.a, RAX);
            },
            .maddl => {
                const sub = o.e != 0;
                const signed = o.f != 0;
                try e.loadSlotExt32(RAX, o.b, signed);
                try e.loadSlotExt32(RCX, o.c, signed);
                try e.imulRR(RAX, RCX, true);
                if (sub) try e.unary(2, RAX, true);
                if (o.d != ops.zr) try e.addDstSlot(RAX, o.d, false, false);
                if (sub) try e.aluRI(0, RAX, 1, true);
                try e.storeSlot(o.a, RAX);
            },
            .umulh, .smulh => {
                if (o.h == .umulh and have_bmi2) {
                    if (try e.emitUmulhMulx(o)) return;
                }
                try e.loadSlot(RAX, o.b, false);
                try e.loadSlot(RCX, o.c, false);
                try e.byte(0x52); // push rdx
                try e.byte(0x48);
                try e.byte(0xf7);
                try e.byte(if (o.h == .smulh) 0xe9 else 0xe1); // imul/mul rcx
                // mov r8, rdx; pop rdx
                try e.movRR(R8, RDX, true);
                try e.byte(0x5a);
                try e.storeSlot(o.a, R8);
            },
            // ---- integer load/store with TLB check ----
            .ldr8_i, .ldr16_i, .ldr32_i, .ldr64_i, .ldr8_w, .ldr16_w, .ldr32_w, .ldr64_w, .ldr8_r, .ldr16_r, .ldr32_r, .ldr64_r, .str8_i, .str16_i, .str32_i, .str64_i, .str8_w, .str16_w, .str32_w, .str64_w, .str8_r, .str16_r, .str32_r, .str64_r => {
                if (e.mem_suspend_flags) try e.saveFlagsXmm15();
                const width = try widthOf(o.h);
                const load = isLoad(o.h);
                if (e.seg_bases and !isRegOffset(o.h) and !isPostIndex(o.h) and (o.b == 31 or o.b == 29)) {
                    const s32: i32 = @bitCast(@as(u32, @truncate(o.imm)));
                    if (load) {
                        if (o.a != ops.zr) {
                            if (e.pinReg(o.a)) |pa| {
                                try e.loadHostSeg(pa, o.b, s32, width, o.d, o.g);
                            } else {
                                try e.loadHostSeg(RAX, o.b, s32, width, o.d, o.g);
                                try e.rawStoreSlot(o.a, RAX);
                            }
                        }
                    } else {
                        if (!e.constValid(o.a) and e.pinReg(o.a) != null) {
                            try e.storeHostSeg(o.b, s32, e.pinReg(o.a).?, width);
                        } else {
                            try e.loadSlot(RAX, o.a, false);
                            try e.storeHostSeg(o.b, s32, RAX, width);
                        }
                    }
                    return;
                }
                if (e.spec_mode and !isRegOffset(o.h) and !isPostIndex(o.h)) {
                    if (e.pinReg(o.b)) |pb| {
                        const s32: i32 = @bitCast(@as(u32, @truncate(o.imm)));
                        if (load) {
                            if (o.a != ops.zr) {
                                if (e.pinReg(o.a)) |pa| {
                                    try e.loadHostBI(pa, pb, R13, s32, width, o.d, o.g);
                                } else {
                                    try e.loadHostBI(RAX, pb, R13, s32, width, o.d, o.g);
                                    try e.rawStoreSlot(o.a, RAX);
                                }
                            }
                        } else {
                            if (!e.constValid(o.a) and e.pinReg(o.a) != null) {
                                try e.storeHostBI(pb, R13, s32, e.pinReg(o.a).?, width);
                            } else {
                                try e.loadSlot(RAX, o.a, false);
                                try e.storeHostBI(pb, R13, s32, RAX, width);
                            }
                        }
                        return;
                    }
                }
                // compute va into r10 (or fuse with the cache check for a
                // pinned base + small immediate)
                var fused = false;
                var fused_index = false;
                var fused_base: u8 = 0;
                var fused_disp: i32 = 0;
                if (!isRegOffset(o.h) and !isPostIndex(o.h) and !e.constValid(o.b)) {
                    if (e.pinReg(o.b)) |pb| {
                        const s32: i32 = @bitCast(@as(u32, @truncate(o.imm)));
                        const sext: u64 = @bitCast(@as(i64, s32));
                        if (o.imm == sext) {
                            if (e.spec_mode) {
                                try e.leaSumDisp(R8, pb, R13, s32);
                                fused = true;
                            } else if (e.use_cache) {
                                try e.memAddrPinned(pb, s32, !load, width);
                                fused = true;
                                fused_index = true;
                                fused_base = pb;
                                fused_disp = s32;
                            }
                        }
                    }
                }
                if (!fused) {
                    if (isRegOffset(o.h)) {
                        const pb_opt: ?u8 = if (!e.constValid(o.b)) e.pinReg(o.b) else null;
                        const pc_opt: ?u8 = if (!e.constValid(o.c)) e.pinReg(o.c) else null;
                        var addr_done = false;
                        const max64 = std.math.maxInt(u64);
                        if (pb_opt != null and pc_opt != null and pc_opt.? != RSP and
                            o.e <= 3 and o.f == 0 and o.imm == max64)
                        {
                            try e.leaSIB(R8, pb_opt.?, pc_opt.?, @intCast(o.e), true);
                            addr_done = true;
                        } else if (pb_opt != null and o.e == 32 and o.f > 0 and o.f <= 32) {
                            const k: u8 = 32 - o.f;
                            if (k <= 3) {
                                if (o.imm == max64) {
                                    try e.loadSlotExt32(RAX, o.c, true);
                                    try e.leaSIB(R8, pb_opt.?, RAX, @intCast(k), true);
                                    addr_done = true;
                                } else if (o.imm == (@as(u64, 0xffff_ffff) << @intCast(k))) {
                                    if (pc_opt != null and pc_opt.? != RSP and e.hiZero(o.c)) {
                                        try e.leaSIB(R8, pb_opt.?, pc_opt.?, @intCast(k), true);
                                    } else {
                                        try e.loadSlotExt32(RAX, o.c, false);
                                        if (k != 0) try e.shiftImm(4, RAX, k, true);
                                        try e.leaSIB(R8, pb_opt.?, RAX, 0, true);
                                    }
                                    addr_done = true;
                                }
                            }
                        }
                        if (!addr_done) {
                            if (pb_opt) |pb| {
                                try e.op2ToReg(RAX, o.c, o.e, o.f, o.imm);
                                try e.leaSIB(R8, pb, RAX, 0, true);
                            } else {
                                try e.loadSlot(R8, o.b, false);
                                try e.op2ToReg(RAX, o.c, o.e, o.f, o.imm);
                                try e.aluRR(0x01, R8, RAX, true);
                            }
                        }
                    } else if (isPostIndex(o.h)) {
                        if (o.f != 0 and !e.constValid(o.b)) {
                            const s32: i32 = @bitCast(@as(u32, @truncate(o.imm)));
                            const sext: u64 = @bitCast(@as(i64, s32));
                            if (o.imm == sext) {
                                if (e.pinReg(o.b)) |pb| {
                                    try e.leaRegBaseDisp(R8, pb, s32);
                                } else {
                                    try e.loadSlot(R8, o.b, false);
                                    try e.addImm64(R8, o.imm);
                                }
                            } else {
                                try e.loadSlot(R8, o.b, false);
                                try e.addImm64(R8, o.imm);
                            }
                        } else {
                            try e.loadSlot(R8, o.b, false);
                            if (o.f != 0) try e.addImm64(R8, o.imm);
                        }
                    } else if (o.imm == 0) {
                        try e.loadSlot(R8, o.b, false);
                    } else if (!e.constValid(o.b) and e.pinReg(o.b) != null) {
                        const pb = e.pinReg(o.b).?;
                        const s32: i32 = @bitCast(@as(u32, @truncate(o.imm)));
                        const sext: u64 = @bitCast(@as(i64, s32));
                        if (o.imm == sext) {
                            try e.leaRegBaseDisp(R8, pb, s32);
                        } else {
                            try e.loadSlot(R8, o.b, false);
                            try e.addImm64(R8, o.imm);
                        }
                    } else {
                        try e.loadSlot(R8, o.b, false);
                        try e.addImm64(R8, o.imm);
                    }
                    try e.memCheck(!load, width, e.use_cache);
                }
                const use_idx = e.use_cache and !fused;
                if (load) {
                    if (o.a != ops.zr) {
                        if (e.pinReg(o.a)) |pa| {
                            if (fused_index) try e.loadHostBI(pa, fused_base, R13, fused_disp, width, o.d, o.g)
                            else if (use_idx) try e.loadHostBI(pa, R8, R13, 0, width, o.d, o.g)
                            else try e.loadHost(pa, R8, 0, width, o.d, o.g);
                        } else {
                            if (fused_index) try e.loadHostBI(RAX, fused_base, R13, fused_disp, width, o.d, o.g)
                            else if (use_idx) try e.loadHostBI(RAX, R8, R13, 0, width, o.d, o.g)
                            else try e.loadHost(RAX, R8, 0, width, o.d, o.g);
                        }
                    }
                    if (isPostIndex(o.h) and o.a != o.b) {
                        // writeback b = old base + imm, then result (a wins if a==b)
                        if (o.imm != 0) try e.addSlotImm(o.b, o.imm);
                    }
                    if (o.a != ops.zr) {
                        if (e.pinReg(o.a) == null) try e.storeSlot(o.a, RAX);
                    }
                } else {
                    if (!e.constValid(o.a) and e.pinReg(o.a) != null) {
                        if (fused_index) try e.storeHostBI(fused_base, R13, fused_disp, e.pinReg(o.a).?, width)
                        else if (use_idx) try e.storeHostBI(R8, R13, 0, e.pinReg(o.a).?, width)
                        else try e.storeHost(R8, 0, e.pinReg(o.a).?, width);
                    } else {
                        try e.loadSlot(RAX, o.a, false);
                        if (fused_index) try e.storeHostBI(fused_base, R13, fused_disp, RAX, width)
                        else if (use_idx) try e.storeHostBI(R8, R13, 0, RAX, width)
                        else try e.storeHost(R8, 0, RAX, width);
                    }
                    if (isPostIndex(o.h)) {
                        if (o.imm != 0) try e.addSlotImm(o.b, o.imm);
                    }
                }
            },
            .ldp32, .ldp64, .ldp32_w, .ldp64_w => {
                if (e.mem_suspend_flags) try e.saveFlagsXmm15();
                const width: u8 = if (o.h == .ldp32 or o.h == .ldp32_w) 4 else 8;
                const wb = o.h == .ldp32_w or o.h == .ldp64_w;
                if (e.seg_bases and !wb and !e.constValid(o.b) and (o.b == 31 or o.b == 29)) {
                    const s32: i32 = @bitCast(@as(u32, @truncate(o.imm)));
                    const dd: u8 = if (o.h == .ldp32 and o.d == 32) 32 else 0;
                    if (o.a != ops.zr) {
                        if (e.pinReg(o.a)) |pa| try e.loadHostSeg(pa, o.b, s32, width, dd, 0) else {
                            try e.loadHostSeg(RAX, o.b, s32, width, dd, 0);
                            try e.rawStoreSlot(o.a, RAX);
                        }
                    }
                    if (o.c != ops.zr) {
                        if (e.pinReg(o.c)) |pc| try e.loadHostSeg(pc, o.b, s32 + @as(i32, @intCast(width)), width, dd, 0) else {
                            try e.loadHostSeg(RAX, o.b, s32 + @as(i32, @intCast(width)), width, dd, 0);
                            try e.rawStoreSlot(o.c, RAX);
                        }
                    }
                    return;
                }
                if (e.spec_mode and !wb and !e.constValid(o.b)) {
                    if (e.pinReg(o.b)) |pb| {
                        const s32: i32 = @bitCast(@as(u32, @truncate(o.imm)));
                        const dd: u8 = if (o.h == .ldp32 and o.d == 32) 32 else 0;
                        if (o.a != ops.zr) {
                            if (e.pinReg(o.a)) |pa| try e.loadHostBI(pa, pb, R13, s32, width, dd, 0) else {
                                try e.loadHostBI(RAX, pb, R13, s32, width, dd, 0);
                                try e.rawStoreSlot(o.a, RAX);
                            }
                        }
                        if (o.c != ops.zr) {
                            if (e.pinReg(o.c)) |pc| try e.loadHostBI(pc, pb, R13, s32 + @as(i32, @intCast(width)), width, dd, 0) else {
                                try e.loadHostBI(RAX, pb, R13, s32 + @as(i32, @intCast(width)), width, dd, 0);
                                try e.rawStoreSlot(o.c, RAX);
                            }
                        }
                        return;
                    }
                }
                var ldp_spec = false;
                if (e.spec_mode and !wb and !e.constValid(o.b)) {
                    if (e.pinReg(o.b)) |pb| {
                        const s32: i32 = @bitCast(@as(u32, @truncate(o.imm)));
                        const sext: u64 = @bitCast(@as(i64, s32));
                        if (o.imm == sext) {
                            try e.leaSumDisp(R8, pb, R13, s32);
                            ldp_spec = true;
                        }
                    }
                }
                if (!ldp_spec) {
                    if (!wb and o.imm != 0 and !e.constValid(o.b)) {
                        if (e.pinReg(o.b)) |pb| {
                            const s32: i32 = @bitCast(@as(u32, @truncate(o.imm)));
                            const sext: u64 = @bitCast(@as(i64, s32));
                            if (o.imm == sext) {
                                try e.leaRegBaseDisp(R8, pb, s32);
                            } else {
                                try e.loadSlot(R8, o.b, false);
                                try e.addImm64(R8, o.imm);
                            }
                        } else {
                            try e.loadSlot(R8, o.b, false);
                            try e.addImm64(R8, o.imm);
                        }
                    } else {
                        try e.loadSlot(R8, o.b, false);
                        if (wb) {
                            if (o.e != 0) try e.addImm64(R8, o.imm);
                        } else if (o.imm != 0) try e.addImm64(R8, o.imm);
                    }
                    try e.memCheck(false, 2 * width, e.use_cache);
                }
                if (wb) {
                    if (o.imm != 0) try e.addSlotImm(o.b, o.imm);
                }
                const ldp_idx = e.use_cache and !ldp_spec;
                if (width == 4 and o.d == 32) {
                    // LDPSW
                    if (ldp_idx) {
                        try e.loadHostBI(RAX, R8, R13, 0, 4, 32, 0);
                        try e.storeSlot(o.a, RAX);
                        try e.loadHostBI(RAX, R8, R13, 4, 4, 32, 0);
                        try e.storeSlot(o.c, RAX);
                    } else {
                        try e.rex(true, RAX, 0, R8);
                        try e.byte(0x63);
                        try e.memModrm(RAX, R8, 0);
                        try e.storeSlot(o.a, RAX);
                        try e.rex(true, RAX, 0, R8);
                        try e.byte(0x63);
                        try e.memModrm(RAX, R8, 4);
                        try e.storeSlot(o.c, RAX);
                    }
                } else if (width == 4) {
                    if (ldp_idx) {
                        try e.loadHostBI(RAX, R8, R13, 0, 4, 0, 0);
                        try e.storeSlot(o.a, RAX);
                        try e.loadHostBI(RAX, R8, R13, 4, 4, 0, 0);
                        try e.storeSlot(o.c, RAX);
                    } else {
                        try e.rex(false, RAX, 0, R8);
                        try e.byte(0x8b);
                        try e.memModrm(RAX, R8, 0);
                        try e.storeSlot(o.a, RAX);
                        try e.rex(false, RAX, 0, R8);
                        try e.byte(0x8b);
                        try e.memModrm(RAX, R8, 4);
                        try e.storeSlot(o.c, RAX);
                    }
                } else {
                    if (ldp_idx) {
                        try e.loadHostBI(RAX, R8, R13, 0, 8, 0, 0);
                        try e.storeSlot(o.a, RAX);
                        try e.loadHostBI(RAX, R8, R13, 8, 8, 0, 0);
                        try e.storeSlot(o.c, RAX);
                    } else {
                        try e.loadMem64(RAX, R8, 0);
                        try e.storeSlot(o.a, RAX);
                        try e.loadMem64(RAX, R8, 8);
                        try e.storeSlot(o.c, RAX);
                    }
                }
            },
            .stp32, .stp64, .stp32_w, .stp64_w => {
                if (e.mem_suspend_flags) try e.saveFlagsXmm15();
                const width: u8 = if (o.h == .stp32 or o.h == .stp32_w) 4 else 8;
                const wb = o.h == .stp32_w or o.h == .stp64_w;
                if (e.seg_bases and !wb and !e.constValid(o.b) and (o.b == 31 or o.b == 29)) {
                    const s32: i32 = @bitCast(@as(u32, @truncate(o.imm)));
                    if (!e.constValid(o.a) and e.pinReg(o.a) != null) {
                        try e.storeHostSeg(o.b, s32, e.pinReg(o.a).?, width);
                    } else {
                        try e.loadSlot(RAX, o.a, false);
                        try e.storeHostSeg(o.b, s32, RAX, width);
                    }
                    if (!e.constValid(o.c) and e.pinReg(o.c) != null) {
                        try e.storeHostSeg(o.b, s32 + @as(i32, @intCast(width)), e.pinReg(o.c).?, width);
                    } else {
                        try e.loadSlot(RAX, o.c, false);
                        try e.storeHostSeg(o.b, s32 + @as(i32, @intCast(width)), RAX, width);
                    }
                    return;
                }
                if (e.spec_mode and !wb and !e.constValid(o.b)) {
                    if (e.pinReg(o.b)) |pb| {
                        const s32: i32 = @bitCast(@as(u32, @truncate(o.imm)));
                        if (!e.constValid(o.a) and e.pinReg(o.a) != null) {
                            try e.storeHostBI(pb, R13, s32, e.pinReg(o.a).?, width);
                        } else {
                            try e.loadSlot(RAX, o.a, false);
                            try e.storeHostBI(pb, R13, s32, RAX, width);
                        }
                        if (!e.constValid(o.c) and e.pinReg(o.c) != null) {
                            try e.storeHostBI(pb, R13, s32 + @as(i32, @intCast(width)), e.pinReg(o.c).?, width);
                        } else {
                            try e.loadSlot(RAX, o.c, false);
                            try e.storeHostBI(pb, R13, s32 + @as(i32, @intCast(width)), RAX, width);
                        }
                        return;
                    }
                }
                var stp_spec = false;
                if (e.spec_mode and !wb and !e.constValid(o.b)) {
                    if (e.pinReg(o.b)) |pb| {
                        const s32: i32 = @bitCast(@as(u32, @truncate(o.imm)));
                        const sext: u64 = @bitCast(@as(i64, s32));
                        if (o.imm == sext) {
                            try e.leaSumDisp(R8, pb, R13, s32);
                            stp_spec = true;
                        }
                    }
                }
                if (!stp_spec) {
                    if (!wb and o.imm != 0 and !e.constValid(o.b)) {
                        if (e.pinReg(o.b)) |pb| {
                            const s32: i32 = @bitCast(@as(u32, @truncate(o.imm)));
                            const sext: u64 = @bitCast(@as(i64, s32));
                            if (o.imm == sext) {
                                try e.leaRegBaseDisp(R8, pb, s32);
                            } else {
                                try e.loadSlot(R8, o.b, false);
                                try e.addImm64(R8, o.imm);
                            }
                        } else {
                            try e.loadSlot(R8, o.b, false);
                            try e.addImm64(R8, o.imm);
                        }
                    } else {
                        try e.loadSlot(R8, o.b, false);
                        if (wb) {
                            if (o.e != 0) try e.addImm64(R8, o.imm);
                        } else if (o.imm != 0) try e.addImm64(R8, o.imm);
                    }
                    try e.memCheck(true, 2 * width, e.use_cache);
                }
                const stp_idx = e.use_cache and !stp_spec;
                {
                    const src_a_pin: ?u8 = if (!e.constValid(o.a)) e.pinReg(o.a) else null;
                    if (src_a_pin) |pa| {
                        if (stp_idx) try e.storeHostBI(R8, R13, 0, pa, width) else try e.storeHost(R8, 0, pa, width);
                    } else {
                        try e.loadSlot(RAX, o.a, false);
                        if (stp_idx) try e.storeHostBI(R8, R13, 0, RAX, width) else try e.storeHost(R8, 0, RAX, width);
                    }
                    const src_c_pin: ?u8 = if (!e.constValid(o.c)) e.pinReg(o.c) else null;
                    if (src_c_pin) |pc| {
                        if (stp_idx) try e.storeHostBI(R8, R13, @intCast(width), pc, width) else try e.storeHost(R8, @intCast(width), pc, width);
                    } else {
                        try e.loadSlot(RAX, o.c, false);
                        if (stp_idx) try e.storeHostBI(R8, R13, @intCast(width), RAX, width) else try e.storeHost(R8, @intCast(width), RAX, width);
                    }
                }
                if (wb) {
                    if (o.imm != 0) try e.addSlotImm(o.b, o.imm);
                }
            },
            // ---- branches ----
            .b_f => {},
            .bl_f => {
                const link = (o.imm & ~@as(u64, 0xfff)) +% (@as(u64, o.d) | (@as(u64, o.e) << 8));
                try e.movImm64(RAX, link);
                try e.storeSlot(30, RAX);
            },
            .goto, .b => {
                try e.emitEdge(o.imm, 1);
                return;
            },
            .bl => {
                try e.movImm64(RAX, e.end_pc);
                try e.storeSlot(30, RAX);
                e.clearConst(30);
                try e.emitEdge(o.imm, 1);
                return;
            },
            .br => {
                try e.emitConstFlush();
                try e.loadSlot(RAX, o.b, false);
                if (e.chain and e.jit != null and !e.host_ptr_mode and have_bmi2) {
                    try e.spillPins();
                    try e.emitFastIndirectExit(2);
                    return;
                }
                try e.storeSlot(32, RAX);
                try e.exitCode(2);
                return;
            },
            .blr => {
                try e.emitConstFlush();
                try e.loadSlot(RAX, o.b, false);
                try e.movImm64(RCX, e.end_pc);
                try e.storeSlot(30, RCX);
                e.clearConst(30);
                if (e.chain and e.jit != null and !e.host_ptr_mode and have_bmi2) {
                    try e.spillPins();
                    try e.emitFastIndirectExit(2);
                    return;
                }
                try e.storeSlot(32, RAX);
                try e.exitCode(2);
                return;
            },
            .bcond, .bcond_x => {
                const side = isSide(o.h);
                const mask: u16 = @as(u16, o.d) | (@as(u16, o.e) << 8);
                const taken_code: u32 = if (side) exit_side_base + @as(u32, @intCast(e.op_index)) else 1;
                const refund: i64 = if (e.chain and side) @as(i64, e.ninsn) - @as(i64, @intCast(e.op_index)) - 1 else 0;
                if (mask == 0xffff) {
                    if (e.loop_region and o.imm == e.start_pc) {
                        try e.emitConstFlush();
                        if (e.loop_head_pos != 0) {
                            const r = try e.jmpRel32();
                            e.patchRelTo(r, e.loop_head_pos);
                            return;
                        }
                        try e.emitLoopBack();
                        return;
                    }
                    try e.flushFlags();
                    if (refund != 0) {
                        if (e.rip_rt) {
                            try e.addRipImm64(left_off, @intCast(refund));
                        } else {
                            try e.movImm64(RAX, e.rt_addr);
                            try e.addMemImm64(RAX, left_off, @intCast(refund));
                        }
                    }
                    try e.emitEdge(o.imm, taken_code);
                    return;
                } else {
                    try e.emitConstFlush();
                    var taken_cc: u8 = 0x82; // jb (CF=1) for generic condition mask
                    if (e.fl_native) {
                        if (x86ccFromMask(mask)) |cc| {
                            taken_cc = cc;
                        } else {
                            try e.flushFlags();
                        }
                    }
                    if (!e.fl_native) {
                        var simple = false;
                        var simple_imm: u32 = 0;
                        var simple_taken_nonzero = true;
                        var q: u5 = 0;
                        while (q < 4) : (q += 1) {
                            var mt: u16 = 0;
                            for (0..16) |idx| {
                                if (((idx >> q) & 1) != 0) mt |= @as(u16, 1) << @intCast(idx);
                            }
                            if (mask == mt) {
                                simple = true;
                                simple_taken_nonzero = true;
                                simple_imm = @as(u32, 1) << @intCast(28 + q);
                                break;
                            } else if (mask == ~mt) {
                                simple = true;
                                simple_taken_nonzero = false;
                                simple_imm = @as(u32, 1) << @intCast(28 + q);
                                break;
                            }
                        }
                        if (simple) {
                            try e.byte(0xf7); // test dword [slot33], imm32
                            try e.memModrmTail(0, RDI, 33 * 8, 4);
                            try e.u32v(simple_imm);
                            taken_cc = if (simple_taken_nonzero) 0x85 else 0x84; // jnz / jz
                        } else {
                            try e.loadSlot(RAX, 33, true);
                            try e.shiftImm(5, RAX, 28, false);
                            try e.movImm32(RCX, mask);
                            try e.btReg(RCX, RAX, false);
                        }
                    }
                    if (e.loop_region and o.imm == e.start_pc) {
                        const rel = try e.jcc(taken_cc);
                        try e.emitEdgeLive(e.end_pc, 0);
                        if (e.loop_head_pos != 0) {
                            e.patchRelTo(rel, e.loop_head_pos);
                            return;
                        }
                        e.patchRelTo(rel, e.pos);
                        try e.emitLoopBack();
                        return;
                    }
                    if (side) {
                        const entry = try e.edgeFor(o.imm);
                        const rel = try e.jcc(taken_cc);
                        try e.addEdgePatch(rel, o.imm, taken_code, entry, refund);
                        if (e.fl_native) e.patches[e.npatch - 1].flush_native = true;
                    } else {
                        const rel = try e.jcc(taken_cc);
                        try e.emitEdgeLive(e.end_pc, 0);
                        e.patchRelTo(rel, e.pos);
                        try e.emitEdgeLive(o.imm, 1);
                        return;
                    }
                }
            },
            .cbz, .cbz_x => {
                if (o.e != 0 and o.e != 32) return error.UnsupportedOp;
                const side = isSide(o.h);
                const taken_code: u32 = if (side) exit_side_base + @as(u32, @intCast(e.op_index)) else 1;
                const refund: i64 = if (e.chain and side) @as(i64, e.ninsn) - @as(i64, @intCast(e.op_index)) - 1 else 0;
                try e.emitConstFlush();
                try e.loadSlot(RAX, o.a, o.e == 32);
                try e.testSelf(RAX, o.e == 0);
                if (side) {
                    const entry = try e.edgeFor(o.imm);
                    const rel = try e.jcc(if (o.d != 0) @as(u8, 0x85) else 0x84);
                    try e.addEdgePatch(rel, o.imm, taken_code, entry, refund);
                } else {
                    const rel = try e.jcc(if (o.d != 0) @as(u8, 0x85) else 0x84);
                    try e.emitEdge(e.end_pc, 0);
                    e.patchRelTo(rel, e.pos);
                    try e.emitEdge(o.imm, 1);
                    return;
                }
            },
            .tbz, .tbz_x => {
                if (o.d >= 64 or o.e > 1) return error.UnsupportedOp;
                const side = isSide(o.h);
                const taken_code: u32 = if (side) exit_side_base + @as(u32, @intCast(e.op_index)) else 1;
                const refund: i64 = if (e.chain and side) @as(i64, e.ninsn) - @as(i64, @intCast(e.op_index)) - 1 else 0;
                try e.emitConstFlush();
                try e.loadSlot(RAX, o.a, false);
                try e.rex(true, 0, 0, RAX);
                try e.bytes(&.{ 0x0f, 0xba });
                try e.modrmRR(4, RAX);
                try e.byte(o.d);
                if (side) {
                    const entry = try e.edgeFor(o.imm);
                    const rel = try e.jcc(if (o.e != 0) @as(u8, 0x82) else 0x83);
                    try e.addEdgePatch(rel, o.imm, taken_code, entry, refund);
                } else {
                    const rel = try e.jcc(if (o.e != 0) @as(u8, 0x82) else 0x83);
                    try e.emitEdge(e.end_pc, 0);
                    e.patchRelTo(rel, e.pos);
                    try e.emitEdge(o.imm, 1);
                    return;
                }
            },
            .generic => try e.emitGeneric(o),
            else => return error.UnsupportedOp,
        }
    }
};

pub const CompileResult = struct { len: usize, entry_off: usize, no_chain: bool = false, needs_fallback: bool = false };

const CompileOpts = struct {
    chain: bool = false,
    rip_rt: bool = false,
    no_hostptr: bool = false,
    no_spec: bool = false,
    jit: ?*Jit = null,
    ninsn: u16 = 0,
    loop_region: bool = false,
    region_first_ninsn: u16 = 0,
    slot_addr: u64 = 0,
};

const PinSel = struct {
    slots: [15]u8 = [_]u8{0} ** 15,
    written: [15]bool = [_]bool{false} ** 15,
    count: u8 = 0,
};

const OpScores = struct { score: [32]u16, wr: [32]u16 };

fn constMaskAfter(out: *u32, o: Op, in_mask: u32) void {
    var m = in_mask;
    if (o.a < 32) {
        switch (o.h) {
            .nop, .b_f, .goto, .b, .bcond, .bcond_x, .cbz, .cbz_x, .tbz, .tbz_x, .ccmp, .generic => {},
            .movi => m |= @as(u32, 1) << @intCast(o.a),
            .movk => {
                if ((m & (@as(u32, 1) << @intCast(o.a))) == 0) {
                    // handled below: clear bit (already clear)
                }
            },
            .adc => {
                if (o.g & 4 != 0) m &= ~(@as(u32, 1) << @intCast(o.a));
            },
            .bl, .bl_f, .blr => m &= ~(@as(u32, 1) << 30),
            .str8_i, .str16_i, .str32_i, .str64_i, .str8_r, .str16_r, .str32_r, .str64_r => {},
            .str8_w, .str16_w, .str32_w, .str64_w => if (o.b < 32) { m &= ~(@as(u32, 1) << @intCast(o.b)); },
            .ldr8_i, .ldr16_i, .ldr32_i, .ldr64_i, .ldr8_r, .ldr16_r, .ldr32_r, .ldr64_r => m &= ~(@as(u32, 1) << @intCast(o.a)),
            .ldr8_w, .ldr16_w, .ldr32_w, .ldr64_w => {
                m &= ~(@as(u32, 1) << @intCast(o.a));
                if (o.b < 32) m &= ~(@as(u32, 1) << @intCast(o.b));
            },
            .ldp32, .ldp64 => {
                if (o.a < 32) m &= ~(@as(u32, 1) << @intCast(o.a));
                if (o.c < 32) m &= ~(@as(u32, 1) << @intCast(o.c));
            },
            .ldp32_w, .ldp64_w => {
                if (o.a < 32) m &= ~(@as(u32, 1) << @intCast(o.a));
                if (o.c < 32) m &= ~(@as(u32, 1) << @intCast(o.c));
                if (o.b < 32) m &= ~(@as(u32, 1) << @intCast(o.b));
            },
            .stp32, .stp64 => {},
            .stp32_w, .stp64_w => if (o.b < 32) { m &= ~(@as(u32, 1) << @intCast(o.b)); },
            .mov => {
                if (o.a == o.b) m &= ~(@as(u32, 1) << @intCast(o.a)) else m &= ~(@as(u32, 1) << @intCast(o.a));
            },
            else => m &= ~(@as(u32, 1) << @intCast(o.a)),
        }
    }
    out.* = m;
}
fn buildConstBefore(in_ops: []const Op, out: []u32) void {
    var m: u32 = 0;
    for (in_ops, 0..) |o, i| {
        out[i] = m;
        constMaskAfter(&m, o, m);
    }
}

fn computeOpScores(in_ops: []const Op, const_before_opt: ?[]const u32) OpScores {
    var score = [_]u16{0} ** 32;
    var wr = [_]u16{0} ** 32;
    var cmask: u32 = 0;
    var idx: usize = 0;
    const rd = struct {
        fn add(sc: *[32]u16, s: u8, cm: u32) void {
            if (s < 32) {
                if (cm & (@as(u32, 1) << @intCast(s)) != 0) return;
                sc[s] +|= 1;
            }
        }
    }.add;
    const wrf = struct {
        fn add(sc: *[32]u16, s: u8, cm: u32) void {
            if (s < 32) {
                // Writes to constant slots still need a register unless they
                // are a deferred movi/movk definition (handled at callsite).
                _ = cm;
                sc[s] +|= 1;
            }
        }
    }.add;
    const rdb = struct {
        fn add(sc: *[32]u16, s: u8, cm: u32) void {
            if (s < 32) {
                if (cm & (@as(u32, 1) << @intCast(s)) != 0) return;
                sc[s] +|= 4;
            }
        }
    }.add;
    for (in_ops) |o| {
        if (const_before_opt) |cb| {
            if (idx < cb.len) cmask = cb[idx];
            idx += 1;
            if (o.h == .movk) continue;
            if (o.h == .movi) {
                // movi only sets a deferred constant; it does not touch a host
                // register. Skip scoring it as an access.
                continue;
            }
        } else {
            cmask = 0;
            idx += 1;
        }
        switch (o.h) {
            .nop, .b_f, .goto, .b, .bcond, .bcond_x, .cbz, .cbz_x, .tbz, .tbz_x => {},
            .movi => {
                rd(&score, o.a, cmask);
                wrf(&wr, o.a, cmask);
            },
            .movk, .bfm => {
                rd(&score, o.a, cmask);
                rd(&score, o.b, cmask);
                wrf(&wr, o.a, cmask);
            },
            .mov, .add_i, .adds_i, .logic_i, .ands_i => {
                rd(&score, o.b, cmask);
                wrf(&wr, o.a, cmask);
                rd(&score, o.a, cmask);
            },
            .addsub_r, .addsubs_r, .add_rr, .adds_rr, .logic_r, .logic_ror, .ands_r => {
                rd(&score, o.b, cmask);
                rd(&score, o.c, cmask);
                wrf(&wr, o.a, cmask);
                rd(&score, o.a, cmask);
            },
            .ubfm, .sbfm, .extr, .lslv, .lsrv, .asrv, .rorv => {
                rd(&score, o.b, cmask);
                if (o.h == .extr or o.h == .lslv or o.h == .lsrv or o.h == .asrv or o.h == .rorv) rd(&score, o.c, cmask);
                wrf(&wr, o.a, cmask);
                rd(&score, o.a, cmask);
            },
            .csel => {
                rd(&score, o.b, cmask);
                rd(&score, o.c, cmask);
                wrf(&wr, o.a, cmask);
                rd(&score, o.a, cmask);
            },
            .madd, .maddl => {
                rd(&score, o.b, cmask);
                rd(&score, o.c, cmask);
                rd(&score, o.d, cmask);
                wrf(&wr, o.a, cmask);
                rd(&score, o.a, cmask);
            },
            .umulh, .smulh => {
                rd(&score, o.b, cmask);
                rd(&score, o.c, cmask);
                wrf(&wr, o.a, cmask);
                rd(&score, o.a, cmask);
            },
            .ldr8_i, .ldr16_i, .ldr32_i, .ldr64_i, .ldr8_w, .ldr16_w, .ldr32_w, .ldr64_w, .ldr8_r, .ldr16_r, .ldr32_r, .ldr64_r => {
                rdb(&score, o.b, cmask);
                if (o.h == .ldr8_r or o.h == .ldr16_r or o.h == .ldr32_r or o.h == .ldr64_r) rd(&score, o.c, cmask);
                wrf(&wr, o.a, cmask);
                rd(&score, o.a, cmask);
                if (o.h == .ldr8_w or o.h == .ldr16_w or o.h == .ldr32_w or o.h == .ldr64_w) {
                    wrf(&wr, o.b, cmask);
                    rd(&score, o.b, cmask);
                }
            },
            .str8_i, .str16_i, .str32_i, .str64_i, .str8_w, .str16_w, .str32_w, .str64_w, .str8_r, .str16_r, .str32_r, .str64_r => {
                rdb(&score, o.b, cmask);
                rd(&score, o.a, cmask);
                if (o.h == .str8_r or o.h == .str16_r or o.h == .str32_r or o.h == .str64_r) rd(&score, o.c, cmask);
                if (o.h == .str8_w or o.h == .str16_w or o.h == .str32_w or o.h == .str64_w) {
                    wrf(&wr, o.b, cmask);
                    rd(&score, o.b, cmask);
                }
            },
            .ldp32, .ldp64, .ldp32_w, .ldp64_w => {
                rdb(&score, o.b, cmask);
                wrf(&wr, o.a, cmask);
                wrf(&wr, o.c, cmask);
                rd(&score, o.a, cmask);
                rd(&score, o.c, cmask);
                if (o.h == .ldp32_w or o.h == .ldp64_w) {
                    wrf(&wr, o.b, cmask);
                    rd(&score, o.b, cmask);
                }
            },
            .stp32, .stp64, .stp32_w, .stp64_w => {
                rdb(&score, o.b, cmask);
                rd(&score, o.a, cmask);
                rd(&score, o.c, cmask);
                if (o.h == .stp32_w or o.h == .stp64_w) {
                    wrf(&wr, o.b, cmask);
                    rd(&score, o.b, cmask);
                }
            },
            .bl, .bl_f, .blr => {
                if (o.h != .bl) rd(&score, o.b, cmask);
                wrf(&wr, 30, cmask);
                rd(&score, 30, cmask);
            },
            .br => rd(&score, o.b, cmask),
            .generic => {
                const w = o.aux();
                if (w == 0xd69f_03e0) {
                    rd(&score, 31, cmask);
                    wrf(&wr, 31, cmask);
                    rd(&score, 31, cmask);
                } else {
                    const rt: u8 = @intCast(w & 31);
                    if (rt < 31 and genericReadsGpr(w)) rd(&score, rt, cmask);
                    if (rt < 31 and genericWritesGpr(w)) {
                        wrf(&wr, rt, cmask);
                        rd(&score, rt, cmask);
                    }
                }
            },
            .ccmp => {},
            .udiv, .sdiv => {
                rd(&score, o.b, cmask);
                rd(&score, o.c, cmask);
                wrf(&wr, o.a, cmask);
                rd(&score, o.a, cmask);
            },
            .rev1 => {
                rd(&score, o.b, cmask);
                wrf(&wr, o.a, cmask);
                rd(&score, o.a, cmask);
            },
            .adc => {
                rd(&score, o.b, cmask);
                rd(&score, o.c, cmask);
                wrf(&wr, o.a, cmask);
                rd(&score, o.a, cmask);
            },
            else => {},
        }
    }
    return .{ .score = score, .wr = wr };
}

fn selectPins(in_ops: []const Op, max_pins: u8) PinSel {
    const sc = computeOpScores(in_ops, null);
    var score = sc.score;
    const wr = sc.wr;
    for (0..32) |i| score[i] +|= wr[i] * 3;
    // Always keep stack/frame pointers pinned when used: many memory ops
    // take them as a base and the specialized direct-memory path needs them.
    if (score[31] > 0) score[31] +|= 1000;
    if (score[29] > 0) score[29] +|= 1000;
    var sel: PinSel = .{};
    var used = [_]bool{false} ** 32;
    for ([_]u8{ 31, 29 }) |bs| {
        if (sel.count < max_pins and score[bs] > 1) {
            used[bs] = true;
            const k = sel.count;
            sel.slots[k] = bs;
            sel.written[k] = wr[bs] != 0;
            sel.count += 1;
        }
    }
    while (sel.count < max_pins) {
        var best: u8 = 31;
        var have = false;
        var best_sc: u16 = 1; // require at least 2 uses
        for (0..31) |i| {
            if (!used[i] and score[i] > best_sc) {
                best_sc = score[i];
                best = @intCast(i);
                have = true;
            }
        }
        if (!have) break;
        used[best] = true;
        const k = sel.count;
        sel.slots[k] = best;
        sel.written[k] = wr[best] != 0;
        sel.count += 1;
    }
    return sel;
}

/// Select a chunk pin mapping that preserves old host-register positions for
/// guest slots pinned in both chunks, and fills up to max_pins distinct slots.
fn chunkPinSel(in_ops: []const Op, old_slots: [15]u8, max_pins: u8, extra_slots: [15]u8, extra_bonus: u16, seg_bases: bool, const_before: ?[]const u32) PinSel {
    const sc = computeOpScores(in_ops, const_before);
    var score = sc.score;
    const wr = sc.wr;
    for (0..32) |i| score[i] +|= wr[i] * 3;
    for (0..31) |i| {
        var in_old = false;
        for (old_slots) |os| if (os == i) {
            in_old = true;
            break;
        };
        if (in_old) score[i] +|= 3;
        if (extra_bonus != 0) for (extra_slots) |es| if (es == i) {
            score[i] +|= extra_bonus;
            break;
        };
    }
    var desired: [15]u8 = [_]u8{255} ** 15;
    var nd: usize = 0;
    var used = [_]bool{false} ** 32;
    if (!seg_bases) {
        desired[0] = 31;
        desired[1] = 29;
        nd = 2;
        used[31] = true;
        used[29] = true;
    }
    while (nd < max_pins) {
        var best: u8 = 31;
        var have = false;
        var best_sc: u16 = 0;
        for (0..31) |i| {
            if (seg_bases and i == 29) continue;
            if (!used[i] and score[i] > best_sc) {
                best_sc = score[i];
                best = @intCast(i);
                have = true;
            }
        }
        if (!have) break;
        used[best] = true;
        desired[nd] = best;
        nd += 1;
    }
    // Prefer carrying over old pinned slots as fillers so boundaries do not
    // swap (store+load) slots that are only pinned to satisfy the fixed pin
    // count contract.
    for (old_slots) |os| {
        if (nd >= max_pins) break;
        if (os != 255 and os < 31 and !(seg_bases and os == 29) and !used[os]) {
            used[os] = true;
            desired[nd] = os;
            nd += 1;
        }
    }
    var fill: u8 = 0;
    while (nd < max_pins and fill < 31) : (fill += 1) {
        if (seg_bases and fill == 29) continue;
        if (used[fill]) continue;
        used[fill] = true;
        desired[nd] = fill;
        nd += 1;
    }
    var ns = [_]u8{255} ** 15;
    var nw = [_]bool{false} ** 15;
    var idx_used = [_]bool{false} ** 15;
    // Keep old indices for slots present in both mappings.
    for (desired[0..nd]) |d| {
        var oi: usize = 0;
        while (oi < 15) : (oi += 1) {
            if (old_slots[oi] == d) {
                ns[oi] = d;
                nw[oi] = wr[d] != 0;
                idx_used[oi] = true;
                break;
            }
        }
    }
    // Assign new slots to free indices.
    for (desired[0..nd]) |d| {
        var already = false;
        for (0..15) |i| if (ns[i] == d) {
            already = true;
            break;
        };
        if (already) continue;
        var idx: usize = 0;
        while (idx < 15 and idx_used[idx]) idx += 1;
        if (idx == 15) break;
        ns[idx] = d;
        nw[idx] = wr[d] != 0;
        idx_used[idx] = true;
    }
    var count: u8 = 0;
    for (0..15) |i| {
        if (ns[i] != 255) count = @max(count, @as(u8, @intCast(i + 1)));
    }
    return .{ .slots = ns, .written = nw, .count = count };
}

fn isPureAlu(h: H) bool {
    return switch (h) {
        .nop, .movi, .movk, .mov, .add_i, .adds_i, .logic_i, .ands_i, .addsub_r, .addsubs_r, .add_rr, .adds_rr, .logic_r, .ands_r, .logic_ror, .ubfm, .sbfm, .bfm, .extr, .lslv, .lsrv, .asrv, .rorv, .csel, .madd, .maddl, .umulh, .smulh, .rev1, .udiv, .sdiv, .adc, .ccmp => true,
        else => false,
    };
}
fn slotTouched(o: Op, slot: u8) bool {
    if (slot >= 32) return true;
    switch (o.h) {
        .nop, .b_f, .goto, .b, .bcond, .bcond_x, .cbz, .cbz_x, .tbz, .tbz_x => {},
        .movi => if (o.a == slot) return true,
        .movk, .bfm => if (o.a == slot or o.b == slot) return true,
        .mov, .add_i, .adds_i, .logic_i, .ands_i => if (o.a == slot or o.b == slot) return true,
        .addsub_r, .addsubs_r, .add_rr, .adds_rr, .logic_r, .logic_ror, .ands_r => if (o.a == slot or o.b == slot or o.c == slot) return true,
        .ubfm, .sbfm => if (o.a == slot or o.b == slot) return true,
        .extr, .lslv, .lsrv, .asrv, .rorv => if (o.a == slot or o.b == slot or o.c == slot) return true,
        .csel => if (o.a == slot or o.b == slot or o.c == slot) return true,
        .madd, .maddl => if (o.a == slot or o.b == slot or o.c == slot or o.d == slot) return true,
        .umulh, .smulh => if (o.a == slot or o.b == slot or o.c == slot) return true,
        .rev1, .udiv, .sdiv => if (o.a == slot or o.b == slot or o.c == slot) return true,
        .adc => if (o.a == slot or o.b == slot or o.c == slot) return true,
        .ccmp => if (o.b == slot or o.c == slot) return true,
        .ldr8_i, .ldr16_i, .ldr32_i, .ldr64_i, .ldr8_w, .ldr16_w, .ldr32_w, .ldr64_w, .ldr8_r, .ldr16_r, .ldr32_r, .ldr64_r, .str8_i, .str16_i, .str32_i, .str64_i, .str8_w, .str16_w, .str32_w, .str64_w, .str8_r, .str16_r, .str32_r, .str64_r => if (o.a == slot or o.b == slot or o.c == slot) return true,
        .ldp32, .ldp64, .ldp32_w, .ldp64_w, .stp32, .stp64, .stp32_w, .stp64_w => if (o.a == slot or o.b == slot or o.c == slot) return true,
        .bl, .bl_f, .blr => if (slot == 30 or o.b == slot) return true,
        .br => if (o.b == slot) return true,
        else => return true,
    }
    return false;
}

fn genericSupported(w: u32) bool {
    if (w == 0xd69f_03e0) return true; // ERET
    const l = (w >> 21) & 1;
    const op0 = (w >> 19) & 3;
    const op1 = (w >> 16) & 7;
    const crn = (w >> 12) & 15;
    const crm = (w >> 8) & 15;
    const op2 = (w >> 5) & 7;
    if (op0 == 0) {
        if (l != 0) return false;
        if (op1 == 3 and (crn == 2 or (crn == 3 and (op2 == 4 or op2 == 5 or op2 == 6)))) return true;
        if (op1 == 3 and crn == 4 and (op2 == 6 or op2 == 7)) return true;
        return false;
    }
    if (op0 == 3) {
        if (l == 1) {
            // MRS
            if (op1 == 3 and crn == 0 and crm == 0 and op2 == 7) return true; // DCZID
            if (op1 == 3 and crn == 0 and crm == 0 and op2 == 1) return true; // CTR
            if (op1 == 3 and crn == 14 and crm == 0 and op2 == 0) return true; // CNTFRQ
            if (op1 == 3 and crn == 15 and crm == 0 and op2 == 3) return true; // patched TPIDRRO
            if (op1 == 3 and crn == 13 and crm == 0 and op2 == 2) return true; // TPIDR_EL0
            if (op1 == 3 and crn == 4 and crm == 2 and op2 == 0) return true; // NZCV
            if (op1 == 3 and crn == 4 and crm == 2 and op2 == 1) return true; // DAIF
            if (op1 == 0 and crn == 15) return true; // SP_EL0/ID patched
            if (op1 == 0 and crn == 1 and crm == 0 and op2 == 0) return true; // SCTLR
            if (op1 == 0 and crn == 2 and crm == 0 and (op2 == 0 or op2 == 1 or op2 == 2)) return true; // TTBR0/1/TCR
            if (op1 == 0 and crn == 12 and crm == 0 and op2 == 0) return true; // VBAR
            if (op1 == 0 and crn == 4 and crm == 0 and (op2 == 0 or op2 == 1)) return true; // SPSR/ELR
            if (op1 == 0 and crn == 10 and crm == 2 and op2 == 0) return true; // MAIR
            if (op1 == 0 and crn == 13 and crm == 0 and op2 == 4) return true; // TPIDR_EL1
            if (op1 == 0 and crn == 1 and crm == 0 and op2 == 2) return true; // CPACR
            if (op1 == 0 and crn == 4 and crm == 1 and op2 == 1) return true; // SP_EL1 real
            if (op1 == 0 and crn == 4 and crm == 2 and op2 == 2) return true; // CurrentEL
            if (op1 == 0 and crn == 5 and crm == 2 and op2 == 0) return false; // ESR needs pending logic
            if (op1 == 0 and crn == 6 and crm == 0 and op2 == 0) return false; // FAR
            return false;
        } else {
            // MSR reg
            if (op1 == 3 and crn == 15 and crm == 0 and op2 == 3) return true; // patched TPIDRRO
            if (op1 == 3 and crn == 13 and crm == 0 and op2 == 2) return true; // TPIDR_EL0
            if (op1 == 3 and crn == 4 and crm == 2 and (op2 == 0 or op2 == 1)) return true; // NZCV/DAIF
            if (op1 == 0 and crn == 15 and crm == 1 and op2 == 0) return true; // SP_EL0 patched
            if (op1 == 0 and crn == 15) return true; // ignore/ID writes
            if (op1 == 0 and crn == 1 and crm == 0 and op2 == 0) return true; // SCTLR
            if (op1 == 0 and crn == 2 and crm == 0 and (op2 == 0 or op2 == 1 or op2 == 2)) return true; // TTBR/TCR
            if (op1 == 0 and crn == 12 and crm == 0 and op2 == 0) return true; // VBAR
            if (op1 == 0 and crn == 4 and crm == 0 and (op2 == 0 or op2 == 1)) return true; // SPSR/ELR
            if (op1 == 0 and crn == 10 and crm == 2 and op2 == 0) return true; // MAIR
            if (op1 == 0 and crn == 13 and crm == 0 and op2 == 4) return true; // TPIDR_EL1
            if (op1 == 0 and crn == 1 and crm == 0 and op2 == 2) return true; // CPACR
            if (op1 == 0 and crn == 4 and crm == 1 and op2 == 1) return true; // SP_EL1
            return false;
        }
    }
    if (op0 == 1 and l == 0) {
        if (op1 == 3 and crn == 7 and crm == 4 and op2 == 1) return true; // DC ZVA
    }
    return false;
}

fn genericReadsGpr(w: u32) bool {
    const l = (w >> 21) & 1;
    const op0 = (w >> 19) & 3;
    if (op0 == 3 and l == 0) return true; // MSR reg
    if (op0 == 1 and l == 0) return true; // DC ZVA (Xt)
    return false;
}
fn genericWritesGpr(w: u32) bool {
    const l = (w >> 21) & 1;
    const op0 = (w >> 19) & 3;
    return op0 == 3 and l == 1; // MRS (incl. patched SP_EL0/ID/TPIDRRO)
}

fn isUnsupportedOp(o: Op) bool {
    return switch (o.h) {
        .generic => false,
        .ldr_v, .ldr_q_i, .ldr_q_w, .ldr_q_r, .str_q_i, .str_q_w, .str_q_r, .ldp_q, .ldp_q_w, .stp_q, .stp_q_w => true,
        .rev1 => o.d == 0 or o.d == 5,
        else => false,
    };
}

fn isMemKind(h: H) bool {
    return switch (h) {
        .ldr8_i, .ldr16_i, .ldr32_i, .ldr64_i, .ldr8_w, .ldr16_w, .ldr32_w, .ldr64_w, .ldr8_r, .ldr16_r, .ldr32_r, .ldr64_r, .str8_i, .str16_i, .str32_i, .str64_i, .str8_w, .str16_w, .str32_w, .str64_w, .str8_r, .str16_r, .str32_r, .str64_r, .ldp32, .ldp64, .ldp32_w, .ldp64_w, .stp32, .stp64, .stp32_w, .stp64_w => true,
        else => false,
    };
}

const SpecSel = struct { ok: bool = false, groups: [8]SpecGroup = undefined, ngroups: u8 = 0 };

fn computeSpec(in_ops: []const Op, pins: PinSel) SpecSel {
    var pin_of_group: [8]u8 = @splat(255);
    var min_off: [8]i64 = @splat(0);
    var max_end: [8]i64 = @splat(0);
    var ng: u8 = 0;
    var nmem: usize = 0;
    for (in_ops) |o| {
        var width: i64 = 0;
        var size_mul: i64 = 1;
        switch (o.h) {
            .ldr8_i, .str8_i => width = 1,
            .ldr16_i, .str16_i => width = 2,
            .ldr32_i, .str32_i => width = 4,
            .ldr64_i, .str64_i => width = 8,
            .ldp32, .stp32 => { width = 4; size_mul = 2; },
            .ldp64, .stp64 => { width = 8; size_mul = 2; },
            .ldr8_r, .ldr16_r, .ldr32_r, .ldr64_r, .str8_r, .str16_r, .str32_r, .str64_r => return .{},
            .ldr8_w, .ldr16_w, .ldr32_w, .ldr64_w, .str8_w, .str16_w, .str32_w, .str64_w, .ldp32_w, .ldp64_w, .stp32_w, .stp64_w, .generic => return .{},
            else => continue,
        }
        nmem += 1;
        if (o.b != 31 and o.b != 29) return .{};
        const pi: u8 = for (0..pins.count) |i| {
            if (pins.slots[i] == o.b) break @intCast(i);
        } else return .{};
        if (pins.written[pi]) return .{};
        const off: i64 = @bitCast(o.imm);
        if (off < std.math.minInt(i32) or off > std.math.maxInt(i32)) return .{};
        var g: usize = 0;
        while (g < ng) : (g += 1) if (pin_of_group[g] == pi) break;
        if (g == ng) {
            if (ng >= pin_of_group.len) return .{};
            pin_of_group[g] = pi;
            min_off[g] = off;
            max_end[g] = off + width * size_mul;
            ng += 1;
        } else {
            if (off < min_off[g]) min_off[g] = off;
            if (off + width * size_mul > max_end[g]) max_end[g] = off + width * size_mul;
        }
    }
    if (nmem == 0 or ng == 0) return .{};
    var res: SpecSel = .{ .ok = true, .ngroups = ng };
    for (0..ng) |g| {
        const span = max_end[g] - min_off[g];
        if (span <= 0 or span > 4096) return .{};
        res.groups[g] = .{
            .pin_index = pin_of_group[g],
            .min_off = @intCast(min_off[g]),
            .limit = @intCast(4096 - span),
        };
    }
    return res;
}

fn computeSpecSeg(in_ops: []const Op) SpecSel {
    var slot_of_group: [8]u8 = @splat(0);
    var min_off: [8]i64 = @splat(0);
    var max_end: [8]i64 = @splat(0);
    var ng: u8 = 0;
    var nmem: usize = 0;
    for (in_ops) |o| {
        var width: i64 = 0;
        var size_mul: i64 = 1;
        switch (o.h) {
            .ldr8_i, .str8_i => width = 1,
            .ldr16_i, .str16_i => width = 2,
            .ldr32_i, .str32_i => width = 4,
            .ldr64_i, .str64_i => width = 8,
            .ldp32, .stp32 => { width = 4; size_mul = 2; },
            .ldp64, .stp64 => { width = 8; size_mul = 2; },
            .ldr8_w, .ldr16_w, .ldr32_w, .ldr64_w, .str8_w, .str16_w, .str32_w, .str64_w, .ldp32_w, .ldp64_w, .stp32_w, .stp64_w, .generic => return .{},
            .ldr8_r, .ldr16_r, .ldr32_r, .ldr64_r, .str8_r, .str16_r, .str32_r, .str64_r => return .{},
            else => continue,
        }
        nmem += 1;
        if (o.b != 31 and o.b != 29) return .{};
        const off: i64 = @bitCast(o.imm);
        if (off < std.math.minInt(i32) or off > std.math.maxInt(i32)) return .{};
        var g: usize = 0;
        while (g < ng) : (g += 1) if (slot_of_group[g] == o.b) break;
        if (g == ng) {
            if (ng >= slot_of_group.len) return .{};
            slot_of_group[g] = o.b;
            min_off[g] = off;
            max_end[g] = off + width * size_mul;
            ng += 1;
        } else {
            if (off < min_off[g]) min_off[g] = off;
            if (off + width * size_mul > max_end[g]) max_end[g] = off + width * size_mul;
        }
    }
    if (nmem == 0 or ng == 0) return .{};
    var res: SpecSel = .{ .ok = true, .ngroups = ng };
    for (0..ng) |g| {
        const span = max_end[g] - min_off[g];
        if (span <= 0 or span > 4096) return .{};
        res.groups[g] = .{
            .pin_index = 0,
            .base_slot = slot_of_group[g],
            .min_off = @intCast(min_off[g]),
            .limit = @intCast(4096 - span),
        };
    }
    return res;
}

const RegRW = struct { r: u32 = 0, w: u32 = 0 };
fn bitSlot(s: u8) u32 {
    return if (s < 32) @as(u32, 1) << @intCast(s) else 0;
}
fn opRW(o: Op) RegRW {
    const a = bitSlot(o.a);
    const b = bitSlot(o.b);
    const cc = bitSlot(o.c);
    const d = bitSlot(o.d);
    switch (o.h) {
        .nop, .b_f, .goto, .b, .bcond, .bcond_x, .cbz, .cbz_x, .tbz, .tbz_x => {
            return .{ .r = if (o.h == .cbz or o.h == .cbz_x or o.h == .tbz or o.h == .tbz_x) a else 0, .w = 0 };
        },
        .movi => return .{ .w = a },
        .movk => return .{ .r = a | b, .w = a },
        .mov => return .{ .r = b, .w = a },
        .add_i, .logic_i => return .{ .r = b, .w = a },
        .adds_i, .ands_i => return .{ .r = b, .w = if (o.f != 0) a else 0 },
        .add_rr, .addsub_r, .logic_r, .logic_ror => return .{ .r = b | cc, .w = a },
        .adds_rr, .addsubs_r, .ands_r => return .{ .r = b | cc, .w = if (((o.g >> 1) & 1) != 0) a else 0 },
        .ubfm, .sbfm => return .{ .r = b, .w = a },
        .extr, .lslv, .lsrv, .asrv, .rorv => return .{ .r = b | cc, .w = a },
        .bfm => return .{ .r = a | b, .w = a },
        .csel => return .{ .r = b | cc, .w = a },
        .madd, .maddl => return .{ .r = b | cc | d, .w = a },
        .umulh, .smulh => return .{ .r = b | cc, .w = a },
        .rev1 => return .{ .r = b, .w = a },
        .udiv, .sdiv => return .{ .r = b | cc, .w = a },
        .adc => return .{ .r = b | cc, .w = if ((o.g & 4) != 0) a else 0 },
        .ccmp => return .{ .r = b | cc, .w = 0 },
        .ldr8_i, .ldr16_i, .ldr32_i, .ldr64_i => return .{ .r = b, .w = if (o.a != ops.zr) a else 0 },
        .ldr8_r, .ldr16_r, .ldr32_r, .ldr64_r => return .{ .r = b | cc, .w = if (o.a != ops.zr) a else 0 },
        .ldr8_w, .ldr16_w, .ldr32_w, .ldr64_w => return .{ .r = b, .w = (if (o.a != ops.zr) a else 0) | b },
        .str8_i, .str16_i, .str32_i, .str64_i => return .{ .r = a | b, .w = 0 },
        .str8_r, .str16_r, .str32_r, .str64_r => return .{ .r = a | b | cc, .w = 0 },
        .str8_w, .str16_w, .str32_w, .str64_w => return .{ .r = a | b, .w = b },
        .ldp32, .ldp64 => return .{ .r = b, .w = (if (o.a != ops.zr) a else 0) | (if (o.c != ops.zr) cc else 0) },
        .ldp32_w, .ldp64_w => return .{ .r = b, .w = (if (o.a != ops.zr) a else 0) | (if (o.c != ops.zr) cc else 0) | b },
        .stp32, .stp64 => return .{ .r = a | b | cc, .w = 0 },
        .stp32_w, .stp64_w => return .{ .r = a | b | cc, .w = b },
        .bl, .bl_f => return .{ .r = 0, .w = bitSlot(30) },
        .blr => return .{ .r = b, .w = bitSlot(30) },
        .br => return .{ .r = b, .w = 0 },
        .generic => return .{ .r = 0xffff_ffff, .w = 0 },
        else => return .{ .r = 0xffff_ffff, .w = 0 },
    }
}
fn firstAccessWriteOnly(in_ops: []const Op, start: usize, slot: u8) bool {
    const bit = bitSlot(slot);
    if (bit == 0) return false;
    var i = start;
    while (i < in_ops.len) : (i += 1) {
        const rw = opRW(in_ops[i]);
        if ((rw.r & bit) != 0) return false;
        if ((rw.w & bit) != 0) return true;
    }
    return false;
}
fn firstAccessWriteOnlyFrom(in_ops: []const Op, slot: u8) bool {
    return firstAccessWriteOnly(in_ops, 0, slot);
}
fn hostPtrEligible(in_ops: []const Op) bool {
    for (in_ops) |o| {
        if (isMemKind(o.h)) {
            switch (o.h) {
                .ldr8_w, .ldr16_w, .ldr32_w, .ldr64_w, .str8_w, .str16_w, .str32_w, .str64_w, .ldp32_w, .ldp64_w, .stp32_w, .stp64_w => return false,
                .ldr8_r, .ldr16_r, .ldr32_r, .ldr64_r, .str8_r, .str16_r, .str32_r, .str64_r => return false,
                else => {},
            }
            if (o.a == 31 or o.a == 29 or o.c == 31 or o.c == 29) return false;
            if (o.b != 31 and o.b != 29) return false;
        } else {
            switch (o.h) {
                .nop, .movi, .movk, .b_f, .goto, .b, .bcond, .bcond_x, .cbz, .cbz_x, .tbz, .tbz_x, .ccmp => {},
                .generic => return false,
                else => if (slotTouched(o, 31) or slotTouched(o, 29)) return false,
            }
        }
    }
    return true;
}

fn r10PinEligible(in_ops: []const Op) bool {
    for (in_ops) |o| {
        if (o.h == .generic) return false;
    }
    return true;
}

fn hostptr15Eligible(in_ops: []const Op) bool {
    for (in_ops) |o| {
        switch (o.h) {
            .nop, .movi, .add_i, .add_rr, .logic_ror, .madd, .ubfm,
            .ldr8_i, .ldr16_i, .ldr32_i, .ldr64_i, .str8_i, .str16_i, .str32_i, .str64_i,
            .ldp32, .ldp64, .stp32, .stp64, .bcond, .bcond_x => {},
            .mov => {
                const w32 = o.imm == 0xffff_ffff;
                const all64 = o.imm == std.math.maxInt(u64);
                if (!w32 and !all64) return false;
            },
            .movk => {
                if (o.imm > 0xffff_ffff) return false;
            },
            .adds_rr => {
                if ((o.g & 8) != 0) return false; // 32-bit add-form path uses RCX
            },
            .addsub_r => {
                if (!(o.e == 0 and o.imm == std.math.maxInt(u64) and o.d <= 3)) return false;
            },
            .logic_r => {
                const w32 = o.g & 8 != 0;
                const plain = o.d == 0 and o.e == 0 and
                    (o.imm == std.math.maxInt(u64) or (w32 and o.imm == 0xffff_ffff));
                const inv = (o.g >> 2) & 1 != 0;
                const m1 = o.g & 1 != 0;
                const m2 = (o.g >> 1) & 1 != 0;
                if (!plain) return false;
                if (inv and !(m1 and !m2)) return false;
            },
            .extr => {
                if (o.b != o.c) return false;
            },
            else => return false,
        }
    }
    return true;
}

fn r8PinEligible(in_ops: []const Op) bool {
    for (in_ops) |o| switch (o.h) {
        .nop, .movi, .movk, .mov, .add_i, .adds_i, .logic_i, .ands_i, .addsub_r, .addsubs_r, .add_rr, .adds_rr, .logic_r, .logic_ror, .ands_r, .ubfm, .sbfm, .extr, .lslv, .lsrv, .asrv, .rorv, .madd, .ccmp, .b_f, .goto, .b, .bcond, .bcond_x, .cbz, .cbz_x, .tbz, .tbz_x, .ldr8_i, .ldr16_i, .ldr32_i, .ldr64_i, .str8_i, .str16_i, .str32_i, .str64_i, .ldp32, .ldp64, .stp32, .stp64 => {},
        else => return false,
    };
    return true;
}

const OptValKind = enum(u8) { imm, reg, mem };
fn optCon(cm: u32, s: u8) bool {
    return s < 32 and ((cm >> @intCast(s)) & 1) != 0;
}
fn optPin(pm: u32, s: u8) bool {
    return s < 31 and ((pm >> @intCast(s)) & 1) != 0;
}
fn optShare(a: u8, b: u8) bool {
    return a == b;
}
fn estimateOpCost(o: Op, pm: u32, cm: u32) u16 {
    const a = o.a;
    const b = o.b;
    const cc = o.c;
    const d = o.d;
    switch (o.h) {
        .nop, .movi, .movk => return 0,
        .add_rr => {
            const sub = (o.g & 1) != 0;
            const pa = optPin(pm, a);
            if (pa) {
                const getVal = struct {
                    fn f(em_pm: u32, em_cm: u32, slot: u8, dst_slot: u8) OptValKind {
                        if (slot == ops.zr) return .imm;
                        if (slot == dst_slot) {
                            if (optCon(em_cm, slot)) return .imm;
                            return .reg;
                        }
                        if (optCon(em_cm, slot)) return .imm;
                        if (optPin(em_pm, slot)) return .reg;
                        return .mem;
                    }
                }.f;
                const vb = getVal(pm, cm, b, a);
                const vc = getVal(pm, cm, cc, a);
                if (!sub) {
                    if (vb != .mem and vc != .mem) return 1;
                } else {
                    if (vb == .reg and vc == .imm) return 1;
                    if (vb == .imm and vc == .imm) return 1;
                }
            }
            var cost: u16 = 0;
            if (pa and optCon(cm, a) and (a == b or a == cc)) cost += 1;
            const c_const = optCon(cm, cc);
            const pc = optPin(pm, cc);
            if (pa) {
                if (a == b) return cost + 1;
                if (a == cc) return cost + (if (!sub) @as(u16, 1) else 2);
                if ((!sub) and pc and !optCon(cm, b) and optPin(pm, b)) return cost + 1;
                return cost + 2;
            } else {
                if ((!sub) and pc and !optCon(cm, b) and optPin(pm, b)) return cost + 2;
                _ = c_const;
                return cost + 3;
            }
        },
        .logic_r => {
            const inv = ((o.g >> 2) & 1) != 0;
            const m1 = (o.g & 1) != 0;
            const m2 = ((o.g >> 1) & 1) != 0;
            var cost: u16 = 0;
            if (optPin(pm, a) and optCon(cm, a) and (a == b or a == cc)) cost += 1;
            if (inv and m1 and !m2 and !optCon(cm, b) and !optCon(cm, cc)) {
                const bzr = b == ops.zr;
                const czr = cc == ops.zr;
                const pc = (!czr) and optPin(pm, cc) and !optCon(cm, cc);
                const pb = (!bzr) and optPin(pm, b) and !optCon(cm, b);
                const pa = optPin(pm, a) and !optCon(cm, a);
                if (pa) {
                    if (a == cc) {
                        if (bzr) return cost + 1;
                        if (pb) return cost + 1;
                        return cost + 2;
                    } else if (a == b) {
                        if (czr) return cost + 1;
                        if (pc) return cost + 1;
                        return cost + 2;
                    } else {
                        if (czr or bzr) return cost + 1;
                        if (pc) return cost + (if (pb) @as(u16, 1) else 1);
                        return cost + 2;
                    }
                } else return cost + 3;
            }
            if (!inv) {
                if (optPin(pm, a)) {
                    if (a == b) return cost + 1;
                    if (a == cc) return cost + 1;
                    return cost + 2;
                } else return cost + 3;
            }
            return cost + 3;
        },
        .logic_ror => {
            var cost: u16 = 0;
            if (optPin(pm, a) and optCon(cm, a) and (a == b or a == cc)) cost += 1;
            const pc = optPin(pm, cc) and !optCon(cm, cc);
            if (optPin(pm, a)) {
                const rot: u16 = if (pc) 1 else 2;
                if (a == cc and a != b) return cost + 2;
                if (a == b and a != cc) return cost + rot + 1;
                if (a != b and a != cc) return cost + rot + 1;
                return cost + 2;
            } else {
                const rot: u16 = if (pc) 1 else 2;
                return cost + rot + 2;
            }
        },
        .madd => {
            const d_zr = d == ops.zr;
            var cost: u16 = 0;
            if (optPin(pm, a) and optCon(cm, a) and (a == b or a == cc or ((!d_zr) and a == d))) cost += 1;
            if (optPin(pm, a)) {
                if (d_zr) {
                    if (a == b or a == cc) return cost + 1;
                    return cost + 2;
                }
                const ad = (!d_zr) and a == d;
                const ab = a == b;
                const ac = a == cc;
                if (ad) {
                    if (ab or ac) return cost + 3;
                    if ((optCon(cm, cc) and !optCon(cm, b) and b != ops.zr) or
                        (optCon(cm, b) and !optCon(cm, cc) and cc != ops.zr)) return cost + 2;
                    return cost + 3;
                }
                if (ab or ac) return cost + 2;
                if (optCon(cm, b) or optCon(cm, cc)) return cost + 2;
                return cost + 3;
            } else {
                if (optCon(cm, a) and (a == b or a == cc or ((!d_zr) and a == d))) cost += 1;
                if (d_zr) {
                    if (optCon(cm, b) or optCon(cm, cc)) return cost + 2;
                    return cost + 3;
                }
                if (optCon(cm, b) or optCon(cm, cc)) return cost + 3;
                return cost + 4;
            }
        },
        .ldr32_i, .ldr64_i => {
            return if (optPin(pm, a) or a == ops.zr) 1 else 2;
        },
        .str32_i, .str64_i => {
            return if (optCon(cm, a) or optPin(pm, a)) 1 else 2;
        },
        .ldp32, .ldp64 => {
            var cost: u16 = 0;
            cost += if (optPin(pm, a) or a == ops.zr) 1 else 2;
            cost += if (optPin(pm, cc) or cc == ops.zr) 1 else 2;
            return cost;
        },
        .stp32, .stp64 => {
            var cost: u16 = 0;
            cost += if (optCon(cm, a) or optPin(pm, a)) 1 else 2;
            cost += if (optCon(cm, cc) or optPin(pm, cc)) 1 else 2;
            return cost;
        },
        .extr => {
            if (optCon(cm, b)) return 1;
            const pb = optPin(pm, b);
            const pa = optPin(pm, a);
            if (pb and pa) return 1;
            if (pb and !pa) return 2;
            if (!pb and pa) return 2;
            return 3;
        },
        .mov => {
            const w32 = o.imm == 0xffff_ffff;
            const all64 = o.imm == 0xffff_ffff_ffff_ffff;
            const src_const = optCon(cm, b);
            const src_pin = optPin(pm, b);
            const dst_pin = optPin(pm, a);
            if (src_const) return 0;
            if ((all64 or w32) and src_pin and dst_pin) return 1;
            if (all64 or w32) {
                if (dst_pin) return 1;
                if (all64 and src_pin) return 1;
                return 2;
            } else {
                if (dst_pin) return 2;
                return 3;
            }
        },
        .addsub_r => {
            const pa = optPin(pm, a);
            const pb = optPin(pm, b);
            const pc = optPin(pm, cc);
            if (pa and a == b and (pc or optCon(cm, cc))) return 1;
            if (pa and a != b) {
                if (pb and pc) return if (d != 0) 3 else 2;
                return 3;
            }
            if (pa and a == cc and d != 0 and (o.g & 1) != 0) return 3;
            return 3;
        },
        .add_i => {
            const pa = optPin(pm, a);
            const pb = optPin(pm, b);
            if (pa and a == b) {
                if (optCon(cm, a)) return 2;
                return 1;
            }
            if (pa) return if (a != b) 2 else 1;
            if (a == b and !optCon(cm, a)) return 1;
            return if (pb or optCon(cm, b)) 2 else 3;
        },
        .ubfm => {
            const pa = optPin(pm, a);
            const pb = optPin(pm, b) and !optCon(cm, b);
            if (optCon(cm, b)) return 1;
            if (pa and a == b) return 1;
            if (pa and pb) return 2;
            if (pa) return 2;
            return if (pb) 2 else 3;
        },
        .adds_rr => return 2,
        .bcond_x => return 1,
        else => {
            // Generic fallback: approximate register-pressure cost using the
            // architectural read/write sets for op kinds not modelled above.
            switch (o.h) {
                .b_f, .goto, .b, .bcond, .cbz, .cbz_x, .tbz, .tbz_x => return 1,
                .ldr8_i, .ldr16_i, .ldr32_i, .ldr64_i => return if (optPin(pm, a)) 1 else 2,
                .str8_i, .str16_i, .str32_i, .str64_i => return if (optCon(cm, a) or optPin(pm, a)) 1 else 2,
                else => {
                    const pa = optPin(pm, a);
                    return if (pa) 2 else 3;
                },
            }
        },
    }
}

fn optChunkCost(in_ops: []const Op, cmasks: []const u32, l: usize, r: usize, pm: u32) u32 {
    var cost: u32 = 0;
    var k = l;
    while (k < r) : (k += 1) cost += estimateOpCost(in_ops[k], pm, cmasks[k]);
    return cost;
}

fn optBoundaryCost(k: usize, oldm: u32, newm: u32, dirty: u32, cm: u32, wo: u32) u32 {
    _ = k;
    _ = dirty;
    const low31: u32 = (@as(u32, 1) << 31) - 1;
    var cost: u32 = 0;
    var dropped = (oldm & ~newm) & low31;
    while (dropped != 0) {
        const s: u8 = @intCast(@ctz(dropped));
        dropped &= dropped - 1;
        const bit = @as(u32, 1) << @intCast(s);
        if (!optCon(cm, s) and (wo & bit) == 0) cost += 1;
    }
    var added = (newm & ~oldm) & low31;
    while (added != 0) {
        const s: u8 = @intCast(@ctz(added));
        added &= added - 1;
        const bit = @as(u32, 1) << @intCast(s);
        if (!optCon(cm, s) and (wo & bit) == 0) cost += 1;
    }
    return cost;
}

fn optLocalCost(ci: usize, mask: u32, nch: usize, masks: []const u32, in_ops: []const Op, cm: []const u32, bounds: []const usize, written: []const u32, wo: []const u32) u32 {
    var cost = optChunkCost(in_ops, cm, bounds[ci], bounds[ci + 1], mask);
    if (nch <= 1) return cost;
    if (ci == 0) {
        // Edge entering chunk 0 across the loop backedge.
        cost += optBoundaryCost(0, masks[nch - 1], mask, written[nch - 1] & masks[nch - 1], cm[0], wo[0]);
        cost += optBoundaryCost(bounds[1], mask, masks[1], written[0] & mask, cm[bounds[1]], wo[bounds[1]]);
    } else if (ci == nch - 1) {
        cost += optBoundaryCost(bounds[ci], masks[ci - 1], mask, written[ci - 1] & masks[ci - 1], cm[bounds[ci]], wo[bounds[ci]]);
        cost += optBoundaryCost(0, mask, masks[0], written[ci] & mask, cm[0], wo[0]);
    } else {
        cost += optBoundaryCost(bounds[ci], masks[ci - 1], mask, written[ci - 1] & masks[ci - 1], cm[bounds[ci]], wo[bounds[ci]]);
        cost += optBoundaryCost(bounds[ci + 1], mask, masks[ci + 1], written[ci] & mask, cm[bounds[ci + 1]], wo[bounds[ci + 1]]);
    }
    return cost;
}

fn optimizeHostMaps(in_ops: []const Op, const_before: []const u32, head_slots_in: [15]u8, max_pins: u8, out: *[32][15]u8) usize {
    const n = in_ops.len;
    const phase_chunk: usize = 28;
    const nch: usize = if (n == 0) 1 else @max(@as(usize, 1), (n + phase_chunk / 2) / phase_chunk);
    if (nch > 32) {
        out[0] = head_slots_in;
        return 1;
    }
    const chunk_bound = struct {
        fn f(ci: usize, nc: usize, nn: usize) usize {
            const v = (ci + 1) * nn / nc;
            return if (v > nn) nn else v;
        }
    }.f;
    var bounds: [33]usize = undefined;
    for (0..nch + 1) |i| bounds[i] = if (i == 0) 0 else chunk_bound(i - 1, nch, n);
    const bounds_s = bounds[0 .. nch + 1];
    var init_slots: [32][15]u8 = undefined;
    init_slots[0] = head_slots_in;
    const empty_slots = [_]u8{255} ** 15;
    var ci: usize = 1;
    while (ci < nch) : (ci += 1) {
        const k = bounds[ci];
        const end = bounds[ci + 1];
        const extra = if (ci == nch - 1) head_slots_in else empty_slots;
        const bonus: u16 = if (ci == nch - 1) 5 else 0;
        const nxt = chunkPinSel(in_ops[k..end], init_slots[ci - 1], max_pins, extra, bonus, true, null);
        init_slots[ci] = nxt.slots;
    }
    var masks: [32]u32 = undefined;
    ci = 0;
    while (ci < nch) : (ci += 1) {
        var m: u32 = 0;
        for (0..max_pins) |j| {
            const sl = init_slots[ci][j];
            if (sl < 31) m |= @as(u32, 1) << @intCast(sl);
        }
        masks[ci] = m;
    }
    const low31: u32 = (@as(u32, 1) << 31) - 1;
    var written: [32]u32 = .{0} ** 32;
    ci = 0;
    while (ci < nch) : (ci += 1) {
        var wm: u32 = 0;
        var k = bounds[ci];
        while (k < bounds[ci + 1]) : (k += 1) {
            const o = in_ops[k];
            if (o.h == .movi or o.h == .movk or o.h == .nop) continue;
            if (o.h == .mov and optCon(const_before[k], o.b)) continue;
            const rw = opRW(o);
            wm |= rw.w & low31;
        }
        written[ci] = wm;
    }
    var wo_arr: [601]u32 = undefined;
    wo_arr[n] = 0;
    var wom: u32 = 0;
    var wk: usize = n;
    while (wk > 0) {
        wk -= 1;
        const rw = opRW(in_ops[wk]);
        const r = rw.r & low31;
        const w = rw.w & low31;
        wom = (wom & ~r) | (w & ~r);
        wo_arr[wk] = wom;
    }
    const slots_allowed = [_]u8{0} ** 0;
    _ = slots_allowed;
    // Coordinate descent over single pin swaps.
    var pass: usize = 0;
    while (pass < 6) : (pass += 1) {
        var changed = false;
        ci = 0;
        while (ci < nch) : (ci += 1) {
            var inner: usize = 0;
            while (inner < 64) : (inner += 1) {
                const cur = masks[ci];
                var best_mask = cur;
                var best_cost = optLocalCost(ci, cur, nch, masks[0..nch], in_ops, const_before, bounds_s, written[0..nch], wo_arr[0 .. n + 1]);
                var os: u8 = 0;
                while (os < 31) : (os += 1) {
                    if (os == 29) continue;
                    if ((cur & (@as(u32, 1) << @intCast(os))) == 0) continue;
                    var ns: u8 = 0;
                    while (ns < 31) : (ns += 1) {
                        if (ns == 29) continue;
                        if ((cur & (@as(u32, 1) << @intCast(ns))) != 0) continue;
                        const nm = (cur & ~(@as(u32, 1) << @intCast(os))) | (@as(u32, 1) << @intCast(ns));
                        const cc = optLocalCost(ci, nm, nch, masks[0..nch], in_ops, const_before, bounds_s, written[0..nch], wo_arr[0 .. n + 1]);
                        if (cc < best_cost) {
                            best_cost = cc;
                            best_mask = nm;
                        }
                    }
                }
                if (best_mask == cur) break;
                masks[ci] = best_mask;
                changed = true;
            }
        }
        if (!changed) break;
    }
    // Convert optimized bitsets back to ordered pin slot arrays, keeping
    // shared slots at the same host-register index across boundaries.
    var prev_slots = [_]u8{255} ** 15;
    ci = 0;
    while (ci < nch) : (ci += 1) {
        const m = masks[ci];
        var ns = [_]u8{255} ** 15;
        var used: u32 = 0;
        if (ci == 0) {
            for (0..max_pins) |j| {
                const sl = head_slots_in[j];
                if (sl < 31 and (m & (@as(u32, 1) << @intCast(sl))) != 0 and
                    (used & (@as(u32, 1) << @intCast(sl))) == 0)
                {
                    ns[j] = sl;
                    used |= @as(u32, 1) << @intCast(sl);
                }
            }
        } else {
            for (0..max_pins) |j| {
                const sl = prev_slots[j];
                if (sl < 31 and (m & (@as(u32, 1) << @intCast(sl))) != 0) {
                    ns[j] = sl;
                    used |= @as(u32, 1) << @intCast(sl);
                }
            }
            // Prefer assigning newly (re)introduced slots to the same index
            // they occupy in the head map, which shortens the loop-backedge
            // register permutation.
            var idx_used = [_]bool{false} ** 15;
            for (0..max_pins) |j| {
                if (ns[j] != 255) idx_used[j] = true;
            }
            var hsi: usize = 0;
            while (hsi < max_pins) : (hsi += 1) {
                const hsl = head_slots_in[hsi];
                if (hsl >= 31 or idx_used[hsi]) continue;
                const hbit = @as(u32, 1) << @intCast(hsl);
                if ((m & hbit) == 0 or (used & hbit) != 0) continue;
                ns[hsi] = hsl;
                used |= hbit;
                idx_used[hsi] = true;
            }
        }
        var s: u8 = 0;
        for (0..max_pins) |j| {
            if (ns[j] != 255) continue;
            while (s < 31) : (s += 1) {
                if (s == 29) continue;
                const bit = @as(u32, 1) << @intCast(s);
                if ((m & bit) != 0 and (used & bit) == 0) break;
            }
            if (s >= 31) break;
            ns[j] = s;
            used |= @as(u32, 1) << @intCast(s);
            s += 1;
        }
        out[ci] = ns;
        prev_slots = ns;
    }
    return nch;
}
pub fn compileBlockEx(in_ops: []const Op, buf: []u8, start_pc: u64, end_pc: u64, opts: CompileOpts) EmitError!CompileResult {
    var opt_buf: [600]Op = undefined;
    if (in_ops.len > opt_buf.len) return error.BufferTooSmall;
    @memcpy(opt_buf[0..in_ops.len], in_ops);
    const len = in_ops.len;
    if (opts.chain) {
        var i: usize = 0;
        while (i < len) : (i += 1) {
            if (opt_buf[i].h != .movi or opt_buf[i].a >= 32) continue;
            const slot = opt_buf[i].a;
            var j = i + 1;
            while (j < len) : (j += 1) {
                const o2 = opt_buf[j];
                if (o2.h == .movk and o2.a == slot) {
                    const val: u64 = (@as(u64, o2.e) | (@as(u64, o2.f) << 8)) << @intCast(o2.d);
                    opt_buf[i].imm = (opt_buf[i].imm & o2.imm) | val;
                    opt_buf[j].h = .nop;
                    continue;
                }
                if (!isPureAlu(o2.h)) break;
                if (slotTouched(o2, slot)) break;
            }
        }
    }
    const ops_in: []const Op = opt_buf[0..len];
    var cb_arr: [600]u32 = undefined;
    buildConstBefore(ops_in, cb_arr[0..len]);
    const const_before: []const u32 = cb_arr[0..len];
    const hp_ok = opts.chain and opts.loop_region and have_fsgsbase and !opts.no_hostptr and hostPtrEligible(ops_in);
    const empty_slots = [_]u8{255} ** 15;
    const phase_chunk: usize = 28;
    const nchunks: usize = if (len == 0) 1 else @max(@as(usize, 1), (len + phase_chunk / 2) / phase_chunk);
    const chunk_bound = struct {
        fn f(ci: usize, nc: usize, n: usize) usize {
            const v = (ci + 1) * n / nc;
            return if (v > n) n else v;
        }
    }.f;
    var pins: PinSel = .{};
    var spec: SpecSel = .{};
    var hostptr = false;
    var host_max_pins: u8 = 12;
    if (opts.chain) {
        if (hp_ok) {
            const c0 = chunk_bound(0, nchunks, len);
            host_max_pins = if (have_bmi2 and r8PinEligible(ops_in))
                (if (hostptr15Eligible(ops_in)) @as(u8, 15) else @as(u8, 14))
            else 12;
            const empty = [_]u8{255} ** 15;
            pins = chunkPinSel(ops_in[0..c0], empty, host_max_pins, empty_slots, 0, true, const_before[0..c0]);
            spec = computeSpecSeg(ops_in);
            hostptr = pins.count == host_max_pins and spec.ok and opts.slot_addr != 0;
            if (hostptr) {
                for (0..15) |i| {
                    const sl = pins.slots[i];
                    pins.written[i] = sl != 255 and sl != 31 and sl != 29;
                }
            }
        }
        if (!hostptr) {
            const can8 = opts.rip_rt and r10PinEligible(ops_in);
            const base_pins: u8 = if (can8) 8 else 7;
            const max_pins: u8 = if (opts.loop_region and !opts.no_spec) 9 else base_pins;
            pins = selectPins(ops_in, max_pins);
            spec = if (opts.no_spec) SpecSel{} else computeSpec(ops_in, pins);
            if (!opts.no_spec and opts.loop_region and !spec.ok) {
                pins = selectPins(ops_in, base_pins);
                spec = computeSpec(ops_in, pins);
            }
        }
    }
    var host_maps: [32][15]u8 = undefined;
    var host_nchunks_opt: usize = nchunks;
    if (hostptr) {
        host_nchunks_opt = optimizeHostMaps(ops_in, const_before, pins.slots, host_max_pins, &host_maps);
        pins.slots = host_maps[0];
    }
    var nmem: usize = 0;
    var has_sp = false;
    for (ops_in) |o| if (isMemKind(o.h)) {
        nmem += 1;
        if (o.b == 31) has_sp = true;
    };
    var loop_flags_dead = false;
    if (opts.chain and opts.loop_region and have_bmi2) {
        var first_idx: usize = 0;
        var found = false;
        var first_write = false;
        for (ops_in, 0..) |o, k| {
            switch (o.h) {
                .adds_i, .adds_rr, .addsubs_r, .ands_i, .ands_r => {
                    first_idx = k;
                    found = true;
                    first_write = true;
                    break;
                },
                .ccmp, .adc, .csel, .bcond, .bcond_x => {
                    first_idx = k;
                    found = true;
                    first_write = false;
                    break;
                },
                else => {},
            }
        }
        if (found and first_write) {
            var exit_early = false;
            for (ops_in[0..first_idx]) |o| {
                if (isMemKind(o.h) and !hostptr) {
                    exit_early = true;
                    break;
                }
            }
            loop_flags_dead = !exit_early;
        }
    }
    var e: Emitter = .{
        .buf = buf,
        .start_pc = start_pc,
        .end_pc = end_pc,
        .chain = opts.chain,
        .jit = opts.jit,
        .rt_addr = @intFromPtr(&runtime),
        .rip_rt = opts.rip_rt,
        .ninsn = opts.ninsn,
        .pin_slots = pins.slots,
        .pin_written = pins.written,
        .pin_count = pins.count,
        .use_cache = false,
        .hoist_tlb = opts.chain and nmem >= 4 and !hostptr and !spec.ok,
        .has_mem = nmem > 0,
        .loop_flags_dead = loop_flags_dead,
        .ops_slice = ops_in,
        .spec_mode = spec.ok,
        .spec_groups = spec.groups,
        .spec_ngroups = spec.ngroups,
        .loop_region = opts.loop_region,
        .region_first_ninsn = opts.region_first_ninsn,
        .host_ptr_mode = hostptr,
        .seg_bases = hostptr,
        .no_chain_exit = hostptr,
        .abs_slots = hostptr,
        .slot_addr = opts.slot_addr,
        .pin_has_rsp = hostptr and host_max_pins >= 14,
        .rcx_pinned = hostptr and host_max_pins >= 15,
        .head_slots = pins.slots,
        .head_wo_mask = blk: {
            var m: u32 = 0;
            if (hostptr) {
                for (0..32) |si| {
                    if (firstAccessWriteOnly(ops_in, 0, @intCast(si))) m |= @as(u32, 1) << @intCast(si);
                }
            }
            break :blk m;
        },
    };
    if (opts.chain) {
        try e.emitPrologue();
        e.entry_off = e.pos;
        if (e.hoist_tlb) {
            if (e.rip_rt) {
                try e.loadRip64(R13, @offsetOf(Runtime, "tlb_r"));
                try e.loadRip64(R14, @offsetOf(Runtime, "tlb_w"));
            } else {
                try e.movImm64(RAX, e.rt_addr);
                try e.loadMem64(R13, RAX, @offsetOf(Runtime, "tlb_r"));
                try e.loadMem64(R14, RAX, @offsetOf(Runtime, "tlb_w"));
            }
        }
        if (e.pin_count > 0 and !hostptr) try e.loadPins();
        // Charge this block's guest instructions against the budget left in
        // runtime.left; on underflow the cold stub adds it back and returns
        // code 3 so the driver single-steps the remainder.
        if (e.rip_rt) {
            try e.subRipImm64(Emitter.left_off, @intCast(opts.ninsn));
        } else {
            try e.movImm64(RAX, e.rt_addr);
            try e.subMemImm64(RAX, Emitter.left_off, @intCast(opts.ninsn));
        }
        const rjs = try e.jcc(0x88); // js no_budget
        try e.addEdgePatch(rjs, start_pc, 3, 0, @intCast(opts.ninsn));
        if (hostptr) e.patches[e.npatch - 1].no_spill = true;
        if (hostptr) {
            try e.rawLoadSlot(RAX, 31); // guest sp
            try e.rawLoadSlot(RCX, 29); // guest x29
            var gi: u8 = 0;
            while (gi < e.spec_ngroups) : (gi += 1) {
                const g = e.spec_groups[gi];
                const breg: u8 = if (g.base_slot == 31) RAX else RCX;
                try e.leaSumDisp(R8, breg, R14, g.min_off);
                try e.aluRI(7, R8, @intCast(g.limit), true);
                const rja = try e.jcc(0x87);
                try e.addEdgePatch(rja, start_pc, 5, 0, @intCast(opts.ninsn));
                e.patches[e.npatch - 1].no_spill = true;
            }
            try e.aluRR(0x01, RAX, R13, true); // sp host pointer
            try e.aluRR(0x01, RCX, R13, true); // x29 host pointer
            try e.fsbaseOp(3, RAX); // GS = sp
            try e.fsbaseOp(2, RCX); // FS = x29
            try e.loadPins();
        } else if (e.spec_mode) {
            var gi: u8 = 0;
            while (gi < e.spec_ngroups) : (gi += 1) {
                const g = e.spec_groups[gi];
                try e.leaSumDisp(RCX, Emitter.pin_regs[g.pin_index], R14, g.min_off);
                try e.aluRI(7, RCX, @intCast(g.limit), true);
                const rja = try e.jcc(0x87); // ja fail -> switch to no-spec fallback
                try e.addEdgePatch(rja, start_pc, 5, 0, @intCast(opts.ninsn));
                e.patches[e.npatch - 1].no_spill = true;
            }
        }
        if (opts.loop_region) {
            const direct_head = hostptr and e.loop_flags_dead and have_bmi2;
            var head_jmp_rel: usize = 0;
            const lalign: usize = if (len > 400) 4096 else 64;
            if (direct_head) {
                head_jmp_rel = try e.jmpRel32();
            }
            while (((@intFromPtr(e.buf.ptr) + e.pos) & (lalign - 1)) != 0) try e.byte(0x90);
            if (direct_head) {
                e.loop_head_pos = e.pos;
                var tail_map = host_maps[0];
                if (host_nchunks_opt > 0) tail_map = host_maps[host_nchunks_opt - 1];
                const save_slots = e.pin_slots;
                const save_written = e.pin_written;
                const save_count = e.pin_count;
                const save_fl = e.fl_native;
                e.pin_slots = tail_map;
                e.pin_count = host_max_pins;
                for (0..15) |ti| {
                    const sl = tail_map[ti];
                    e.pin_written[ti] = sl != 255 and sl != 31 and sl != 29;
                }
                e.fl_native = true;
                try e.emitLoopBackEx(false);
                e.fl_native = save_fl;
                e.pin_slots = save_slots;
                e.pin_written = save_written;
                e.pin_count = save_count;
                e.loop_body_pos = e.pos;
                e.patchRelTo(head_jmp_rel, e.loop_body_pos);
            } else {
                e.loop_body_pos = e.pos;
            }
        }
    }
    var pc = start_pc;
    var seg_end: usize = if (hostptr) chunk_bound(0, nchunks, len) else len;
    var seg_idx: usize = 0;
    for (ops_in, 0..) |o, k| {
        if (hostptr and k != 0 and k == seg_end and k < len) {
            seg_idx += 1;
            const next_end = chunk_bound(seg_idx, nchunks, len);
            const old_slots = e.pin_slots;
            const old_written = e.pin_written;
            const old_count = e.pin_count;
            var next: PinSel = .{ .count = host_max_pins };
            var mi: usize = 0;
            while (mi < 15) : (mi += 1) {
                next.slots[mi] = if (seg_idx < host_nchunks_opt) host_maps[seg_idx][mi] else 255;
            }
            // Spill dirty pins whose host register takes a different slot,
            // if the old value is still needed before being overwritten.
            var bi: usize = 0;
            while (bi < old_count) : (bi += 1) {
                if (old_slots[bi] != 255 and next.slots[bi] != old_slots[bi]) {
                    if (old_written[bi] and !e.constValid(old_slots[bi]) and !firstAccessWriteOnly(ops_in, k, old_slots[bi])) {
                        try e.rawStoreSlot(old_slots[bi], Emitter.pin_regs[bi]);
                    }
                }
            }
            // Load incoming pins after all stores, unless the first use is a
            // pure definition.
            bi = 0;
            while (bi < next.count) : (bi += 1) {
                if (next.slots[bi] != 255 and next.slots[bi] != old_slots[bi]) {
                    if (!e.constValid(next.slots[bi]) and !firstAccessWriteOnly(ops_in, k, next.slots[bi])) {
                        try e.rawLoadSlot(Emitter.pin_regs[bi], next.slots[bi]);
                    }
                }
            }
            // Conservative dirty state for all non-base pins.
            bi = 0;
            while (bi < 15) : (bi += 1) {
                const sl = next.slots[bi];
                next.written[bi] = sl != 255 and sl != 31 and sl != 29;
            }
            e.pin_slots = next.slots;
            e.pin_written = next.written;
            e.pin_count = next.count;
            e.hi_zero = 0;
            seg_end = next_end;
        }
        e.op_pc = pc;
        e.op_index = k;
        e.cur_k = k;
        if (isUnsupportedOp(o)) {
            last_error_op = o.h;
            last_error_aux = o.aux();
            return error.UnsupportedOp;
        }
        e.emitOp(o) catch |err| {
            last_error_op = o.h;
            last_error_aux = o.aux();
            return err;
        };
        pc = ops.nextPc(o, pc);
    }
    // Safety fallthrough (all normal paths above exit explicitly).
    if (opts.chain) {
        try e.flushFlags();
        try e.emitConstFlush();
    }
    try e.exitImm(end_pc, 0);
    // Cold exit stubs. Edge stubs may add further fallback patches, so
    // iterate by index up to the growing count.
    var pi: usize = 0;
    while (pi < e.npatch) : (pi += 1) {
        const p = e.patches[pi];
        const rel: i32 = @intCast(@as(i64, @intCast(e.pos)) - (@as(i64, @intCast(p.rel_pos)) + 4));
        std.mem.writeInt(u32, e.buf[p.rel_pos..][0..4], @bitCast(rel), .little);
        try e.emitEdgeStub(p.imm, p.code, p.entry, p.refund, p.const_snap, p.no_spill, p.flush_native, p.saved_flags_rax, p.xmm_flags);
    }
    return .{ .len = e.pos, .entry_off = e.entry_off, .no_chain = hostptr, .needs_fallback = e.spec_mode and !hostptr };
}

pub fn compileBlock(in_ops: []const Op, buf: []u8, start_pc: u64, end_pc: u64) EmitError!usize {
    const r = try compileBlockEx(in_ops, buf, start_pc, end_pc, .{});
    return r.len;
}

// ---------------------------------------------------------------------------
// Code cache + block table
// ---------------------------------------------------------------------------

const pool_size: usize = 64 << 20;
const nsets: usize = 1 << 14;
const nways: usize = 2;
const chain_limit: u32 = 64;

const Entry = struct {
    pc: u64 = 0,
    gen: u64 = 0,
    code: u64 = 0,
    chain_code: u64 = 0,
    hash: u64 = 0,
    end_pc: u64 = 0,
    ninsn: u16 = 0,
    region_ninsn: u16 = 0,
    state: u8 = 0, // 0 empty, 1 counting, 2 compiled, 3 refused, 4 placeholder
    _pad: [3]u8 = .{ 0, 0, 0 },
    count: u32 = 0,
    epoch: u32 = 0,
};
const EntrySet = struct {
    e: [nways]Entry,
    fb: [nways]u64 = .{ 0, 0 },
    fbc: [nways]u64 = .{ 0, 0 },
    victim: u8 = 0,
};

fn blockHash(ops_slice: []const Op, end_pc: u64, ninsn: u16) u64 {
    var h = std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(ops_slice));
    h ^= end_pc *% 0x9e37_79b9_7f4a_7c15;
    h = std.math.rotl(u64, h, 27) ^ (@as(u64, ninsn) *% 0xbf58_476d_1ce4_e5b9);
    return h;
}

const max_region_ops = 590;
const RegionInfo = struct { nops: usize, ninsn: u16, end_pc: u64, hash: u64 };

/// Hash the raw guest words of a same-page region; cheap validation of a
/// superblock without looking up or decoding its member blocks.
fn regionRawHash(cpu: *Cpu, host: u64, ninsn: u16) u64 {
    _ = cpu;
    const ptr: [*]const u8 = @ptrFromInt(@as(usize, @intCast(host)));
    var h = std.hash.Wyhash.hash(0, ptr[0..@as(usize, ninsn) * 4]);
    h ^= @as(u64, ninsn) *% 0x9e37_79b9_7f4a_7c15;
    h = std.math.rotl(u64, h, 23);
    return h;
}

/// Build a linear loop region starting at pc0 from the decoded block cache.
/// Follows trailing synthetic gotos of full blocks (omitting them) and ends
/// with a side-exit branch back to pc0 (inclusive), truncating the rest of
/// that block. Only same-page straight-line code is accepted.
fn buildRegionOps(cpu: *Cpu, pc0: u64, first_ops: []const Op, first_end: u64, first_ninsn: u16, out: []Op) ?RegionInfo {
    var nops: usize = 0;
    var ninsn: usize = 0;
    var cur_pc: u64 = pc0;
    var cur_end: u64 = first_end;
    var cur_ninsn: u16 = first_ninsn;
    var blocks: usize = 0;
    var first_iter = true;
    var tmp: [80]Op = undefined;
    while (true) {
        blocks += 1;
        if (blocks > 16) return null;
        var cur_ops: []const Op = undefined;
        if (first_iter) {
            cur_ops = first_ops;
        } else {
            if ((cur_pc & ~@as(u64, 0xfff)) != (pc0 & ~@as(u64, 0xfff))) return null;
            const nb = cpu.lookupIn(tier.Blocks, cur_pc) catch return null;
            cur_end = nb.end_pc;
            cur_ninsn = nb.ninsn;
            if (nb.n > tmp.len) return null;
            const arena = cpu.opArena(Op);
            const at = cpu.opIndex(nb.op);
            @memcpy(tmp[0..nb.n], arena[at..][0..nb.n]);
            cur_ops = tmp[0..nb.n];
        }
        first_iter = false;
        var had_goto = false;
        var stop_end: ?u64 = null;
        var op_pc: u64 = cur_pc;
        var copied: usize = 0;
        for (cur_ops, 0..) |o, oi| {
            if (o.h == .goto) {
                if (oi + 1 != cur_ops.len or o.imm != cur_end) return null;
                had_goto = true;
                break;
            }
            if ((o.h == .bcond_x or o.h == .bcond) and o.imm == pc0) {
                if (nops == 0 or nops >= out.len) return null;
                out[nops] = o;
                nops += 1;
                ninsn += 1;
                stop_end = op_pc +% 4;
                break;
            }
            switch (o.h) {
                .bcond, .b, .b_f, .bl, .bl_f, .br, .blr, .cbz, .cbz_x, .tbz, .tbz_x, .generic => return null,
                else => {},
            }
            if (nops >= out.len) return null;
            out[nops] = o;
            nops += 1;
            ninsn += 1;
            copied += 1;
            op_pc +%= 4;
        }
        if (stop_end) |se| {
            if (ninsn > 600) return null;
            if (((pc0 & 0xfff) + ninsn * 4) > 4096) return null;
            const nin16: u16 = @intCast(ninsn);
            const h = blockHash(out[0..nops], se, nin16);
            return .{ .nops = nops, .ninsn = nin16, .end_pc = se, .hash = h };
        }
        if (!had_goto) return null;
        if (copied != cur_ninsn) return null;
        cur_pc = cur_end;
        if (cur_pc == pc0) return null;
    }
}

pub const Jit = struct {
    pool: []u8,
    used: usize = 0,
    sets: []EntrySet,
    threshold: u32 = 32,
    verbose: bool = false,
    // stats
    lookups: u64 = 0,
    compiled_execs: u64 = 0,
    interp_blocks: u64 = 0,
    compiled_blocks: u64 = 0,
    refused_blocks: u64 = 0,
    refused_execs: u64 = 0,
    gen_revalidations: u64 = 0,
    handbacks: u64 = 0,
    side_exits: u64 = 0,
    chain_epoch: u32 = 1,
    rip_rt: bool = false,
    chain_breaks: u64 = 0,
    code_pages: [1024]u64 = .{0} ** 1024,
    last_need: u16 = 0,
    last_region: bool = false,
    last_abs: bool = false,
    last_gen: u64 = std.math.maxInt(u64),

    pub fn create(alloc: std.mem.Allocator) !*Jit {
        const self = try alloc.create(Jit);
        errdefer alloc.destroy(self);
        const hint: [*]align(std.heap.page_size_min) u8 = @ptrFromInt(0x2000_0000);
        const pool = std.posix.mmap(hint, pool_size, .{ .READ = true, .WRITE = true, .EXEC = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .FIXED_NOREPLACE = true }, -1, 0) catch
            try std.posix.mmap(null, pool_size, .{ .READ = true, .WRITE = true, .EXEC = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
        errdefer std.posix.munmap(pool);
        const sets = try alloc.alloc(EntrySet, nsets);
        @memset(std.mem.sliceAsBytes(sets), 0);
        self.* = .{ .pool = pool, .sets = sets, .used = 1024 };
        const pool_i = @as(i64, @intCast(@intFromPtr(pool.ptr)));
        const rt_i = @as(i64, @intCast(@intFromPtr(&runtime)));
        const dist = if (pool_i >= rt_i) pool_i - rt_i else rt_i - pool_i;
        self.rip_rt = dist < 0x7fff_0000;
        runtime.sets_ptr = @intFromPtr(sets.ptr);
        return self;
    }

    pub fn destroy(self: *Jit, alloc: std.mem.Allocator) void {
        std.posix.munmap(self.pool);
        alloc.free(self.sets);
        alloc.destroy(self);
    }

    inline fn setOf(pc: u64) usize {
        const h = (pc >> 2) *% 0x9e37_79b9_7f4a_7c15;
        return @intCast(h >> (64 - 14));
    }

    pub fn setSystemAddrs(self: *Jit, tpidr_el1: u64, tpidrro: u64, cpacr: u64) void {
        _ = self;
        runtime.tpidr_el1_ptr = tpidr_el1;
        runtime.tpidrro_ptr = tpidrro;
        runtime.cpacr_ptr = cpacr;
    }

    fn markCodePage(self: *Jit, pc: u64) void {
        const pg: usize = @intCast((pc >> 12) & 0xffff);
        self.code_pages[pg >> 6] |= @as(u64, 1) << @intCast(pg & 63);
    }
    fn hasCodePage(self: *const Jit, pc: u64) bool {
        const pg: usize = @intCast((pc >> 12) & 0xffff);
        return (self.code_pages[pg >> 6] & (@as(u64, 1) << @intCast(pg & 63))) != 0;
    }
    pub fn invalidateRange(self: *Jit, start: u64, end: u64) void {
        if (end <= start) return;
        var p = start >> 12;
        const pe = (end - 1) >> 12;
        var touched = false;
        while (true) {
            if (self.hasCodePage(p << 12)) {
                touched = true;
                break;
            }
            if (p == pe) break;
            p += 1;
            if (end - start > (1 << 24)) {
                touched = true;
                break;
            }
        }
        if (touched) self.invalidateChains();
    }
    fn bumpEpoch(self: *Jit) void {
        self.chain_epoch +%= 1;
        if (self.chain_epoch == 0) self.chain_epoch = 1;
        runtime.epoch = self.chain_epoch;
    }
    pub fn invalidateChains(self: *Jit) void {
        self.bumpEpoch();
    }

    /// Find or create a stable Entry address for a direct-branch target so
    /// the emitter can link an edge to it. Placeholder entries (state 4) only
    /// use empty slots or other placeholders; compiled entries are never
    /// evicted for a placeholder.
    fn linkEntryFor(self: *Jit, pc: u64) ?u64 {
        const set = &self.sets[setOf(pc)];
        for (&set.e) |*en| {
            if (en.state != 0 and en.pc == pc) {
                if (en.state == 3) return null;
                return @intFromPtr(en);
            }
        }
        for (&set.e) |*en| {
            if (en.state == 0) {
                en.* = .{ .pc = pc, .state = 4 };
                return @intFromPtr(en);
            }
        }
        for (&set.e) |*en| {
            if (en.state == 4) {
                en.* = .{ .pc = pc, .state = 4 };
                return @intFromPtr(en);
            }
        }
        return null;
    }

    fn hashBlock(cpu: *Cpu, b: *const Block) u64 {
        const arena = cpu.opArena(Op);
        const at = cpu.opIndex(b.op);
        return blockHash(arena[at..][0..b.n], b.end_pc, b.ninsn);
    }

    const Compiled = struct { code: u64, chain_code: u64, hash: u64, region_ninsn: u16, fallback_code: u64 = 0, fallback_chain_code: u64 = 0 };

    fn compileInto(self: *Jit, cpu: *Cpu, pc: u64, b: *const Block) ?Compiled {
        var first_buf: [80]Op = undefined;
        if (b.n > first_buf.len) return null;
        const arena = cpu.opArena(Op);
        const at = cpu.opIndex(b.op);
        @memcpy(first_buf[0..b.n], arena[at..][0..b.n]);
        const first_end = b.end_pc;
        const first_ninsn = b.ninsn;
        const first_n = b.n;
        const first_host = b.host;
        if (self.used + 16 >= self.pool.len) return null;
        const start = (self.used + 15) & ~@as(usize, 15);
        var res: CompileResult = undefined;
        var out_hash: u64 = 0;
        var out_region_ninsn: u16 = 0;
        var verbose_ninsn = first_ninsn;
        var verbose_end = first_end;
        var done = false;
        var fb_code: u64 = 0;
        var fb_chain: u64 = 0;
        var fb_end: usize = 0;
        var reg_buf: [max_region_ops]Op = undefined;
        last_error_op = null;
        if (buildRegionOps(cpu, pc, first_buf[0..first_n], first_end, first_ninsn, &reg_buf)) |ri| {
            // Region builds invalidate the first Block pointer (lookupIn may
            // reset the op nursery), so rely only on copied data from here.
            if (compileBlockEx(reg_buf[0..ri.nops], self.pool[start..], pc, ri.end_pc, .{ .chain = true, .rip_rt = self.rip_rt, .jit = self, .ninsn = ri.ninsn, .loop_region = true, .region_first_ninsn = first_ninsn, .slot_addr = @intFromPtr(self.pool.ptr) })) |r| {
                res = r;
                out_hash = regionRawHash(cpu, first_host, ri.ninsn);
                out_region_ninsn = ri.ninsn;
                verbose_ninsn = ri.ninsn;
                verbose_end = ri.end_pc;
                done = true;
                if (r.no_chain) {
                    const fb_start = (start + r.len + 15) & ~@as(usize, 15);
                    if (fb_start + 16 < self.pool.len) {
                        if (compileBlockEx(reg_buf[0..ri.nops], self.pool[fb_start..], pc, ri.end_pc, .{ .chain = true, .rip_rt = self.rip_rt, .jit = self, .ninsn = ri.ninsn, .loop_region = true, .region_first_ninsn = first_ninsn, .no_hostptr = true, .no_spec = true })) |fb| {
                            fb_code = @intFromPtr(self.pool.ptr) + fb_start;
                            fb_chain = if (fb.no_chain) 0 else fb_code + fb.entry_off;
                            fb_end = (fb_start + fb.len + 15) & ~@as(usize, 15);
                        } else |_| {}
                    }
                } else if (r.needs_fallback) {
                    const fb_start = (start + r.len + 15) & ~@as(usize, 15);
                    if (fb_start + 16 < self.pool.len) {
                        if (compileBlockEx(reg_buf[0..ri.nops], self.pool[fb_start..], pc, ri.end_pc, .{ .chain = true, .rip_rt = self.rip_rt, .jit = self, .ninsn = ri.ninsn, .loop_region = true, .region_first_ninsn = first_ninsn, .no_hostptr = true, .no_spec = true })) |fb| {
                            fb_code = @intFromPtr(self.pool.ptr) + fb_start;
                            fb_chain = if (fb.no_chain) 0 else fb_code + fb.entry_off;
                            fb_end = (fb_start + fb.len + 15) & ~@as(usize, 15);
                        } else |_| {}
                    }
                }
            } else |_| {}
        }
        if (!done) {
            // first_buf/first_end/first_ninsn are still valid copies.
            last_error_op = null;
            res = compileBlockEx(first_buf[0..first_n], self.pool[start..], pc, first_end, .{ .chain = true, .rip_rt = self.rip_rt, .jit = self, .ninsn = first_ninsn }) catch {
                if (self.verbose) {
                    var dbuf: [256]u8 = undefined;
                    const s = std.fmt.bufPrint(&dbuf, "[jit] refused pc=0x{x} ninsn={d} op={s}\n", .{ pc, first_ninsn, if (last_error_op) |hh| @tagName(hh) else "buffer" }) catch "";
                    _ = std.os.linux.write(2, s.ptr, s.len);
                }
                return null;
            };
            out_hash = blockHash(first_buf[0..first_n], first_end, first_ninsn);
            out_region_ninsn = 0;
            if (res.needs_fallback) {
                const fb_start = (start + res.len + 15) & ~@as(usize, 15);
                if (fb_start + 16 < self.pool.len) {
                    if (compileBlockEx(first_buf[0..first_n], self.pool[fb_start..], pc, first_end, .{ .chain = true, .rip_rt = self.rip_rt, .jit = self, .ninsn = first_ninsn, .no_spec = true })) |fb| {
                        fb_code = @intFromPtr(self.pool.ptr) + fb_start;
                        fb_chain = if (fb.no_chain) 0 else fb_code + fb.entry_off;
                        fb_end = (fb_start + fb.len + 15) & ~@as(usize, 15);
                    } else |_| {}
                }
            }
        }
        var end = start + res.len;
        if (end > self.pool.len) return null;
        if (fb_end > end) end = fb_end;
        self.used = (end + 15) & ~@as(usize, 15);
        if (self.verbose) {
            var dbuf: [256]u8 = undefined;
            const s = std.fmt.bufPrint(&dbuf, "[jit] compiled pc=0x{x} ninsn={d} end=0x{x} bytes={d}\n", .{ pc, verbose_ninsn, verbose_end, res.len }) catch "";
            _ = std.os.linux.write(2, s.ptr, s.len);
        }
        const base = @intFromPtr(self.pool.ptr) + start;
        const ccode: u64 = if (res.no_chain) 0 else base + res.entry_off;
        return .{ .code = base, .chain_code = ccode, .hash = out_hash, .region_ninsn = out_region_ninsn, .fallback_code = fb_code, .fallback_chain_code = fb_chain };
    }

    /// Look up / compile the block at `pc`; returns compiled code pointer or null
    /// for interpreter fallback.
    fn resolveFast(self: *Jit, cpu: *Cpu, pc: u64) ?u64 {
        const set = &self.sets[setOf(pc)];
        var en: *Entry = undefined;
        if (set.e[0].state != 0 and set.e[0].pc == pc) {
            en = &set.e[0];
        } else if (set.e[1].state != 0 and set.e[1].pc == pc) {
            en = &set.e[1];
        } else return null;
        if (en.state != 2) return null;
        const cur_gen = cpu.execGenOf(pc);
        if (en.gen != cur_gen) return null;
        self.lookups += 1;
        en.epoch = self.chain_epoch;
        self.compiled_execs += 1;
        self.last_need = if (en.region_ninsn != 0) en.region_ninsn else en.ninsn;
        self.last_region = en.region_ninsn != 0;
        self.last_abs = en.chain_code == 0;
        return en.code;
    }
    fn resolve(self: *Jit, cpu: *Cpu, pc: u64, b: *const Block) ?u64 {
        self.lookups += 1;
        const set = &self.sets[setOf(pc)];
        const cur_gen = cpu.execGenOf(pc);
        var match: ?*Entry = null;
        for (&set.e) |*en| {
            if (en.state != 0 and en.pc == pc) {
                match = en;
                break;
            }
        }
        if (match == null) {
            var idx: usize = 0;
            if (set.e[0].state == 0) {
                idx = 0;
            } else if (set.e[1].state == 0) {
                idx = 1;
            } else {
                const s0 = set.e[0].state;
                const s1 = set.e[1].state;
                if (s0 == 2 and s1 != 2) {
                    idx = 1;
                } else if (s1 == 2 and s0 != 2) {
                    idx = 0;
                } else {
                    idx = set.victim;
                    set.victim ^= 1;
                }
            }
            const en = &set.e[idx];
            const h = hashBlock(cpu, b);
            en.* = .{ .pc = pc, .gen = cur_gen, .hash = h, .end_pc = b.end_pc, .ninsn = b.ninsn, .state = 1, .count = 0, .code = 0 };
            set.fb[idx] = 0;
            set.fbc[idx] = 0;
            match = en;
        }
        const en = match.?;
        const eidx: usize = if (en == &set.e[0]) 0 else 1;
        if (en.state == 4) {
            const h = hashBlock(cpu, b);
            en.* = .{ .pc = pc, .gen = cur_gen, .hash = h, .end_pc = b.end_pc, .ninsn = b.ninsn, .state = 1, .count = 0, .code = 0, .chain_code = 0, .epoch = 0 };
            set.fb[eidx] = 0;
            set.fbc[eidx] = 0;
        } else if (en.gen != cur_gen) {
            if (en.region_ninsn != 0) {
                const rh = regionRawHash(cpu, b.host, en.region_ninsn);
                if (en.hash == rh) {
                    en.gen = cur_gen;
                    self.gen_revalidations += 1;
                } else {
                    const h = hashBlock(cpu, b);
                    en.* = .{ .pc = pc, .gen = cur_gen, .hash = h, .end_pc = b.end_pc, .ninsn = b.ninsn, .state = 1, .count = 0, .code = 0, .chain_code = 0, .epoch = 0 };
                    set.fb[eidx] = 0;
                    set.fbc[eidx] = 0;
                }
            } else {
                const h = hashBlock(cpu, b);
                if (en.hash == h and en.end_pc == b.end_pc and en.ninsn == b.ninsn) {
                    en.gen = cur_gen;
                    self.gen_revalidations += 1;
                } else {
                    en.* = .{ .pc = pc, .gen = cur_gen, .hash = h, .end_pc = b.end_pc, .ninsn = b.ninsn, .state = 1, .count = 0, .code = 0, .chain_code = 0, .epoch = 0 };
                    set.fb[eidx] = 0;
                    set.fbc[eidx] = 0;
                }
            }
        }
        if (en.state == 2) {
            en.epoch = self.chain_epoch;
            self.compiled_execs += 1;
            self.last_need = if (en.region_ninsn != 0) en.region_ninsn else en.ninsn;
            self.last_region = en.region_ninsn != 0;
            self.last_abs = en.chain_code == 0;
                return en.code;
        }
        if (en.state == 3) {
            self.refused_execs += 1;
            en.count +%= 1;
            self.last_need = 0;
            self.last_region = false;
            self.last_abs = false;
            return null;
        }
        en.count += 1;
        if (en.count >= self.threshold) {
            if (self.compileInto(cpu, pc, b)) |cres| {
                en.code = cres.code;
                en.chain_code = cres.chain_code;
                en.hash = cres.hash;
                en.region_ninsn = cres.region_ninsn;
                set.fb[eidx] = cres.fallback_code;
                set.fbc[eidx] = cres.fallback_chain_code;
                en.epoch = self.chain_epoch;
                en.state = 2;
                self.markCodePage(pc);
                self.compiled_blocks += 1;
                self.compiled_execs += 1;
                self.last_need = if (en.region_ninsn != 0) en.region_ninsn else en.ninsn;
                self.last_region = en.region_ninsn != 0;
                self.last_abs = en.chain_code == 0;
                return cres.code;
            } else {
                en.state = 3;
                self.refused_blocks += 1;
                self.refused_execs += 1;
                self.last_need = 0;
                self.last_region = false;
                return null;
            }
        }
        self.last_need = 0;
        self.last_region = false;
        self.last_abs = false;
        return null;
    }

    /// Substitute for run_mod.run(cpu, regs): the block loop of tier.run with
    /// compiled-block fast path added.
    pub fn runSlice(self: *Jit, cpu: *Cpu, regs: *Regs) u32 {
        if (run_mod.use_ref) return run_mod.run(cpu, regs);
        // Retire chained edges only when the exec generation advanced
        // (code/translation invalidation done by the driver or interpreter).
        if (cpu.priv.gen != self.last_gen) {
            self.last_gen = cpu.priv.gen;
            self.bumpEpoch();
        }
        const start = cpu.budget;
        var left = start;
        runtime.cpu_ptr = @intFromPtr(cpu);
        runtime.slice_start = start;
        defer {
            cpu.budget = left;
            cpu.icount +%= start - left;
        }
        runtime.tlb_r = @intFromPtr(&cpu.priv.tlb_r);
        runtime.tlb_w = @intFromPtr(&cpu.priv.tlb_w);
        runtime.el1_ptr = @intFromPtr(&cpu.priv.a64.el1);
        const irq = cpu.irq_pending;
        if (irq) |p| if (p.* != 0) return tier.stopEvent(cpu, .interrupt, .entry, 0);
        const x: [*]u64 = @ptrCast(&regs.x);
        const h = &cpu.priv.hart;
        const s: c.St = .{ .r = regs, .h = h, .m = cpu };
        const arena = cpu.opArena(Op);
        while (true) {
            if (left == 0) return tier.stopEvent(cpu, .budget, .budget, 0);
            const entry_pc = regs.pc;
            var b_opt: ?*Block = null;
            var code_opt: ?u64 = self.resolveFast(cpu, entry_pc);
            if (code_opt == null) {
                const b = cpu.lookupIn(tier.Blocks, entry_pc) catch |err| return switch (err) {
                    error.Misaligned => event(cpu, .misaligned, 0, entry_pc, 0),
                    error.PageFault => event(cpu, .fault, cpu.priv.fault_access, cpu.priv.fault_addr, 0),
                };
                b_opt = b;
                if (b.ninsn > left) {
                    const e = decode.step(s) catch {
                        cpu.priv.smc = 0;
                        return event(cpu, .fault, cpu.priv.fault_access, cpu.priv.fault_addr, 0);
                    };
                    cpu.priv.smc = 0;
                    switch (e) {
                        .next => left -= 1,
                        .jump => {
                            left -= 1;
                            if (irq) |p| if (p.* != 0) return tier.stopEvent(cpu, .interrupt, .reference, cpu.priv.blocks.pcOf(b));
                        },
                        .trap => {
                            if (h.trap == .counter) {
                                branch.finishCounter(s, cpu.icount +% (start - left));
                                left -= 1;
                                self.bumpEpoch();
                                continue;
                            }
                            if (h.trap == .syscall) left -= 1;
                            return tier.trapEvent(cpu, regs);
                        },
                    }
                    self.bumpEpoch();
                    continue;
                }
                code_opt = self.resolve(cpu, entry_pc, b);
            }
            if (code_opt) |code| {
                const blk_pc = entry_pc;
                if (left < self.last_need) {
                    const e = decode.step(s) catch {
                        cpu.priv.smc = 0;
                        return event(cpu, .fault, cpu.priv.fault_access, cpu.priv.fault_addr, 0);
                    };
                    cpu.priv.smc = 0;
                    switch (e) {
                        .next => left -= 1,
                        .jump => {
                            left -= 1;
                            if (irq) |p| if (p.* != 0) return tier.stopEvent(cpu, .interrupt, .reference, blk_pc);
                        },
                        .trap => {
                            if (h.trap == .counter) {
                                branch.finishCounter(s, cpu.icount +% (start - left));
                                left -= 1;
                                self.bumpEpoch();
                                continue;
                            }
                            if (h.trap == .syscall) left -= 1;
                            return tier.trapEvent(cpu, regs);
                        },
                    }
                    self.bumpEpoch();
                    continue;
                }
                if (self.last_region and self.last_need != 0 and left >= self.last_need) {
                    const rem = left % self.last_need;
                    left -= rem;
                }
                x[ops.zr] = 0;
                runtime.left = left;
                const mirror: [*]u64 = @ptrCast(@alignCast(self.pool.ptr));
                if (self.last_abs) @memcpy(mirror[0..40], x[0..40]);
                const f: *const fn ([*]u64, [*]const u8, [*]const u8) callconv(.c) u32 = @ptrFromInt(@as(usize, @intCast(code)));
                const ret = f(x, @ptrCast(&cpu.priv.tlb_r), @ptrCast(&cpu.priv.tlb_w));
                if (self.last_abs) @memcpy(x[0..40], mirror[0..40]);
                left = runtime.left;
                if (ret < exit_side_base) {
                    if (ret <= 3) {
                        if (ret == 3) self.chain_breaks += 1;
                        if (irq) |p| if (p.* != 0) return tier.stopEvent(cpu, .interrupt, .compiled, blk_pc);
                        continue;
                    }
                    if (ret == 4) return runtime.helper_event;
                    if (ret == 5) {
                        const fpc = runtime.last_pc;
                        const fset = &self.sets[setOf(fpc)];
                        for (&fset.e, 0..) |*ae, ai| {
                            if (ae.state == 2 and ae.pc == fpc and fset.fb[ai] != 0) {
                                ae.code = fset.fb[ai];
                                ae.chain_code = fset.fbc[ai];
                                ae.epoch = self.chain_epoch;
                                break;
                            }
                        }
                        continue;
                    }
                    // unknown code: treat as interpreter block below (should not happen)
                } else if (ret < exit_handback_base) {
                    // early side exit at op k (compiled code already refunded
                    // the unexecuted tail into runtime.left)
                    self.side_exits += 1;
                    if (irq) |p| if (p.* != 0) return tier.stopEvent(cpu, .interrupt, .compiled, blk_pc);
                    continue;
                } else {
                    // hand-back before op k: interpreter finishes this pass.
                    // The chain may have entered a different last block.
                    self.handbacks += 1;
                    const k0: usize = ret - exit_handback_base;
                    const last_pc = runtime.last_pc;
                    var lb: *Block = cpu.lookupIn(tier.Blocks, last_pc) catch blk: {
                        if (last_pc == blk_pc) {
                            if (b_opt) |bb| break :blk bb;
                            break :blk cpu.lookupIn(tier.Blocks, blk_pc) catch return event(cpu, .fault, 0, 0, 0);
                        }
                        return event(cpu, .fault, 0, 0, 0);
                    };
                    var k: usize = k0;
                    while (k >= lb.ninsn) {
                        k -= lb.ninsn;
                        lb = cpu.lookupIn(tier.Blocks, lb.end_pc) catch break;
                    }
                    const lpc = cpu.priv.blocks.pcOf(lb);
                    const lfirst: [*]const Op = arena + cpu.opIndex(lb.op);
                    x[ops.zr] = 0;
                    const gen0 = cpu.priv.gen;
                    const r = opexec.runOps(lfirst + k, x, cpu, lb.end_pc, lpc, lb.ninsn, 0);
                    if (cpu.priv.gen != gen0 or cpu.priv.smc != 0) self.bumpEpoch();
                    if (r.next == .done or r.next == .side) {
                        if (r.next == .side) {
                            const j: usize = (@intFromPtr(r.op) - @intFromPtr(lfirst)) / @sizeOf(Op);
                            left += lb.ninsn - (j + 1);
                        }
                        if (irq) |p| if (p.* != 0) return tier.stopEvent(cpu, .interrupt, .decoded, lpc);
                        continue;
                    }
                    const j: usize = (@intFromPtr(r.op) - @intFromPtr(lfirst)) / @sizeOf(Op);
                    left += lb.ninsn - j;
                    cpu.priv.smc = 0;
                    switch (r.next) {
                        .done, .cont, .side => unreachable,
                        .fault => {
                            regs.pc = tier.pcAt(cpu, lb, j);
                            return event(cpu, .fault, cpu.priv.fault_access, cpu.priv.fault_addr, 0);
                        },
                        .trap => {
                            regs.pc = tier.pcAt(cpu, lb, j);
                            if (h.trap == .syscall) left -= 1;
                            return tier.trapEvent(cpu, regs);
                        },
                        .counter => {
                            regs.pc = tier.pcAt(cpu, lb, j);
                            branch.finishCounter(s, cpu.icount +% (start - left));
                            left -= 1;
                        },
                        .stop => {
                            left -= 1;
                            regs.pc = tier.pcAt(cpu, lb, j + 1);
                        },
                    }
                    if (irq) |p| if (p.* != 0) return tier.stopEvent(cpu, .interrupt, .decoded, lpc);
                    continue;
                }
            }
            // Interpreter path (block not compiled / refused / counting).
            // Compiled code charges its own blocks; the interpreter path
            // charges the full block up front as before.
            const ib = if (b_opt) |bb| bb else cpu.lookupIn(tier.Blocks, regs.pc) catch |err| return switch (err) {
                error.Misaligned => event(cpu, .misaligned, 0, regs.pc, 0),
                error.PageFault => event(cpu, .fault, cpu.priv.fault_access, cpu.priv.fault_addr, 0),
            };
            const ib_first: [*]const Op = arena + cpu.opIndex(ib.op);
            const ib_pc = cpu.priv.blocks.pcOf(ib);
            left -= ib.ninsn;
            self.interp_blocks += 1;
            x[ops.zr] = 0;
            const gen0 = cpu.priv.gen;
            const r = opexec.runOps(ib_first, x, cpu, ib.end_pc, ib_pc, ib.ninsn, left);
            if (cpu.priv.gen != gen0 or cpu.priv.smc != 0) self.bumpEpoch();
            const passes = left - r.left;
            left -= passes;
            if (r.next == .done or r.next == .side) {
                if (r.next == .side) {
                    const j: usize = (@intFromPtr(r.op) - @intFromPtr(ib_first)) / @sizeOf(Op);
                    left += ib.ninsn - (j + 1);
                }
                if (irq) |p| if (p.* != 0) return tier.stopEvent(cpu, .interrupt, .decoded, ib_pc);
                continue;
            }
            const j: usize = (@intFromPtr(r.op) - @intFromPtr(ib_first)) / @sizeOf(Op);
            left += ib.ninsn - j;
            cpu.priv.smc = 0;
            switch (r.next) {
                .done, .cont, .side => unreachable,
                .fault => {
                    regs.pc = tier.pcAt(cpu, ib, j);
                    return event(cpu, .fault, cpu.priv.fault_access, cpu.priv.fault_addr, 0);
                },
                .trap => {
                    regs.pc = tier.pcAt(cpu, ib, j);
                    if (h.trap == .syscall) left -= 1;
                    return tier.trapEvent(cpu, regs);
                },
                .counter => {
                    regs.pc = tier.pcAt(cpu, ib, j);
                    branch.finishCounter(s, cpu.icount +% (start - left));
                    left -= 1;
                },
                .stop => {
                    left -= 1;
                    regs.pc = tier.pcAt(cpu, ib, j + 1);
                },
            }
            if (irq) |p| if (p.* != 0) return tier.stopEvent(cpu, .interrupt, .decoded, ib_pc);
        }
    }

    pub fn report(self: *const Jit) void {
        var buf: [512]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "[jit] lookups={d} compiled_execs={d} interp_blocks={d} compiled_blocks={d} refused_blocks={d} refused_execs={d} gen_reval={d} handbacks={d} side_exits={d} pool_used={d}\n", .{
            self.lookups, self.compiled_execs, self.interp_blocks, self.compiled_blocks, self.refused_blocks, self.refused_execs, self.gen_revalidations, self.handbacks, self.side_exits, self.used,
        }) catch return;
        _ = std.os.linux.write(2, s.ptr, s.len);
    }
};

fn event(cpu: *Cpu, kind: core.Kind, access: u32, addr: u64, insn: u64) u32 {
    cpu.ev = .{ .kind = @intFromEnum(kind), .access = access, .addr = addr, .insn = insn };
    return @intFromEnum(kind);
}
