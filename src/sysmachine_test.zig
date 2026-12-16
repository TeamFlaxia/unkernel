// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 SaibaWaipu <SaibaWaipu@users.noreply.github.com>
//! Unit tests for the arm64 system-mode driver (sysmachine.zig).
//! Run: zig build test.
const std = @import("std");
const t = std.testing;
const sys = @import("sysmachine.zig");

test {
    _ = @import("virtio_blk.zig");
}

test {
    _ = @import("bootconfig.zig");
}

test "Image header: parses ARMd fields" {
    var h: [64]u8 = @splat(0);
    h[56] = 'A';
    h[57] = 'R';
    h[58] = 'M';
    h[59] = 'd';
    h[8] = 0x00;
    h[9] = 0x00;
    h[10] = 0x08; // text_offset 0x80000
    h[16] = 0x00;
    h[17] = 0x00;
    h[18] = 0x50;
    h[19] = 0x02; // image_size 0x02500000
    h[24] = 0x0a;
    const ih = sys.parseImageHeader(&h);
    try t.expect(ih.valid);
    try t.expectEqual(@as(u64, 0x80000), ih.text_offset);
    try t.expectEqual(@as(u64, 0x02500000), ih.image_size);
    try t.expectEqual(@as(u64, 0x0a), ih.flags);
    h[59] = 'x';
    try t.expect(!sys.parseImageHeader(&h).valid);
}

test "FDT encoder: header, totalsize, strings" {
    var buf: [8192]u8 = undefined;
    const dtb = try sys.buildDtb(&buf, .{
        .mem_size = 1024 << 20,
        .initrd_start = 0x4270_0000,
        .initrd_end = 0x4270_4b13,
    });
    try t.expectEqual(@as(u32, 0xd00dfeed), std.mem.readInt(u32, dtb[0..4], .big));
    const total = std.mem.readInt(u32, dtb[4..8], .big);
    try t.expectEqual(@as(u32, @intCast(dtb.len)), total);
    try t.expectEqual(@as(u32, 17), std.mem.readInt(u32, dtb[20..24], .big));
    try t.expectEqual(@as(u32, 16), std.mem.readInt(u32, dtb[24..28], .big));
    try t.expect(std.mem.indexOf(u8, dtb, "linux,initrd-start") != null);
    try t.expect(std.mem.indexOf(u8, dtb, "arm,cortex-a15-gic") != null);
    try t.expect(std.mem.indexOf(u8, dtb, "arm,armv8-timer") != null);
    try t.expect(std.mem.indexOf(u8, dtb, "arm,pl011") != null);
    try t.expect(std.mem.indexOf(u8, dtb, "arm,primecell") != null);
    try t.expect(std.mem.indexOf(u8, dtb, "fixed-clock") != null);
    try t.expect(std.mem.indexOf(u8, dtb, "uartclk") != null);
    try t.expect(std.mem.indexOf(u8, dtb, "apb_pclk") != null);
    try t.expect(std.mem.indexOf(u8, dtb, "interrupt-parent") != null);
    try t.expect(std.mem.indexOf(u8, dtb, "console=ttyAMA0") != null);
    // struct block ends with FDT_END (9) before strings
    const off_struct = std.mem.readInt(u32, dtb[8..12], .big);
    const off_strings = std.mem.readInt(u32, dtb[12..16], .big);
    try t.expectEqual(@as(u32, 9), std.mem.readInt(u32, dtb[off_strings - 4 .. off_strings][0..4], .big));
    try t.expect(off_struct < off_strings);
}


// ---- system-mode JIT differential tests -----------------------------------
const kwemu = @import("emu/kwemu.zig");
const sj = @import("sysmachine_jit.zig");
const ops = @import("a64/ops.zig");
const opexec = @import("a64/opexec.zig");
const Op = ops.Op;
const Cpu = kwemu.Cpu;

const T = struct {
    cpu: *Cpu,
    mem: []align(std.heap.page_size_min) u8,
    cpu_mem: []align(std.heap.page_size_min) u8,
    va_page: u64,

    fn init(va_page: u64) !*T {
        const self = try t.allocator.create(T);
        self.mem = try std.posix.mmap(null, 8192, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
        @memset(self.mem, 0);
        const cpu_mem = try std.posix.mmap(null, kwemu.cpu_size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
        @memset(cpu_mem, 0);
        self.cpu_mem = cpu_mem;
        self.cpu = @ptrCast(@alignCast(cpu_mem.ptr));
        self.va_page = va_page;
        for (&self.cpu.priv.tlb_r) |*e| e.tag = std.math.maxInt(u64);
        for (&self.cpu.priv.tlb_w) |*e| e.tag = std.math.maxInt(u64);
        for (&self.cpu.priv.tlb_x) |*e| {
            e.tag = std.math.maxInt(u64);
            e.gen = 0;
        }
        self.mapHost(va_page, self.mem.ptr);
        return self;
    }

    fn deinit(self: *T) void {
        std.posix.munmap(self.mem);
        std.posix.munmap(self.cpu_mem);
        t.allocator.destroy(self);
    }

    fn mapHost(self: *T, va: u64, host: [*]u8) void {
        self.mapHostFlags(va, host, false);
    }
    fn mapHostFlags(self: *T, va: u64, host: [*]u8, write_code: bool) void {
        const vpn = va >> 12;
        const idx: usize = @intCast(vpn & (kwemu.dtlb_n - 1));
        const add = @intFromPtr(host) -% (vpn << 12);
        self.cpu.priv.tlb_r[idx] = .{ .tag = vpn, .add = add };
        self.cpu.priv.tlb_w[idx] = .{ .tag = if (write_code) vpn | (@as(u64, 1) << 63) else vpn, .add = add };
    }
};

fn execCompiled(in_ops: []const Op, slots: *[64]u64, cpu: *Cpu, start_pc: u64, end_pc: u64) !u32 {
    const cmem = try std.posix.mmap(null, 16384, .{ .READ = true, .WRITE = true, .EXEC = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    defer std.posix.munmap(cmem);
    const res = try sj.compileBlockEx(in_ops, cmem, start_pc, end_pc, .{ .chain = true, .ninsn = @intCast(in_ops.len) });
    try t.expect(res.len > 0);
    sj.runtime.left = 100000;
    sj.runtime.epoch = 1;
    sj.runtime.tlb_r = @intFromPtr(&cpu.priv.tlb_r);
    sj.runtime.tlb_w = @intFromPtr(&cpu.priv.tlb_w);
    const f: *const fn ([*]u64, [*]const u8, [*]const u8) callconv(.c) u32 = @ptrCast(cmem.ptr);
    return f(slots, @ptrCast(&cpu.priv.tlb_r), @ptrCast(&cpu.priv.tlb_w));
}

fn execInterp(in_ops: []const Op, slots: *[64]u64, cpu: *Cpu, start_pc: u64, end_pc: u64) !u32 {
    const x: [*]u64 = slots;
    const r = opexec.runOps(in_ops.ptr, x, cpu, end_pc, start_pc, in_ops.len, 0);
    return switch (r.next) {
        .done => 0,
        .side => 1,
        .fault => 10,
        .trap => 11,
        .counter => 12,
        .stop => 13,
        .cont => 14,
    };
}

fn compareBlock(tester: *T, body: []const Op, init_slots: [64]u64, start_pc: u64) !void {
    var all: [80]Op = undefined;
    @memcpy(all[0..body.len], body);
    all[body.len] = .{ .h = .goto, .imm = start_pc + 4 * body.len };
    const in_ops = all[0 .. body.len + 1];
    const end_pc = start_pc + 4 * body.len;

    var s1 = init_slots;
    s1[32] = 0;
    const c1 = try execCompiled(in_ops, &s1, tester.cpu, start_pc, end_pc);

    var s2 = init_slots;
    s2[32] = 0;
    const c2 = try execInterp(in_ops, &s2, tester.cpu, start_pc, end_pc);
    const c1n: u32 = if (c1 <= 2) 0 else if (c1 >= sj.exit_side_base and c1 < sj.exit_handback_base) 1 else c1;
    try t.expectEqual(c2, c1n);
    if (!std.mem.eql(u64, &s2, &s1)) {
        for (0..64) |i| if (s1[i] != s2[i]) std.debug.print("diff slot {d}: compiled={x} interp={x}\n", .{ i, s1[i], s2[i] });
    }
    try t.expectEqualSlices(u64, &s2, &s1);
}

fn mkTestT() !*T {
    return try T.init(0x1_0000);
}

test "sysjit differential: extr W/X" {
    const tester = try mkTestT();
    defer tester.deinit();
    var prng = std.Random.DefaultPrng.init(1);
    const rnd = prng.random();
    for (0..20) |_| {
        const a = rnd.int(u64);
        const b = rnd.int(u64);
        const c = rnd.int(u64);
        const lsb: u8 = @intCast(1 + rnd.uintLessThan(u8, 31));
        var init: [64]u64 = @splat(0);
        init[0] = a;
        init[1] = b;
        init[2] = c;
        try compareBlock(tester, &.{
            .{ .h = .extr, .a = 3, .b = 1, .c = 2, .d = lsb, .e = 32 },
            .{ .h = .extr, .a = 4, .b = 0, .c = 2, .d = @intCast(1 + rnd.uintLessThan(u8, 63)), .e = 0 },
        }, init, 0x4000);
    }
}

test "sysjit differential: logic_ror W/X" {
    const tester = try mkTestT();
    defer tester.deinit();
    var prng = std.Random.DefaultPrng.init(2);
    const rnd = prng.random();
    for (0..40) |_| {
        var init: [64]u64 = @splat(0);
        init[1] = rnd.int(u64);
        init[2] = rnd.int(u64);
        const w32 = rnd.boolean();
        const g: u8 = @as(u8, @intFromBool(rnd.boolean())) | (@as(u8, @intFromBool(rnd.boolean())) << 1) |
            (@as(u8, @intFromBool(rnd.boolean())) << 2) | (if (w32) @as(u8, 8) else 0);
        const d: u8 = @intCast(1 + rnd.uintLessThan(u8, if (w32) 31 else 63));
        try compareBlock(tester, &.{
            .{ .h = .logic_ror, .a = 3, .b = 1, .c = 2, .d = d, .g = g },
        }, init, 0x4000);
    }
}

test "sysjit differential: bitfields + shifts" {
    const tester = try mkTestT();
    defer tester.deinit();
    var prng = std.Random.DefaultPrng.init(3);
    const rnd = prng.random();
    for (0..30) |_| {
        var init: [64]u64 = @splat(0);
        init[1] = rnd.int(u64);
        init[2] = rnd.int(u64);
        init[3] = rnd.int(u64);
        const s1: u8 = @intCast(rnd.uintLessThan(u8, 64));
        const s2: u8 = @intCast(rnd.uintLessThan(u8, 64));
        const s3: u8 = @intCast(rnd.uintLessThan(u8, 64));
        const g: u8 = if (rnd.boolean()) 32 else 0;
        try compareBlock(tester, &.{
            .{ .h = .ubfm, .a = 4, .b = 1, .d = s1, .e = s2, .f = s3 },
            .{ .h = .sbfm, .a = 5, .b = 1, .d = s1, .e = s2, .f = s3, .g = g },
            .{ .h = .bfm, .a = 6, .b = 1, .d = s1, .e = s2, .f = s3, .g = g, .imm = 0x0000_ffff_0000_ffff },
            .{ .h = .lslv, .a = 7, .b = 1, .c = 2, .d = g },
            .{ .h = .lsrv, .a = 8, .b = 1, .c = 2, .d = g },
            .{ .h = .asrv, .a = 9, .b = 1, .c = 2, .d = g },
            .{ .h = .rorv, .a = 10, .b = 1, .c = 2, .d = g },
        }, init, 0x4000);
    }
}

test "sysjit differential: addsub/logic transforms and flags" {
    const tester = try mkTestT();
    defer tester.deinit();
    var prng = std.Random.DefaultPrng.init(4);
    const rnd = prng.random();
    for (0..40) |_| {
        var init: [64]u64 = @splat(0);
        init[1] = rnd.int(u64);
        init[2] = rnd.int(u64);
        init[33] = 0x1234_0000_0000_0000;
        const w32 = rnd.boolean();
        const g: u8 = @as(u8, @intFromBool(rnd.boolean())) | (@as(u8, @intFromBool(rnd.boolean())) << 1) |
            (if (w32) @as(u8, 8) else 0);
        const s1: u8 = @intCast(rnd.uintLessThan(u8, if (w32) 32 else 64));
        const s2: u8 = @intCast(rnd.uintLessThan(u8, if (w32) 32 else 64));
        const mask: u64 = if (rnd.boolean()) std.math.maxInt(u64) else rnd.int(u64);
        try compareBlock(tester, &.{
            .{ .h = .addsub_r, .a = 3, .b = 1, .c = 2, .d = s1, .e = s2, .g = g, .imm = mask },
            .{ .h = .addsubs_r, .a = 4, .b = 1, .c = 2, .d = s1, .e = s2, .g = g | 2, .imm = mask },
            .{ .h = .logic_r, .a = 5, .b = 1, .c = 2, .d = s1, .e = s2, .g = g | 3, .imm = mask },
            .{ .h = .ands_r, .a = 6, .b = 1, .c = 2, .d = s1, .e = s2, .g = g | 2, .imm = mask },
        }, init, 0x4000);
    }
}

test "sysjit differential: madd/maddl/mulh" {
    const tester = try mkTestT();
    defer tester.deinit();
    var prng = std.Random.DefaultPrng.init(5);
    const rnd = prng.random();
    for (0..30) |_| {
        var init: [64]u64 = @splat(0);
        for (1..5) |i| init[i] = if (rnd.boolean()) rnd.int(u64) else @as(u64, rnd.int(u32));
        try compareBlock(tester, &.{
            .{ .h = .madd, .a = 6, .b = 1, .c = 2, .d = 3, .e = @intFromBool(rnd.boolean()), .f = if (rnd.boolean()) 32 else 0 },
            .{ .h = .maddl, .a = 7, .b = 1, .c = 2, .d = 3, .e = @intFromBool(rnd.boolean()), .f = @intFromBool(rnd.boolean()) },
            .{ .h = .umulh, .a = 8, .b = 1, .c = 2 },
            .{ .h = .smulh, .a = 9, .b = 1, .c = 2 },
        }, init, 0x4000);
    }
}

test "sysjit differential: memory ops and TLB" {
    const tester = try mkTestT();
    defer tester.deinit();
    var prng = std.Random.DefaultPrng.init(6);
    const rnd = prng.random();
    for (0..16) |i| tester.mem[i] = @intCast(rnd.int(u8));
    // single load/store widths, immediate, pre/post, register offset
    var init: [64]u64 = @splat(0);
    init[1] = 0x1_0000 + 64;
    init[2] = 0x1122_3344_5566_7788;
    init[3] = 0xabcd_ef01_2345_6789;
    init[20] = 16;
    const body = [_]Op{
        .{ .h = .str64_i, .a = 2, .b = 1, .imm = 8 },
        .{ .h = .ldr64_i, .a = 4, .b = 1, .imm = 8, .d = 0 },
        .{ .h = .ldr32_i, .a = 5, .b = 1, .imm = 8, .d = 0 },
        .{ .h = .ldr32_i, .a = 6, .b = 1, .imm = 8, .d = 32, .g = 0 },
        .{ .h = .ldr16_i, .a = 7, .b = 1, .imm = 8, .d = 48, .g = 0 },
        .{ .h = .ldr8_i, .a = 8, .b = 1, .imm = 8, .d = 56, .g = 0 },
        .{ .h = .ldr8_i, .a = 9, .b = 1, .imm = 8, .d = 56, .g = 1 },
        .{ .h = .str32_i, .a = 3, .b = 1, .imm = 120 },
        .{ .h = .ldr32_i, .a = 10, .b = 1, .imm = 120, .d = 0 },
        .{ .h = .str8_w, .a = 3, .b = 1, .imm = 12, .f = 1 }, // pre-index
        .{ .h = .ldr32_w, .a = 11, .b = 1, .imm = 16, .f = 0, .d = 0 }, // post-index
        .{ .h = .str64_i, .a = 3, .b = 1, .imm = 128 },
        .{ .h = .ldr64_r, .a = 12, .b = 1, .c = 20, .e = 0, .f = 0, .imm = std.math.maxInt(u64), .d = 0 },
        .{ .h = .ldp64, .a = 13, .c = 14, .b = 1, .imm = 8 },
        .{ .h = .stp64, .a = 2, .c = 3, .b = 1, .imm = 160 },
        .{ .h = .ldp32, .a = 15, .c = 16, .b = 1, .imm = 160, .d = 32 },
        .{ .h = .stp32, .a = 2, .c = 3, .b = 1, .imm = 176 },
        .{ .h = .ldp32_w, .a = 17, .c = 18, .b = 1, .imm = 8, .e = 1 },
        .{ .h = .stp64_w, .a = 2, .c = 3, .b = 1, .imm = 192, .e = 0 },
    };
    var s1 = init;
    var s2 = init;
    // snapshot memory to reset between compiled/interp runs
    var memcpy1: [8192]u8 = undefined;
    @memcpy(&memcpy1, tester.mem);
    var all: [body.len + 1]Op = undefined;
    @memcpy(all[0..body.len], &body);
    all[body.len] = .{ .h = .goto, .imm = 0x4000 + 4 * body.len };
    const end_pc = 0x4000 + 4 * body.len;
    s1[32] = 0;
    const c1 = try execCompiled(&all, &s1, tester.cpu, 0x4000, end_pc);
    var mem1: [8192]u8 = undefined;
    @memcpy(&mem1, tester.mem);
    // reset
    @memcpy(tester.mem, &memcpy1);
    s2[32] = 0;
    const c2 = try execInterp(&all, &s2, tester.cpu, 0x4000, end_pc);
    const c1n: u32 = if (c1 <= 2) 0 else if (c1 >= sj.exit_side_base and c1 < sj.exit_handback_base) 1 else c1;
    try t.expectEqual(c2, c1n);
    if (!std.mem.eql(u64, &s2, &s1)) {
        for (0..64) |i| if (s1[i] != s2[i]) std.debug.print("diff slot {d}: compiled={x} interp={x}\n", .{ i, s1[i], s2[i] });
    }
    try t.expectEqualSlices(u64, &s2, &s1);
    try t.expectEqualSlices(u8, &mem1, tester.mem);
}

test "sysjit TLB miss handback exits before op effects" {
    const tester = try mkTestT();
    defer tester.deinit();
    // map a second page for an access that will miss, and one for write with
    // the code flag set (must also hand back).
    const va2: u64 = 0x2_0000;
    for (&tester.cpu.priv.tlb_r) |*e| e.tag = std.math.maxInt(u64);
    for (&tester.cpu.priv.tlb_w) |*e| e.tag = std.math.maxInt(u64);
    tester.mapHost(0x1_0000, tester.mem.ptr);
    const body = [_]Op{
        .{ .h = .movi, .a = 1, .imm = 0x1_0000 + 32 },
        .{ .h = .movi, .a = 2, .imm = 0x1234 },
        .{ .h = .str32_i, .a = 2, .b = 1, .imm = 0 },
        .{ .h = .ldr32_i, .a = 3, .b = 1, .imm = va2, .d = 0 },
    };
    var all: [body.len + 1]Op = undefined;
    @memcpy(all[0..body.len], &body);
    all[body.len] = .{ .h = .goto, .imm = 0x5000 };
    var s: [64]u64 = @splat(0);
    s[32] = 0;
    const ret = try execCompiled(&all, &s, tester.cpu, 0x4000, 0x5000);
    // miss on op 3 (ldr at va2); ops 0..2 retired: store happened
    try t.expectEqual(@as(u32, sj.exit_handback_base + 3), ret);
    try t.expectEqual(@as(u64, 0x1234), std.mem.readInt(u32, tester.mem[32..36], .little));
    try t.expectEqual(@as(u64, 0), s[3]);
    // now code-flagged write TLB page: store must hand back before writing
    for (&tester.cpu.priv.tlb_w) |*e| e.tag = std.math.maxInt(u64);
    tester.mapHostFlags(0x1_0000, tester.mem.ptr, true);
    s[0] = 0;
    const ret2 = try execCompiled(&all, &s, tester.cpu, 0x4000, 0x5000);
    try t.expectEqual(@as(u32, sj.exit_handback_base + 2), ret2);
}


test "sysjit differential: basic ALU/logic/flags" {
    const tester = try mkTestT();
    defer tester.deinit();
    var prng = std.Random.DefaultPrng.init(7);
    const rnd = prng.random();
    for (0..40) |_| {
        var init: [64]u64 = @splat(0);
        init[1] = rnd.int(u64);
        init[2] = rnd.int(u64);
        init[33] = 0xabcd_0000_0000_0000;
        const w32 = rnd.boolean();
        const g: u8 = @as(u8, @intFromBool(rnd.boolean())) | (@as(u8, @intFromBool(rnd.boolean())) << 1) |
            (@as(u8, @intFromBool(rnd.boolean())) << 2) | (if (w32) @as(u8, 8) else 0);
        const mask = rnd.int(u64);
        try compareBlock(tester, &.{
            .{ .h = .movi, .a = 3, .imm = mask },
            .{ .h = .movk, .a = 3, .d = if (w32) 16 else 32, .e = 0x34, .f = 0x12, .imm = if (w32) (~@as(u64, 0xffff << 16) & 0xffff_ffff) else ~(@as(u64, 0xffff) << 32) },
            .{ .h = .mov, .a = 4, .b = 1, .imm = if (w32) 0xffff_ffff else std.math.maxInt(u64) },
            .{ .h = .add_i, .a = 5, .b = 1, .d = if (w32) 32 else 0, .imm = mask },
            .{ .h = .add_rr, .a = 6, .b = 1, .c = 2, .g = g },
            .{ .h = .adds_i, .a = 7, .b = 1, .d = if (w32) 32 else 0, .e = @intFromBool(rnd.boolean()), .f = @intFromBool(rnd.boolean()), .imm = if (w32) (mask << 32) else mask },
            .{ .h = .adds_rr, .a = 8, .b = 1, .c = 2, .g = g | 2 },
            .{ .h = .logic_i, .a = 9, .b = 1, .d = if (w32) 32 else 0, .e = @intCast(1 + rnd.uintLessThan(u8, 3)), .imm = mask },
            .{ .h = .ands_i, .a = 10, .b = 1, .d = if (w32) 32 else 0, .f = @intFromBool(rnd.boolean()), .imm = if (w32) mask & 0xffff_ffff else mask },
            .{ .h = .logic_r, .a = 11, .b = 1, .c = 2, .g = g | 3, .imm = if (w32) 0xffff_ffff else std.math.maxInt(u64) },
            .{ .h = .ands_r, .a = 12, .b = 1, .c = 2, .g = g | 2, .imm = if (w32) 0xffff_ffff else std.math.maxInt(u64) },
        }, init, 0x4000);
    }
}

test "sysjit differential: csel conditions" {
    const tester = try mkTestT();
    defer tester.deinit();
    var prng = std.Random.DefaultPrng.init(8);
    const rnd = prng.random();
    for (0..60) |_| {
        var init: [64]u64 = @splat(0);
        init[1] = rnd.int(u64);
        init[2] = rnd.int(u64);
        init[33] = (@as(u64, rnd.uintLessThan(u16, 16)) << 28) | 0xabcd_0000_0000_0000;
        const cond: u4 = @intCast(rnd.uintLessThan(u8, 16));
        const mask = ops.condMask(cond);
        const w32 = rnd.boolean();
        const inv: u1 = @intFromBool(rnd.boolean());
        const inc: u1 = @intFromBool(rnd.boolean());
        const imm: u64 = @as(u64, mask) | (@as(u64, inc) << 16) | (@as(u64, inv) << 17) | (@as(u64, @intFromBool(w32)) << 18);
        try compareBlock(tester, &.{
            .{ .h = .csel, .a = 3, .b = 1, .c = 2, .imm = imm },
        }, init, 0x4000);
    }
}

test "sysjit differential: branches and side exits" {
    const tester = try mkTestT();
    defer tester.deinit();
    var prng = std.Random.DefaultPrng.init(9);
    const rnd = prng.random();
    for (0..40) |_| {
        var init: [64]u64 = @splat(0);
        init[1] = rnd.int(u64);
        init[2] = rnd.int(u64);
        const cond: u4 = @intCast(rnd.uintLessThan(u8, 16));
        const mask = ops.condMask(cond);
        init[33] = @as(u64, rnd.uintLessThan(u16, 16)) << 28;
        const tgt: u64 = 0x5000;
        // bcond terminator (not followed by trailing goto's effect because it ends)
        try compareBlock(tester, &.{
            .{ .h = .bcond, .d = @truncate(mask), .e = @truncate(mask >> 8), .imm = tgt },
        }, init, 0x4000);
        // bcond_x side exit; if not taken runs movi then trailing goto
        try compareBlock(tester, &.{
            .{ .h = .bcond_x, .d = @truncate(mask), .e = @truncate(mask >> 8), .imm = tgt },
            .{ .h = .movi, .a = 5, .imm = 0x77 },
        }, init, 0x4000);
        // cbz / cbz_x
        try compareBlock(tester, &.{
            .{ .h = .cbz, .a = 1, .d = @intFromBool(rnd.boolean()), .e = if (rnd.boolean()) 32 else 0, .imm = tgt },
        }, init, 0x4000);
        try compareBlock(tester, &.{
            .{ .h = .cbz_x, .a = 1, .d = @intFromBool(rnd.boolean()), .e = if (rnd.boolean()) 32 else 0, .imm = tgt },
            .{ .h = .movi, .a = 6, .imm = 0x88 },
        }, init, 0x4000);
        // tbz/tbz_x
        const bit: u8 = @intCast(rnd.uintLessThan(u8, 64));
        try compareBlock(tester, &.{
            .{ .h = .tbz, .a = 2, .d = bit, .e = @intFromBool(rnd.boolean()), .imm = tgt },
        }, init, 0x4000);
        try compareBlock(tester, &.{
            .{ .h = .tbz_x, .a = 2, .d = bit, .e = @intFromBool(rnd.boolean()), .imm = tgt },
            .{ .h = .movi, .a = 7, .imm = 0x99 },
        }, init, 0x4000);
        // b / bl / br / blr
        try compareBlock(tester, &.{
            .{ .h = .b, .imm = tgt },
        }, init, 0x4000);
        try compareBlock(tester, &.{
            .{ .h = .bl, .imm = tgt },
        }, init, 0x4000);
        try compareBlock(tester, &.{
            .{ .h = .br, .b = 1 },
        }, init, 0x4000);
        try compareBlock(tester, &.{
            .{ .h = .blr, .b = 1 },
        }, init, 0x4000);
    }
}

test "sysjit differential: b_f/bl_f link" {
    const tester = try mkTestT();
    defer tester.deinit();
    var init: [64]u64 = @splat(0);
    init[1] = 7;
    const tgt: u64 = 0x4124;
    const link: u64 = 0x1008;
    const body = [_]Op{
        .{ .h = .bl_f, .imm = tgt, .d = @truncate(link & 0xff), .e = @truncate(link >> 8) },
        .{ .h = .add_i, .a = 2, .b = 1, .imm = 23 },
    };
    try compareBlock(tester, &body, init, 0x4000);
    _ = &tgt;
}


test "sysjit differential: flag producers standalone" {
    const tester = try mkTestT();
    defer tester.deinit();
    const edges = [_]u64{ 0, 1, 2, 0x7fff_ffff, 0x8000_0000, 0xffff_ffff, 0x7fff_ffff_ffff_ffff, 0x8000_0000_0000_0000, 0xffff_ffff_ffff_ffff, 0x1234_5678_9abc_def0 };
    for (edges) |a| for (edges) |b| {
        var init: [64]u64 = @splat(0);
        init[1] = a;
        init[2] = b;
        init[33] = 0x1234_0000_0000_0000;
        // adds_i W/X sub/add
        try compareBlock(tester, &.{.{ .h = .adds_i, .a = 3, .b = 1, .d = 0, .e = 0, .f = 1, .imm = b }}, init, 0x4000);
        try compareBlock(tester, &.{.{ .h = .adds_i, .a = 3, .b = 1, .d = 32, .e = 0, .f = 1, .imm = b << 32 }}, init, 0x4000);
        // SUBS X immediate: imm = ~B, B = b & (2^12-1)? use arbitrary B but decoder B fits; direct op valid any imm though
        try compareBlock(tester, &.{.{ .h = .adds_i, .a = 3, .b = 1, .d = 0, .e = 1, .f = 1, .imm = ~b }}, init, 0x4000);
        try compareBlock(tester, &.{.{ .h = .adds_i, .a = 3, .b = 1, .d = 32, .e = 1, .f = 1, .imm = ~(b << 32) }}, init, 0x4000);
        // adds_rr W/X add/sub
        try compareBlock(tester, &.{.{ .h = .adds_rr, .a = 3, .b = 1, .c = 2, .g = 2 }}, init, 0x4000);
        try compareBlock(tester, &.{.{ .h = .adds_rr, .a = 3, .b = 1, .c = 2, .g = 3 }}, init, 0x4000);
        try compareBlock(tester, &.{.{ .h = .adds_rr, .a = 3, .b = 1, .c = 2, .g = 2 | 8 }}, init, 0x4000);
        try compareBlock(tester, &.{.{ .h = .adds_rr, .a = 3, .b = 1, .c = 2, .g = 3 | 8 }}, init, 0x4000);
        // addsubs_r plain W/X add/sub
        try compareBlock(tester, &.{.{ .h = .addsubs_r, .a = 3, .b = 1, .c = 2, .d = 0, .e = 0, .g = 2, .imm = std.math.maxInt(u64) }}, init, 0x4000);
        try compareBlock(tester, &.{.{ .h = .addsubs_r, .a = 3, .b = 1, .c = 2, .d = 0, .e = 0, .g = 3, .imm = std.math.maxInt(u64) }}, init, 0x4000);
        try compareBlock(tester, &.{.{ .h = .addsubs_r, .a = 3, .b = 1, .c = 2, .d = 0, .e = 0, .g = 2 | 8, .imm = 0xffff_ffff }}, init, 0x4000);
        try compareBlock(tester, &.{.{ .h = .addsubs_r, .a = 3, .b = 1, .c = 2, .d = 0, .e = 0, .g = 3 | 8, .imm = 0xffff_ffff }}, init, 0x4000);
    };
}

test "sysjit const defer movk" {
    const tester = try mkTestT();
    defer tester.deinit();
    for (0..32) |i| tester.mem[i] = @intCast(i);
    var init: [64]u64 = @splat(0);
    init[1] = 0x1_0000;
    init[0] = 1;
    init[2] = 2;
    init[3] = 3;
    init[4] = 4;
    // Make slots 0..4 hot so slot 10 is not pinned.
    try compareBlock(tester, &.{
        .{ .h = .add_i, .a = 0, .b = 0, .imm = 1 },
        .{ .h = .add_rr, .a = 1, .b = 1, .c = 2 },
        .{ .h = .add_rr, .a = 2, .b = 2, .c = 3 },
        .{ .h = .add_rr, .a = 3, .b = 3, .c = 4 },
        .{ .h = .add_rr, .a = 4, .b = 4, .c = 0 },
        .{ .h = .add_i, .a = 0, .b = 0, .imm = 2 },
        .{ .h = .add_rr, .a = 1, .b = 1, .c = 2 },
        .{ .h = .add_rr, .a = 2, .b = 2, .c = 3 },
        .{ .h = .add_rr, .a = 3, .b = 3, .c = 4 },
        .{ .h = .add_rr, .a = 4, .b = 4, .c = 0 },
        .{ .h = .movi, .a = 10, .imm = 0x1234 },
        .{ .h = .movk, .a = 10, .d = 16, .e = 0x56, .f = 0x78, .imm = ~(@as(u64, 0xffff) << 16) },
        .{ .h = .add_i, .a = 11, .b = 10, .imm = 1 },
        .{ .h = .str64_i, .a = 11, .b = 1, .imm = 0 },
        .{ .h = .str32_i, .a = 10, .b = 1, .imm = 8 },
    }, init, 0x4000);
}

test "sysjit const defer handback" {
    const tester = try mkTestT();
    defer tester.deinit();
    var init: [64]u64 = @splat(0);
    init[1] = 0x1_0000 + 64;
    init[20] = 0x1_0000 + 64;
    init[0] = 1;
    init[2] = 2;
    init[3] = 3;
    init[4] = 4;
    // Keep slots 0..4 hot, force slot 10 to be a non-pinned constant, then
    // hit a TLB miss on op 15 (0x2_0000 is unmapped).
    var body: [16]Op = undefined;
    for (0..10) |k| {
        body[k] = if ((k & 1) == 0)
            .{ .h = .add_i, .a = @intCast(k % 5), .b = @intCast(k % 5), .imm = 1 }
        else
            .{ .h = .add_rr, .a = @intCast(k % 5), .b = @intCast(k % 5), .c = @intCast((k + 1) % 5) };
    }
    body[10] = .{ .h = .movi, .a = 10, .imm = 0x1234_5678 };
    for (11..13) |k| body[k] = .{ .h = .add_rr, .a = @intCast(k % 5), .b = @intCast(k % 5), .c = @intCast((k + 1) % 5) };
    body[13] = .{ .h = .str32_i, .a = 10, .b = 20, .imm = 0 };
    body[14] = .{ .h = .add_i, .a = 0, .b = 0, .imm = 1 };
    body[15] = .{ .h = .ldr32_i, .a = 11, .b = 20, .imm = 0x2_0000 - 64, .d = 0, .g = 0 };
    // Build full with trailing goto handled manually: use compare? no, expect handback.
    const cmem = try std.posix.mmap(null, 16384, .{ .READ = true, .WRITE = true, .EXEC = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    defer std.posix.munmap(cmem);
    const all = try t.allocator.alloc(Op, 17);
    defer t.allocator.free(all);
    @memcpy(all[0..16], &body);
    all[16] = .{ .h = .goto, .imm = 0x5000 };
    _ = try sj.compileBlockEx(all, cmem, 0x4000, 0x5000, .{ .chain = true, .ninsn = 17 });
    sj.runtime.left = 100000;
    sj.runtime.epoch = 1;
    sj.runtime.tlb_r = @intFromPtr(&tester.cpu.priv.tlb_r);
    sj.runtime.tlb_w = @intFromPtr(&tester.cpu.priv.tlb_w);
    const f: *const fn ([*]u64, [*]const u8, [*]const u8) callconv(.c) u32 = @ptrCast(cmem.ptr);
    var slots = init;
    const ret = f(&slots, @ptrCast(&tester.cpu.priv.tlb_r), @ptrCast(&tester.cpu.priv.tlb_w));
    try t.expectEqual(@as(u32, sj.exit_handback_base + 15), ret);
    try t.expectEqual(@as(u64, 0x1234_5678), slots[10]);
    try t.expectEqual(@as(u64, 0x1234_5678), std.mem.readInt(u32, tester.mem[64..68], .little));
}

test "sysjit const defer branches" {
    const tester = try mkTestT();
    defer tester.deinit();
    var init: [64]u64 = @splat(0);
    for (0..5) |i| init[i] = i + 1;
    // hot ops on 0..4 so slot 10 is non-pinned
    var body: [16]Op = undefined;
    for (0..10) |k| {
        body[k] = if ((k & 1) == 0)
            .{ .h = .add_i, .a = @intCast(k % 5), .b = @intCast(k % 5), .imm = 1 }
        else
            .{ .h = .add_rr, .a = @intCast(k % 5), .b = @intCast(k % 5), .c = @intCast((k + 1) % 5) };
    }
    body[10] = .{ .h = .movi, .a = 10, .imm = 0x1111_2222_3333_4444 };
    for (11..13) |k| body[k] = .{ .h = .add_rr, .a = @intCast(k % 5), .b = @intCast(k % 5), .c = @intCast((k + 1) % 5) };
    body[13] = .{ .h = .add_i, .a = 0, .b = 0, .imm = 7 };
    body[14] = .{ .h = .bcond_x, .d = 0xff, .e = 0xff, .imm = 0x5000 };
    body[15] = .{ .h = .movi, .a = 11, .imm = 9 };
    try compareBlock(tester, &body, init, 0x4000);
    // terminal bcond always taken
    var body2 = body;
    body2[14] = .{ .h = .bcond, .d = 0xff, .e = 0xff, .imm = 0x5000 };
    try compareBlock(tester, &body2, init, 0x4000);
    // cbz_x taken
    var body3 = body;
    init[0] = 0;
    body3[14] = .{ .h = .cbz_x, .a = 14, .d = 0, .e = 0, .imm = 0x5000 };
    try compareBlock(tester, &body3, init, 0x4000);
    // br exit
    var body4 = body;
    init[14] = 0x6000;
    body4[14] = .{ .h = .br, .b = 14 };
    try compareBlock(tester, &body4, init, 0x4000);
}

test "sysjit differential: rev1/div/adc/ccmp" {
    const tester = try mkTestT();
    defer tester.deinit();
    var prng = std.Random.DefaultPrng.init(11);
    const rnd = prng.random();
    const edges = [_]u64{ 0, 1, 2, 0x7fff_ffff, 0x8000_0000, 0xffff_ffff, 0x7fff_ffff_ffff_ffff, 0x8000_0000_0000_0000, 0xffff_ffff_ffff_ffff, 0x0123_4567_89ab_cdef };
    for (0..30) |_| {
        var init: [64]u64 = @splat(0);
        init[1] = if (rnd.boolean()) rnd.int(u64) else edges[rnd.uintLessThan(usize, edges.len)];
        init[2] = if (rnd.boolean()) rnd.int(u64) else edges[rnd.uintLessThan(usize, edges.len)];
        init[3] = rnd.int(u64);
        init[33] = (@as(u64, rnd.uintLessThan(u16, 16)) << 28) | 0xabcd_0000_0000_0000;
        // rev1 d=1..4 both widths
        for (1..5) |d| {
            try compareBlock(tester, &.{.{ .h = .rev1, .a = 4, .b = 1, .d = @intCast(d), .e = 0 }}, init, 0x4000);
            try compareBlock(tester, &.{.{ .h = .rev1, .a = 4, .b = 1, .d = @intCast(d), .e = 32 }}, init, 0x4000);
        }
        // udiv/sdiv both widths
        const wd: u8 = if (rnd.boolean()) 32 else 0;
        try compareBlock(tester, &.{.{ .h = .udiv, .a = 4, .b = 1, .c = 2, .d = wd }}, init, 0x4000);
        try compareBlock(tester, &.{.{ .h = .sdiv, .a = 4, .b = 1, .c = 2, .d = wd }}, init, 0x4000);
        // adc
        const g: u8 = @as(u8, @intFromBool(rnd.boolean())) | (@as(u8, @intFromBool(rnd.boolean())) << 1) |
            (@as(u8, @intFromBool(rnd.boolean())) << 2) | (if (rnd.boolean()) @as(u8, 8) else 0);
        try compareBlock(tester, &.{.{ .h = .adc, .a = 4, .b = 1, .c = 2, .g = g }}, init, 0x4000);
        // ccmp
        const cond: u4 = @intCast(rnd.uintLessThan(u8, 16));
        const mask = ops.condMask(cond);
        const v: u64 = @as(u64, mask) | (@as(u64, rnd.uintLessThan(u8, 16)) << 16) |
            (@as(u64, rnd.uintLessThan(u8, 2)) << 20) | (@as(u64, rnd.uintLessThan(u8, 32)) << 24);
        try compareBlock(tester, &.{.{ .h = .ccmp, .b = 1, .c = 2, .d = wd, .imm = v }}, init, 0x4000);
        // ccmp immediate (c = zr)
        try compareBlock(tester, &.{.{ .h = .ccmp, .b = 1, .c = 32, .d = wd, .imm = v }}, init, 0x4000);
    }
}

test "sysjit generic SP_EL0 inline" {
    const tester = try mkTestT();
    defer tester.deinit();
    var el1: @import("a64/state.zig").El1State = .{};
    el1.sp_el0 = 0x1234_5678_9abc_def0;
    sj.runtime.el1_ptr = @intFromPtr(&el1);
    const cmem = try std.posix.mmap(null, 16384, .{ .READ = true, .WRITE = true, .EXEC = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    defer std.posix.munmap(cmem);
    const body = [_]Op{
        .{ .h = .generic, .d = 0x02, .e = 0xf1, .f = 0x38, .g = 0xd5 }, // mrs x2, S3_0_C15_C1_0
        .{ .h = .generic, .d = 0x02, .e = 0xf1, .f = 0x18, .g = 0xd5 }, // msr S3_0_C15_C1_0, x2? actually rt=2? use placeholders
    };
    _ = body;
    // MRS x2: word d538f102 little bytes 02 f1 38 d5; MSR x2: d518f102 bytes 02 f1 18 d5
    const ops2 = [_]Op{
        .{ .h = .generic, .d = 0x02, .e = 0xf1, .f = 0x38, .g = 0xd5 },
        .{ .h = .add_i, .a = 0, .b = 0, .imm = 1 },
    };
    var all: [3]Op = undefined;
    @memcpy(all[0..2], &ops2);
    all[2] = .{ .h = .goto, .imm = 0x5000 };
    _ = try sj.compileBlockEx(&all, cmem, 0x4000, 0x5000, .{ .chain = true, .ninsn = 3 });
    sj.runtime.left = 100000; sj.runtime.epoch = 1;
    sj.runtime.tlb_r = @intFromPtr(&tester.cpu.priv.tlb_r);
    sj.runtime.tlb_w = @intFromPtr(&tester.cpu.priv.tlb_w);
    const f: *const fn ([*]u64, [*]const u8, [*]const u8) callconv(.c) u32 = @ptrCast(cmem.ptr);
    var slots: [64]u64 = @splat(0);
    _ = f(&slots, @ptrCast(&tester.cpu.priv.tlb_r), @ptrCast(&tester.cpu.priv.tlb_w));
    try t.expectEqual(@as(u64, 0x1234_5678_9abc_def0), slots[2]);
    // now MSR x2 with new value sets el1.sp_el0
    const ops3 = [_]Op{
        .{ .h = .generic, .d = 0x02, .e = 0xf1, .f = 0x18, .g = 0xd5 },
        .{ .h = .add_i, .a = 0, .b = 0, .imm = 1 },
    };
    @memcpy(all[0..2], &ops3);
    all[2] = .{ .h = .goto, .imm = 0x5000 };
    const cmem2 = try std.posix.mmap(null, 16384, .{ .READ = true, .WRITE = true, .EXEC = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    defer std.posix.munmap(cmem2);
    _ = try sj.compileBlockEx(&all, cmem2, 0x4000, 0x5000, .{ .chain = true, .ninsn = 3 });
    slots[2] = 0xfeed_face_cafe_beef;
    const f2: *const fn ([*]u64, [*]const u8, [*]const u8) callconv(.c) u32 = @ptrCast(cmem2.ptr);
    _ = f2(&slots, @ptrCast(&tester.cpu.priv.tlb_r), @ptrCast(&tester.cpu.priv.tlb_w));
    try t.expectEqual(@as(u64, 0xfeed_face_cafe_beef), el1.sp_el0);
}
