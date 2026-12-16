// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 SaibaWaipu <SaibaWaipu@users.noreply.github.com>
//! Standalone tests for the x86-64 JIT emitter MVP (a64/jitx86/emit.zig).
//! Run: zig build test.

const std = @import("std");
const ops = @import("a64/ops.zig");
const Op = ops.Op;
const emit = @import("a64/jitx86/emit.zig");

test "jitx86 MVP block executes with interpreter-identical results" {
    const in_ops = [_]Op{
        .{ .h = .movi, .a = 0, .imm = 40 },
        .{ .h = .movi, .a = 1, .imm = 2 },
        .{ .h = .add_rr, .a = 0, .b = 0, .c = 1, .g = 0 },
        .{ .h = .mov, .a = 2, .b = 0, .imm = std.math.maxInt(u64) },
        .{ .h = .add_i, .a = 3, .b = 2, .d = 32, .imm = 1 },
        .{ .h = .movi, .a = 4, .imm = 0x1_0000_0005 },
        .{ .h = .add_i, .a = 5, .b = 4, .d = 32, .imm = 1 },
        .{ .h = .add_rr, .a = 6, .b = 0, .c = 1, .g = 0x9 }, // W sub: 42-2=40
        .{ .h = .nop },
    };
    const mem = try std.posix.mmap(null, 4096, .{ .READ = true, .WRITE = true, .EXEC = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    defer std.posix.munmap(mem);
    const n = try emit.compileBlock(&in_ops, mem, 0);
    try std.testing.expect(n > 10);
    const f: *const fn ([*]u64, [*]u8) callconv(.c) u32 = @ptrCast(mem.ptr);
    var slots: [64]u64 = @splat(0);
    var phys: [16]u8 = @splat(0);
    try std.testing.expectEqual(@as(u32, 0), f(slots[0..].ptr, phys[0..].ptr)); // fallthrough exit 0
    try std.testing.expectEqual(@as(u64, 42), slots[0]);
    try std.testing.expectEqual(@as(u64, 42), slots[2]);
    try std.testing.expectEqual(@as(u64, 43), slots[3]);
    try std.testing.expectEqual(@as(u64, 6), slots[5]); // W-truncated add_i
    try std.testing.expectEqual(@as(u64, 40), slots[6]);
}

fn refAddFlags(a: u64, b: u64, cin: u64) struct { r: u64, f: u32 } {
    const s1 = a +% b;
    const r = s1 +% cin;
    const cy: u64 = @intFromBool(s1 < a) | @intFromBool(r < s1);
    const n = r >> 63;
    const z: u64 = @intFromBool(r == 0);
    const v = ((a ^ r) & (b ^ r)) >> 63;
    return .{ .r = r, .f = @truncate((n << 31) | (z << 30) | (cy << 29) | (v << 28)) };
}

fn runOps(comptime in_ops: []const Op) ![64]u64 {
    const mem = try std.posix.mmap(null, 4096, .{ .READ = true, .WRITE = true, .EXEC = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    defer std.posix.munmap(mem);
    _ = try emit.compileBlock(in_ops, mem, 0);
    const f: *const fn ([*]u64, [*]u8) callconv(.c) u32 = @ptrCast(mem.ptr);
    var slots: [64]u64 = @splat(0);
    slots[33] = 0xabcd_0000_0000_0000; // FPCR high half must survive NZCV writes
    var phys: [16]u8 = @splat(0);
    try std.testing.expectEqual(@as(u32, 0), f(slots[0..].ptr, phys[0..].ptr)); // straight-line fallthrough
    return slots;
}

/// Run a branch program with preset slots; returns exit code + final slots.
fn runBranch(in_ops: []const Op, end_pc: u64, preset: [64]u64) !struct { code: u32, slots: [64]u64 } {
    const mem = try std.posix.mmap(null, 4096, .{ .READ = true, .WRITE = true, .EXEC = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    defer std.posix.munmap(mem);
    _ = try emit.compileBlock(in_ops, mem, end_pc);
    const f: *const fn ([*]u64, [*]u8) callconv(.c) u32 = @ptrCast(mem.ptr);
    var slots = preset;
    var phys: [16]u8 = @splat(0);
    const code = f(slots[0..].ptr, phys[0..].ptr);
    return .{ .code = code, .slots = slots };
}

/// B.cond op for `cond`: d:e = ops.condMask(cond), imm = target.
fn bcondOp(h: ops.H, cond: u4, target: u64) Op {
    const m = ops.condMask(cond);
    return .{ .h = h, .d = @truncate(m), .e = @truncate(m >> 8), .imm = target };
}

test "jitx86 logic_i, movk, logic_r results" {
    const s = try runOps(&[_]Op{
        .{ .h = .movi, .a = 0, .imm = 0xf0f0 },
        .{ .h = .logic_i, .a = 1, .b = 0, .d = 0, .e = 1, .imm = 0x0ff0 }, // AND
        .{ .h = .logic_i, .a = 2, .b = 0, .d = 0, .e = 3, .imm = 0x0f0f }, // ORR
        .{ .h = .movi, .a = 3, .imm = std.math.maxInt(u64) },
        .{ .h = .movk, .a = 3, .d = 16, .e = 0x34, .f = 0x12, .imm = ~(@as(u64, 0xffff) << 16) },
        .{ .h = .movi, .a = 4, .imm = 0x0ff0 },
        .{ .h = .logic_r, .a = 5, .b = 0, .c = 4, .g = 1, .imm = std.math.maxInt(u64) }, // a AND b
    });
    try std.testing.expectEqual(@as(u64, 0x00f0), s[1]);
    try std.testing.expectEqual(@as(u64, 0xffff), s[2]);
    try std.testing.expectEqual(@as(u64, 0xffff_ffff_1234_ffff), s[3]);
    try std.testing.expectEqual(@as(u64, 0x00f0), s[5]);
}

test "jitx86 adds_i NZCV incl. overflow and FPCR preservation" {
    const s = try runOps(&[_]Op{
        .{ .h = .movi, .a = 0, .imm = 0x7fff_ffff_ffff_ffff },
        .{ .h = .adds_i, .a = 1, .b = 0, .d = 0, .e = 0, .f = 1, .imm = 1 },
    });
    const f = refAddFlags(0x7fff_ffff_ffff_ffff, 1, 0);
    try std.testing.expectEqual(@as(u64, 0x8000_0000_0000_0000), s[1]);
    try std.testing.expectEqual(@as(u64, 0xabcd_0000_0000_0000) | f.f, s[33]);
    try std.testing.expectEqual(@as(u32, 0x9000_0000), f.f); // N=1,V=1
}

test "jitx86 adds_i W-form CMP (decoder-style shifted imm)" {
    // CMP W5, #3: B = 3<<32, stored imm = ~B, cin(e)=1, d=32, f=0 (no write).
    const s = try runOps(&[_]Op{
        .{ .h = .movi, .a = 0, .imm = 5 },
        .{ .h = .adds_i, .a = 32, .b = 0, .d = 32, .e = 1, .f = 0, .imm = ~(@as(u64, 3) << 32) },
    });
    const f = refAddFlags(@as(u64, 5) << 32, ~(@as(u64, 3) << 32), 1);
    try std.testing.expectEqual(@as(u64, 0xabcd_0000_0000_0000) | f.f, s[33]);
    try std.testing.expectEqual(@as(u64, 0), s[32]); // ZR slot untouched (pc invariant)
    try std.testing.expectEqual(@as(u64, 0x2000_0000), f.f); // 5-3: C=1 only
}

test "jitx86 adds_rr SUB borrow and no-borrow NZCV" {
    const s = try runOps(&[_]Op{
        .{ .h = .movi, .a = 0, .imm = 5 },
        .{ .h = .movi, .a = 1, .imm = 3 },
        .{ .h = .adds_rr, .a = 2, .b = 0, .c = 1, .g = 0b011 }, // SUBS 5-3
        .{ .h = .adds_rr, .a = 3, .b = 1, .c = 0, .g = 0b011 }, // SUBS 3-5
    });
    try std.testing.expectEqual(@as(u64, 2), s[2]);
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u64) - 1), s[3]);
    // Last op wins NZCV: 3-5 => N=1, C=0.
    try std.testing.expectEqual(@as(u64, 0xabcd_0000_0000_0000) | 0x8000_0000, s[33]);
}

test "jitx86 ands_i W-form N flag from bit31" {
    const s = try runOps(&[_]Op{
        .{ .h = .movi, .a = 0, .imm = 0x8000_0000 },
        .{ .h = .ands_i, .a = 1, .b = 0, .d = 32, .f = 1, .imm = 0xff00_0000 },
    });
    try std.testing.expectEqual(@as(u64, 0x8000_0000), s[1]);
    try std.testing.expectEqual(@as(u64, 0xabcd_0000_0000_0000) | 0x8000_0000, s[33]);
}

test "jitx86 logic_r non-plain hand-back" {
    const in_ops = [_]Op{.{ .h = .logic_r, .a = 0, .b = 1, .c = 2, .d = 3, .imm = std.math.maxInt(u64) }};
    var buf: [256]u8 = undefined;
    try std.testing.expectError(error.UnsupportedOp, emit.compileBlock(&in_ops, &buf, 0));
}

test "jitx86 ld/st flat-PA forms" {
    const in_ops = [_]Op{
        .{ .h = .str64_i, .a = 2, .b = 1, .imm = 0 },
        .{ .h = .str8_i, .a = 2, .b = 1, .imm = 8 },
        .{ .h = .ldr64_i, .a = 4, .b = 1, .imm = 0, .d = 0 },
        .{ .h = .ldr32_i, .a = 5, .b = 1, .imm = 0, .d = 0 },
        .{ .h = .ldr16_i, .a = 6, .b = 1, .imm = 2, .d = 48, .g = 0 }, // sext64
        .{ .h = .ldr8_i, .a = 7, .b = 1, .imm = 7, .d = 56, .g = 1 }, // sext32
        .{ .h = .ldp64, .a = 8, .b = 1, .c = 9, .imm = 16 },
        .{ .h = .stp64, .a = 2, .b = 1, .c = 3, .imm = 32 },
        .{ .h = .ldp32, .a = 10, .b = 1, .c = 11, .imm = 48, .d = 32 }, // LDPSW
    };
    const mem = try std.posix.mmap(null, 4096, .{ .READ = true, .WRITE = true, .EXEC = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    defer std.posix.munmap(mem);
    _ = try emit.compileBlock(&in_ops, mem, 0);
    const f: *const fn ([*]u64, [*]u8) callconv(.c) u32 = @ptrCast(mem.ptr);
    var guest: [8192]u8 = @splat(0);
    std.mem.writeInt(u64, guest[80..88], 0x0123_4567_89ab_cdef, .little);
    std.mem.writeInt(u64, guest[88..96], 0xfedc_ba98_7654_3210, .little);
    std.mem.writeInt(i32, guest[112..116], -12345, .little); // offset 48+64=112
    std.mem.writeInt(i32, guest[116..120], 67890, .little);
    var slots: [64]u64 = @splat(0);
    slots[1] = emit.pa_base + 64;
    slots[2] = 0xaabb_ccdd_eeff_0011;
    slots[3] = 0x0102_0304_0506_0708;
    try std.testing.expectEqual(@as(u32, 0), f(slots[0..].ptr, guest[0..].ptr)); // fallthrough exit 0
    try std.testing.expectEqual(@as(u64, 0xaabb_ccdd_eeff_0011), slots[4]);
    try std.testing.expectEqual(@as(u64, 0xeeff_0011), slots[5]);
    try std.testing.expectEqual(@as(u64, 0xffff_ffff_ffff_eeff), slots[6]);
    try std.testing.expectEqual(@as(u64, 0xffffff_aa), slots[7]);
    try std.testing.expectEqual(@as(u64, 0x0123_4567_89ab_cdef), slots[8]);
    try std.testing.expectEqual(@as(u64, 0xfedc_ba98_7654_3210), slots[9]);
    try std.testing.expectEqual(@as(u64, 0xffff_ffff_ffff_cfc7), slots[10]); // -12345 sext
    try std.testing.expectEqual(@as(u64, 67890), slots[11]);
    var stored: [8]u8 = undefined;
    @memcpy(&stored, guest[96..104]);
    try std.testing.expectEqual(@as(u64, 0xaabb_ccdd_eeff_0011), std.mem.readInt(u64, &stored, .little));
    @memcpy(&stored, guest[104..112]);
    try std.testing.expectEqual(@as(u64, 0x0102_0304_0506_0708), std.mem.readInt(u64, &stored, .little));
    try std.testing.expectEqual(@as(u8, 0x11), guest[72]); // str8 low byte
}

test "jitx86 cbz/cbnz terminator taken and not-taken" {
    const end_pc: u64 = 0x1004;
    var p: [64]u64 = @splat(0);
    // CBZ x5 (a=5, d=0, e=0): slot5=0 taken -> exit1, slot32=imm.
    var r = try runBranch(&[_]Op{.{ .h = .cbz, .a = 5, .imm = 0x2000 }}, end_pc, p);
    try std.testing.expectEqual(@as(u32, 1), r.code);
    try std.testing.expectEqual(@as(u64, 0x2000), r.slots[32]);
    // slot5=7: not taken -> exit0, slot32=end_pc.
    p[5] = 7;
    r = try runBranch(&[_]Op{.{ .h = .cbz, .a = 5, .imm = 0x2000 }}, end_pc, p);
    try std.testing.expectEqual(@as(u32, 0), r.code);
    try std.testing.expectEqual(end_pc, r.slots[32]);
    // CBNZ (d=1): nonzero taken, zero not taken.
    r = try runBranch(&[_]Op{.{ .h = .cbz, .a = 5, .d = 1, .imm = 0x2000 }}, end_pc, p);
    try std.testing.expectEqual(@as(u32, 1), r.code);
    try std.testing.expectEqual(@as(u64, 0x2000), r.slots[32]);
    p[5] = 0;
    r = try runBranch(&[_]Op{.{ .h = .cbz, .a = 5, .d = 1, .imm = 0x2000 }}, end_pc, p);
    try std.testing.expectEqual(@as(u32, 0), r.code);
    try std.testing.expectEqual(end_pc, r.slots[32]);
    // W form (e=32): only low32 tested.
    p[5] = @as(u64, 1) << 32; // low32 = 0 -> CBZ taken
    r = try runBranch(&[_]Op{.{ .h = .cbz, .a = 5, .e = 32, .imm = 0x2000 }}, end_pc, p);
    try std.testing.expectEqual(@as(u32, 1), r.code);
    p[5] = (@as(u64, 1) << 32) | 1; // low32 = 1 -> CBZ not taken
    r = try runBranch(&[_]Op{.{ .h = .cbz, .a = 5, .e = 32, .imm = 0x2000 }}, end_pc, p);
    try std.testing.expectEqual(@as(u32, 0), r.code);
    try std.testing.expectEqual(end_pc, r.slots[32]);
}

test "jitx86 cbz_x side exit skips rest only when taken" {
    const prog = [_]Op{
        .{ .h = .cbz_x, .a = 5, .imm = 0x2000 },
        .{ .h = .movi, .a = 0, .imm = 42 },
        .{ .h = .goto, .imm = 0x3000 },
    };
    var p: [64]u64 = @splat(0); // slot5=0: taken side exit before the movi
    var r = try runBranch(&prog, 0x1008, p);
    try std.testing.expectEqual(@as(u32, 1), r.code);
    try std.testing.expectEqual(@as(u64, 0x2000), r.slots[32]);
    try std.testing.expectEqual(@as(u64, 0), r.slots[0]);
    p[5] = 9; // not taken: movi runs, then the goto exits 1 to 0x3000
    r = try runBranch(&prog, 0x1008, p);
    try std.testing.expectEqual(@as(u32, 1), r.code);
    try std.testing.expectEqual(@as(u64, 0x3000), r.slots[32]);
    try std.testing.expectEqual(@as(u64, 42), r.slots[0]);
}

test "jitx86 bcond EQ/NE/AL/NV from slot33 NZCV" {
    const end_pc: u64 = 0x1004;
    var p: [64]u64 = @splat(0);
    // EQ (cond 0) with Z=1 (slot33=0x4000_0000) taken; Z=0 not taken.
    p[33] = 0x4000_0000;
    var r = try runBranch(&[_]Op{bcondOp(.bcond, 0, 0x2000)}, end_pc, p);
    try std.testing.expectEqual(@as(u32, 1), r.code);
    try std.testing.expectEqual(@as(u64, 0x2000), r.slots[32]);
    p[33] = 0;
    r = try runBranch(&[_]Op{bcondOp(.bcond, 0, 0x2000)}, end_pc, p);
    try std.testing.expectEqual(@as(u32, 0), r.code);
    try std.testing.expectEqual(end_pc, r.slots[32]);
    // NE (cond 1): inverted outcomes.
    p[33] = 0x4000_0000;
    r = try runBranch(&[_]Op{bcondOp(.bcond, 1, 0x2000)}, end_pc, p);
    try std.testing.expectEqual(@as(u32, 0), r.code);
    try std.testing.expectEqual(end_pc, r.slots[32]);
    p[33] = 0;
    r = try runBranch(&[_]Op{bcondOp(.bcond, 1, 0x2000)}, end_pc, p);
    try std.testing.expectEqual(@as(u32, 1), r.code);
    try std.testing.expectEqual(@as(u64, 0x2000), r.slots[32]);
    // AL (14) and NV (15): mask 0xffff, taken whatever NZCV.
    p[33] = 0;
    r = try runBranch(&[_]Op{bcondOp(.bcond, 14, 0x2000)}, end_pc, p);
    try std.testing.expectEqual(@as(u32, 1), r.code);
    try std.testing.expectEqual(@as(u64, 0x2000), r.slots[32]);
    r = try runBranch(&[_]Op{bcondOp(.bcond, 15, 0x2000)}, end_pc, p);
    try std.testing.expectEqual(@as(u32, 1), r.code);
    try std.testing.expectEqual(@as(u64, 0x2000), r.slots[32]);
}

test "jitx86 bcond_x continuation and adds_i -> bcond integration" {
    const end_pc: u64 = 0x1010;
    // SUBS x2, x0, x1 (5-5) materializes Z=1 into slot33; B.EQ taken.
    var p: [64]u64 = @splat(0);
    var prog = [_]Op{
        .{ .h = .movi, .a = 0, .imm = 5 },
        .{ .h = .movi, .a = 1, .imm = 5 },
        .{ .h = .adds_rr, .a = 2, .b = 0, .c = 1, .g = 0b011 },
        bcondOp(.bcond, 0, 0x2000),
    };
    var r = try runBranch(&prog, end_pc, p);
    try std.testing.expectEqual(@as(u32, 1), r.code);
    try std.testing.expectEqual(@as(u64, 0x2000), r.slots[32]);
    try std.testing.expectEqual(@as(u64, 0), r.slots[2]);
    try std.testing.expectEqual(@as(u64, 1), (r.slots[33] >> 30) & 1); // Z materialized
    // 5-3: Z=0, B.EQ not taken -> exit0 slot32=end_pc.
    prog[1] = .{ .h = .movi, .a = 1, .imm = 3 };
    r = try runBranch(&prog, end_pc, p);
    try std.testing.expectEqual(@as(u32, 0), r.code);
    try std.testing.expectEqual(end_pc, r.slots[32]);
    try std.testing.expectEqual(@as(u64, 2), r.slots[2]);
    // bcond_x not taken continues inline (movi runs, goto exits).
    const xprog = [_]Op{
        bcondOp(.bcond_x, 0, 0x2000),
        .{ .h = .movi, .a = 0, .imm = 42 },
        .{ .h = .goto, .imm = 0x3000 },
    };
    p[33] = 0x4000_0000; // Z=1: EQ side exit taken before the movi
    r = try runBranch(&xprog, end_pc, p);
    try std.testing.expectEqual(@as(u32, 1), r.code);
    try std.testing.expectEqual(@as(u64, 0x2000), r.slots[32]);
    try std.testing.expectEqual(@as(u64, 0), r.slots[0]);
    p[33] = 0; // not taken: movi runs
    r = try runBranch(&xprog, end_pc, p);
    try std.testing.expectEqual(@as(u64, 0x3000), r.slots[32]);
    try std.testing.expectEqual(@as(u64, 42), r.slots[0]);
}

test "jitx86 b, bl, goto, b_f, bl_f exits and link" {
    const p: [64]u64 = @splat(0);
    // B: prior op runs, exit1 slot32=imm.
    var r = try runBranch(&[_]Op{
        .{ .h = .movi, .a = 0, .imm = 1 },
        .{ .h = .b, .imm = 0x2000 },
    }, 0x1008, p);
    try std.testing.expectEqual(@as(u32, 1), r.code);
    try std.testing.expectEqual(@as(u64, 0x2000), r.slots[32]);
    try std.testing.expectEqual(@as(u64, 1), r.slots[0]);
    // BL: x30 = end_pc, exit1 slot32=imm.
    r = try runBranch(&[_]Op{.{ .h = .bl, .imm = 0x2000 }}, 0x1004, p);
    try std.testing.expectEqual(@as(u32, 1), r.code);
    try std.testing.expectEqual(@as(u64, 0x2000), r.slots[32]);
    try std.testing.expectEqual(@as(u64, 0x1004), r.slots[30]);
    // goto: exit1 slot32=imm.
    r = try runBranch(&[_]Op{.{ .h = .goto, .imm = 0x3000 }}, 0x1004, p);
    try std.testing.expectEqual(@as(u32, 1), r.code);
    try std.testing.expectEqual(@as(u64, 0x3000), r.slots[32]);
    // b_f is a no-op in-flow; bl_f links x30=(imm&~0xfff)+(d:e) and continues.
    r = try runBranch(&[_]Op{
        .{ .h = .b_f },
        .{ .h = .bl_f, .d = 0x40, .e = 0, .imm = 0x2000 },
        .{ .h = .movi, .a = 0, .imm = 9 },
    }, 0x100c, p);
    try std.testing.expectEqual(@as(u32, 0), r.code);
    try std.testing.expectEqual(@as(u64, 0x2040), r.slots[30]);
    try std.testing.expectEqual(@as(u64, 9), r.slots[0]);
}

test "jitx86 tbz/tbnz bit tests" {
    const end_pc: u64 = 0x1004;
    var p: [64]u64 = @splat(0);
    // TBZ bit3 (e=0): taken iff bit clear.
    var r = try runBranch(&[_]Op{.{ .h = .tbz, .a = 5, .d = 3, .e = 0, .imm = 0x2000 }}, end_pc, p);
    try std.testing.expectEqual(@as(u32, 1), r.code);
    try std.testing.expectEqual(@as(u64, 0x2000), r.slots[32]);
    p[5] = 1 << 3;
    r = try runBranch(&[_]Op{.{ .h = .tbz, .a = 5, .d = 3, .e = 0, .imm = 0x2000 }}, end_pc, p);
    try std.testing.expectEqual(@as(u32, 0), r.code);
    try std.testing.expectEqual(end_pc, r.slots[32]);
    // TBNZ bit3 (e=1): taken iff bit set.
    r = try runBranch(&[_]Op{.{ .h = .tbz, .a = 5, .d = 3, .e = 1, .imm = 0x2000 }}, end_pc, p);
    try std.testing.expectEqual(@as(u32, 1), r.code);
    try std.testing.expectEqual(@as(u64, 0x2000), r.slots[32]);
    p[5] = 0;
    r = try runBranch(&[_]Op{.{ .h = .tbz, .a = 5, .d = 3, .e = 1, .imm = 0x2000 }}, end_pc, p);
    try std.testing.expectEqual(@as(u32, 0), r.code);
    // Bit 63 (REX.W bt): TBNZ taken iff top bit set.
    p[5] = @as(u64, 1) << 63;
    r = try runBranch(&[_]Op{.{ .h = .tbz, .a = 5, .d = 63, .e = 1, .imm = 0x2000 }}, end_pc, p);
    try std.testing.expectEqual(@as(u32, 1), r.code);
    try std.testing.expectEqual(@as(u64, 0x2000), r.slots[32]);
    // tbz_x side exit: taken skips the movi, not-taken continues to it.
    const xprog = [_]Op{
        .{ .h = .tbz_x, .a = 5, .d = 0, .e = 1, .imm = 0x2000 },
        .{ .h = .movi, .a = 0, .imm = 42 },
        .{ .h = .goto, .imm = 0x3000 },
    };
    p[5] = 1;
    r = try runBranch(&xprog, end_pc, p);
    try std.testing.expectEqual(@as(u32, 1), r.code);
    try std.testing.expectEqual(@as(u64, 0x2000), r.slots[32]);
    try std.testing.expectEqual(@as(u64, 0), r.slots[0]);
    p[5] = 0;
    r = try runBranch(&xprog, end_pc, p);
    try std.testing.expectEqual(@as(u64, 0x3000), r.slots[32]);
    try std.testing.expectEqual(@as(u64, 42), r.slots[0]);
}

test "jitx86 br/blr indirect exits, blr x30 read-before-write order" {
    const end_pc: u64 = 0x1008;
    var p: [64]u64 = @splat(0);
    p[5] = 0xdead_0000;
    p[30] = 0x1111;
    // BR x5: exit2 slot32=target, x30 untouched.
    var r = try runBranch(&[_]Op{.{ .h = .br, .b = 5 }}, end_pc, p);
    try std.testing.expectEqual(@as(u32, 2), r.code);
    try std.testing.expectEqual(@as(u64, 0xdead_0000), r.slots[32]);
    try std.testing.expectEqual(@as(u64, 0x1111), r.slots[30]);
    // BLR x5: exit2 slot32=target, x30=end_pc.
    r = try runBranch(&[_]Op{.{ .h = .blr, .b = 5 }}, end_pc, p);
    try std.testing.expectEqual(@as(u32, 2), r.code);
    try std.testing.expectEqual(@as(u64, 0xdead_0000), r.slots[32]);
    try std.testing.expectEqual(end_pc, r.slots[30]);
    // BLR x30: jumps to the OLD x30 (target read before x30 is written).
    p[30] = 0xcafe_f00d;
    r = try runBranch(&[_]Op{.{ .h = .blr, .b = 30 }}, end_pc, p);
    try std.testing.expectEqual(@as(u32, 2), r.code);
    try std.testing.expectEqual(@as(u64, 0xcafe_f00d), r.slots[32]);
    try std.testing.expectEqual(end_pc, r.slots[30]);
}

test "jitx86 rejects unsupported op kinds" {
    const in_ops = [_]Op{.{ .h = .generic, .a = 0 }};
    var buf: [64]u8 = undefined;
    try std.testing.expectError(error.UnsupportedOp, emit.compileBlock(&in_ops, &buf, 0));
}
