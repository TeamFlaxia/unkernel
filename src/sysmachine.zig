// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 SaibaWaipu <SaibaWaipu@users.noreply.github.com>
// arm64 Linux system-mode driver (kwemu-sys) on the kwemu core.
// NOT QEMU: the guest CPU is the kwemu A64 core; this
// file supplies what a system-mode machine needs around it:
//   * host-backed guest RAM + Image/initrd loading
//   * minimal FDT blob encoder (memory, cpus, chosen, GICv2, timer, PL011)
//   * ARMv8 stage-1 translation in the driver (TTBR0/TTBR1, 4KB granule,
//     48-bit VA/PA, 2MB/1GB block descriptors) that fills kwemu's own TLBs
//     directly. The core's walker is Sv48-only and rejects high kernel VAs
//     (> 2^48); the shadow pgd is kept empty so every TLB miss traps to the
//     fault path and is resolved here (stopgap until the core gets a
//     native ARMv8 walker).
//   * PL011 / GICv2 / ARM generic timer MMIO model at the fault path
//     (temporary strategy pending KW_EV_MMIO in the core)
//   * EL1 boot state, EL1 system-register/instruction gap emulation,
//     guest abort/IRQ injection, and the slice/timer loop.
//
// Kernel .text workaround patches (until the core grows proper EL1 state):
//   * ID_AA64* MRS -> unallocated S3_0_C0_C15_* handled with EL1 values
//     (the core's idReg returns TGRan4=0xf, making Linux park).
//   * SP_EL0 MRS/MSR -> S3_0_C15_C1_0 (E0-a maps the real encoding to
//     SP_EL1); handled against e.sp_el0.
//   * TPIDRRO_EL0 MRS/MSR -> S3_3_C15_C0_3 (core returns 0/rejects write;
//     KPTI trampolines stash x30 there).
// Usage: kwemu-sys --kernel <Image> --initrd <cpio.gz> [--mem MiB] [--timeout S]
//
// E0-a API used from a64/state.zig (El1State): el1_active, current_el,
// elr_el1, spsr_el1, sp_el1, sp_el0, vbar_el1, sctlr_el1, ttbr0_el1,
// ttbr1_el1, tcr_el1, mair_el1, daif.  Compatibility shims in this file:
//   * VBAR_EL1 is biased by +0x400 while running because E0-a's SVC entry
//     hardcodes vector offset 0; the real VBAR is Driver.vbar_real.
//   * E0-a maps S3_0_C4_C1_0 to .sp_el1, but that encoding is SP_EL0;
//     real SP_EL1 is S3_0_C4_C1_1 (we emulate it at the illegal path).
//   * VBAR/SP/SCTLR writes are observed after each kw_run slice.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const kwemu = @import("emu/kwemu.zig");
const run_mod = @import("a64/run.zig");
const state = @import("a64/state.zig");
const core = @import("cpu/core.zig");
const sysjit = @import("sysmachine_jit.zig");

const Regs = state.Regs;
const Cpu = kwemu.Cpu;

pub const ram_base: u64 = 0x4000_0000;
pub const aux_pa_base: u64 = 0x3F00_0000;
pub const aux_size: u64 = 16 << 20;
pub const kernel_load_pa: u64 = ram_base + 0x20_0000; // QEMU virt convention (2 MiB)
pub const dtb_load_pa: u64 = ram_base;
const page_size: u64 = 4096;
const shadow_root_pa: u64 = aux_pa_base;

fn hostWrite(fd: i32, bytes: []const u8) void {
    var off: usize = 0;
    while (off < bytes.len) {
        const rc = linux.write(fd, bytes.ptr + off, bytes.len - off);
        if (linux.errno(rc) != .SUCCESS or rc == 0) return;
        off += rc;
    }
}
fn say(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch return;
    hostWrite(1, s);
}
fn elog(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch return;
    hostWrite(2, s);
}
fn rd32le(b: []const u8) u32 {
    return @as(u32, b[0]) | @as(u32, b[1]) << 8 | @as(u32, b[2]) << 16 | @as(u32, b[3]) << 24;
}
fn rd64le(b: []const u8) u64 {
    return @as(u64, rd32le(b[0..4])) | (@as(u64, rd32le(b[4..8])) << 32);
}
fn wr32le(b: []u8, v: u32) void {
    b[0] = @truncate(v);
    b[1] = @truncate(v >> 8);
    b[2] = @truncate(v >> 16);
    b[3] = @truncate(v >> 24);
}
fn wr64le(b: []u8, v: u64) void {
    wr32le(b[0..4], @truncate(v));
    wr32le(b[4..8], @truncate(v >> 32));
}
fn wr32be(b: []u8, v: u32) void {
    b[0] = @truncate(v >> 24);
    b[1] = @truncate(v >> 16);
    b[2] = @truncate(v >> 8);
    b[3] = @truncate(v);
}
fn wr64be(b: []u8, v: u64) void {
    wr32be(b[0..4], @truncate(v >> 32));
    wr32be(b[4..8], @truncate(v));
}

// ---------------------------------------------------------------------------
// Image header (ARM64 boot protocol, 64 bytes)
// ---------------------------------------------------------------------------
pub const ImageHeader = struct {
    text_offset: u64,
    image_size: u64,
    flags: u64,
    magic: u32,
    valid: bool,
};
pub fn parseImageHeader(b: []const u8) ImageHeader {
    if (b.len < 64) return .{ .text_offset = 0, .image_size = 0, .flags = 0, .magic = 0, .valid = false };
    return .{
        .text_offset = rd64le(b[8..16]),
        .image_size = rd64le(b[16..24]),
        .flags = rd64le(b[24..32]),
        .magic = rd32le(b[56..60]),
        .valid = rd32le(b[56..60]) == 0x644d5241, // 'ARMd' LE
    };
}

// ---------------------------------------------------------------------------
// Minimal FDT (v17) encoder
// ---------------------------------------------------------------------------
pub const DtbBuilder = struct {
    buf: []u8,
    len: usize = 0,
    strtab: [1024]u8 = undefined,
    str_len: usize = 0,
    struct_start: usize = 0,

    fn w32(self: *DtbBuilder, v: u32) void {
        wr32be(self.buf[self.len..][0..4], v);
        self.len += 4;
    }
    fn w64(self: *DtbBuilder, v: u64) void {
        wr64be(self.buf[self.len..][0..8], v);
        self.len += 8;
    }
    fn raw(self: *DtbBuilder, data: []const u8) void {
        @memcpy(self.buf[self.len..][0..data.len], data);
        self.len += data.len;
    }
    fn pad(self: *DtbBuilder) void {
        while (self.len & 3 != 0) {
            self.buf[self.len] = 0;
            self.len += 1;
        }
    }
    fn strOff(self: *DtbBuilder, name: []const u8) u32 {
        var i: usize = 0;
        while (i < self.str_len) {
            const e = std.mem.indexOfScalar(u8, self.strtab[i..self.str_len], 0) orelse self.str_len;
            if (e == name.len and std.mem.eql(u8, self.strtab[i .. i + e], name)) return @intCast(i);
            i += e + 1;
        }
        const off: u32 = @intCast(self.str_len);
        @memcpy(self.strtab[self.str_len..][0..name.len], name);
        self.str_len += name.len;
        self.strtab[self.str_len] = 0;
        self.str_len += 1;
        return off;
    }
    pub fn beginNode(self: *DtbBuilder, name: []const u8) !void {
        self.w32(1); // FDT_BEGIN_NODE
        self.raw(name);
        self.buf[self.len] = 0;
        self.len += 1;
        self.pad();
    }
    pub fn endNode(self: *DtbBuilder) void {
        self.w32(2);
    }
    pub fn prop(self: *DtbBuilder, name: []const u8, data: []const u8) !void {
        self.w32(3);
        self.w32(@intCast(data.len));
        self.w32(self.strOff(name));
        self.raw(data);
        self.pad();
    }
    pub fn propEmpty(self: *DtbBuilder, name: []const u8) !void {
        try self.prop(name, &.{});
    }
    pub fn propCells(self: *DtbBuilder, name: []const u8, cells: []const u32) !void {
        const tmp = try std.heap.page_allocator.alloc(u8, cells.len * 4);
        defer std.heap.page_allocator.free(tmp);
        for (cells, 0..) |v, i| wr32be(tmp[i * 4 ..][0..4], v);
        try self.prop(name, tmp);
    }
    pub fn finish(self: *DtbBuilder) ![]u8 {
        self.w32(9); // FDT_END
        const struct_size = self.len - self.struct_start;
        const strings_off = self.len;
        self.raw(self.strtab[0..self.str_len]);
        const total = self.len;
        wr32be(self.buf[0..4], 0xd00dfeed);
        wr32be(self.buf[4..8], @intCast(total));
        wr32be(self.buf[8..12], @intCast(self.struct_start));
        wr32be(self.buf[12..16], @intCast(strings_off));
        wr32be(self.buf[16..20], 0x40); // off_mem_rsvmap
        wr32be(self.buf[20..24], 17); // version
        wr32be(self.buf[24..28], 16); // last_comp_version
        wr32be(self.buf[28..32], 0); // boot_cpuid_phys
        wr32be(self.buf[32..36], @intCast(self.str_len));
        wr32be(self.buf[36..40], @intCast(struct_size));
        return self.buf[0..total];
    }
};

pub const DtbConfig = struct {
    mem_base: u64 = ram_base,
    mem_size: u64,
    initrd_start: u64,
    initrd_end: u64,
    bootargs: []const u8 = "console=ttyAMA0 earlycon=pl011,0x09000000 nokaslr norandmaps cryptomgr.notests=1 ima_appraise=off lsm=capability init_on_alloc=0 init_on_free=0 cma=0 quiet loglevel=0 initcall_blacklist=jent_mod_init,init_kprobe_trace,init_user_buckets,init_msg_buckets,bpf_tcp_ca_kfunc_init,param_sysfs_builtin_init,load_system_certificate_list,oom_init,ksm_init,devfreq_init,dax_core_init,bpf_dummy_struct_ops_init,slab_late_init,inet_init,inet6_init,sysctl_ipv4_init,inet_blackhole_dev_init,dnotify_init,eventpoll_init,userfaultfd_init,fsverity_init,io_uring_init,mousedev_init,atkbd_init,pty_init,init_pipe_fs,init_mqueue_fs,init_hugetlbfs_fs,blake2s_mod_init,fscrypt_init,fuse_init,backing_aio_init,dquot_init,crypto_kdf108_init,iomap_buffered_init,perf_event_sysfs_init,psci_idle_init,aio_setup,clockevents_init_sysfs,snapshot_device_init,udmabuf_dev_init,clk_debug_init,memory_tier_late_init,cpu_latency_qos_init,throtl_init,init_dax_wait_table,bpf_kfunc_init,bpf_global_ma_init,cpumask_kfunc_init,digsig_init,init_root_keyring,init_evm,init_ima,init_encrypted,hwrng_modinit,crc_t10dif_mod_init,crc64_rocksoft_mod_init,crypto_algapi_init panic=-1",
};

fn propZ(d: *DtbBuilder, name: []const u8, s: []const u8) !void {
    const tmp = try std.heap.page_allocator.alloc(u8, s.len + 1);
    defer std.heap.page_allocator.free(tmp);
    @memcpy(tmp[0..s.len], s);
    tmp[s.len] = 0;
    try d.prop(name, tmp);
}

pub fn buildDtb(out: []u8, cfg: DtbConfig) ![]u8 {
    @memset(out, 0);
    var d: DtbBuilder = .{ .buf = out };
    d.len = 0x40; // header (40) padded to 0x40
    d.w64(0); // memory reservation terminator
    d.w64(0);
    d.struct_start = d.len;
    try d.beginNode("");
    try d.propCells("#address-cells", &.{2});
    try d.propCells("#size-cells", &.{2});
    try d.propCells("interrupt-parent", &.{1});
    try propZ(&d, "compatible", "kwemu,kwemu-sys");

    try d.beginNode("aliases");
    try propZ(&d, "serial0", "/pl011@9000000");
    d.endNode();

    try d.beginNode("chosen");
    try propZ(&d, "bootargs", cfg.bootargs);
    try propZ(&d, "stdout-path", "serial0:115200n8");
    try d.propCells("linux,initrd-start", &.{ @truncate(cfg.initrd_start >> 32), @truncate(cfg.initrd_start) });
    try d.propCells("linux,initrd-end", &.{ @truncate(cfg.initrd_end >> 32), @truncate(cfg.initrd_end) });
    d.endNode();

    try d.beginNode("cpus");
    try d.propCells("#address-cells", &.{1});
    try d.propCells("#size-cells", &.{0});
    try d.beginNode("cpu@0");
    try propZ(&d, "device_type", "cpu");
    try propZ(&d, "compatible", "arm,armv8");
    try propZ(&d, "enable-method", "psci");
    try d.propCells("reg", &.{0});
    d.endNode();
    d.endNode();

    try d.beginNode("psci");
    try propZ(&d, "compatible", "arm,psci-1.0");
    try propZ(&d, "method", "smc");
    d.endNode();

    try d.beginNode("memory@40000000");
    try propZ(&d, "device_type", "memory");
    try d.propCells("reg", &.{ @truncate(cfg.mem_base >> 32), @truncate(cfg.mem_base), @truncate(cfg.mem_size >> 32), @truncate(cfg.mem_size) });
    d.endNode();

    try d.beginNode("gic@8000000");
    try d.propCells("phandle", &.{1});
    try propZ(&d, "compatible", "arm,cortex-a15-gic");
    try d.propCells("#interrupt-cells", &.{3});
    try d.propCells("#address-cells", &.{0});
    try d.propEmpty("interrupt-controller");
    try d.propCells("reg", &.{
        0, 0x0800_0000, 0, 0x1_0000,
        0, 0x0801_0000, 0, 0x1_0000,
        0, 0x0802_0000, 0, 0x2000,
        0, 0x0804_0000, 0, 0x2000,
    });
    try d.propCells("interrupts", &.{ 1, 9, 4 });
    d.endNode();

    try d.beginNode("timer");
    try propZ(&d, "compatible", "arm,armv8-timer");
    try d.propCells("interrupts", &.{ 1, 13, 4, 1, 14, 4, 1, 11, 4, 1, 10, 4 });
    try d.propEmpty("always-on");
    d.endNode();

    try d.beginNode("apb-pclk");
    try propZ(&d, "compatible", "fixed-clock");
    try d.propCells("#clock-cells", &.{0});
    try d.propCells("clock-frequency", &.{24_000_000});
    try propZ(&d, "clock-output-names", "clk24mhz");
    try d.propCells("phandle", &.{2});
    d.endNode();

    try d.beginNode("pl011@9000000");
    try d.prop("compatible", "arm,pl011\x00arm,primecell\x00");
    try d.propCells("reg", &.{ 0, 0x0900_0000, 0, 0x1000 });
    try d.propCells("interrupts", &.{ 0, 1, 4 });
    try d.propCells("clocks", &.{ 2, 2 });
    try d.prop("clock-names", "uartclk\x00apb_pclk\x00");
    d.endNode();

    d.endNode(); // root
    return d.finish();
}

// ---------------------------------------------------------------------------
// Shadow Sv48 page tables (mirroring guest ARMv8 stage-1 translation)
// ---------------------------------------------------------------------------
const Shadow = struct {
    aux: []u8,
    cpu: *Cpu,
    bump: usize = page_size,

    fn reset(self: *Shadow) void {
        @memset(self.aux[0..self.bump], 0);
        self.bump = page_size;
        self.cpu.flushAll();
    }
    fn allocTable(self: *Shadow) !u64 {
        if (self.bump + page_size > self.aux.len) return error.OutOfAux;
        const off = self.bump;
        self.bump += page_size;
        @memset(self.aux[off .. off + page_size], 0);
        return aux_pa_base + off;
    }
    fn tableAt(self: *Shadow, pa: u64) *[512]u64 {
        const off: usize = @intCast(pa - aux_pa_base);
        const p: *[512]u64 = @ptrCast(@alignCast(self.aux.ptr + off));
        return p;
    }
    pub fn mapPage(self: *Shadow, va: u64, pa: u64) !void {
        var table = shadow_root_pa;
        var lv: i32 = 3; // kvemu Sv48: root level 3 (shift 39), leaf level 0 (shift 12)
        while (lv > 0) : (lv -= 1) {
            const shift: u6 = @intCast(12 + 9 * lv);
            const idx: usize = @intCast((va >> shift) & 511);
            const e = &self.tableAt(table)[idx];
            if (e.* & 1 == 0) {
                const nxt = try self.allocTable();
                e.* = ((nxt >> 12) << 10) | 1;
            }
            table = ((e.* >> 10) & ((@as(u64, 1) << 44) - 1)) << 12;
        }
        const leaf = &self.tableAt(table)[@intCast((va >> 12) & 511)];
        const pte = ((pa >> 12) << 10) | 1 | 2 | 4 | 8 | 16 | 64 | 128;
        if (leaf.* != pte) {
            leaf.* = pte;
            self.cpu.flushRange(va & ~(page_size - 1), (va & ~(page_size - 1)) + page_size);
        }
    }
};

// ---------------------------------------------------------------------------
// System machine
// ---------------------------------------------------------------------------
const MemOp = struct {
    valid: bool = false,
    load: bool = false,
    simd: bool = false,
    pair: bool = false,
    signed32: bool = false,
    signed_small: bool = false,
    size_bytes: u8 = 0,
    rt: u8 = 0,
    rt2: u8 = 0,
    wb: bool = false,
    wb_reg: u8 = 0,
    wb_val: u64 = 0,
    va: u64 = 0,
};

const RunResult = struct {
    reason: []const u8,
    exit_code: u8,
};

pub const System = struct {
    buf: []u8,
    aux: []u8,
    ram: []u8,
    mem_size: u64,
    cpu: *Cpu,
    jit: ?*sysjit.Jit = null,
    regs: Regs = .{},
    shadow: Shadow,

    // EL1 extras not in E0-a
    tpidr_el1: u64 = 0,
    tpidrro_el0: u64 = 0,
    cpacr_el1: u64 = 0,
    esr_el1: u64 = 0,
    far_el1: u64 = 0,
    sp_el1_real: u64 = 0,
    vbar_real: u64 = 0,
    vbar_biased: u64 = 0,
    current_el1: bool = false,

    last_sctlr: u64 = 0,
    last_ttbr0: u64 = 0,
    last_ttbr1: u64 = 0,
    last_tcr: u64 = 0,
    last_mair: u64 = 0,

    // PL011
    uart_cr: u32 = 0x301,
    uart_lcr_h: u32 = 0x70,
    uart_ifls: u32 = 0x12,
    uart_imsc: u32 = 0,
    uart_ibrd: u32 = 0,
    uart_fbrd: u32 = 0,
    uart_ris: u32 = 0,

    // GICv2
    gicd_ctl: u32 = 0,
    gicd_enable: [4]u32 = @splat(0),
    gicd_pending: [4]u32 = @splat(0),
    gicd_active: [4]u32 = @splat(0),
    gicd_priority: [128]u8 = @splat(0xa0),
    gicd_config: [64]u32 = @splat(0),
    gicd_targets: [128]u8 = @splat(1),
    gicc_ctl: u32 = 0,
    gicc_pmr: u32 = 0,
    gicc_bpr: u32 = 0,
    gicc_active_id: u32 = 1023,

    // generic timer (virtual PPI 27)
    cntv_ctl: u32 = 0,
    cntv_cval: u64 = 0,
    cntp_ctl: u32 = 0,
    cntp_cval: u64 = 0,
    cntkctl: u64 = 0,

    // misc
    irq_flag: u32 = 0,
    stopped: bool = false,
    stop_reason: []const u8 = "timeout",
    exit_code: u8 = 1,
    started_ns: u64 = 0,
    timeout_ns: u64 = 60_000_000_000,
    slice_budget: u64 = 100_000_000_000,
    log_lines: usize = 0,
    console_bytes: usize = 0,
    seen_sysreg: [128]u32 = @splat(0),
    seen_sysreg_n: usize = 0,
    verbose: bool = false,
    dtb_dump: ?[]const u8 = null,
    panic_events: usize = 0,
    dbg_tlb: usize = 0,
    guest_aborts: usize = 0,
    pending_esr_valid: bool = false,
    pending_esr: u64 = 0,

    pub fn init(ram_mb: u64, timeout_s: u64) !*System {
        if (ram_mb < 64) return error.TooSmall;
        const mem_size = ram_mb << 20;
        const total = aux_size + mem_size;
        const mem = try std.posix.mmap(null, total, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
        const cpu_mem = try std.posix.mmap(null, kwemu.cpu_size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
        const cpu: *Cpu = @ptrCast(@alignCast(cpu_mem.ptr));
        run_mod.cpuInit(cpu);
        const self = try std.heap.page_allocator.create(System);
        self.* = .{
            .buf = mem,
            .aux = mem[0..aux_size],
            .ram = mem[aux_size..],
            .mem_size = mem_size,
            .cpu = cpu,
            .shadow = .{ .aux = mem[0..aux_size], .cpu = cpu },
            .timeout_ns = timeout_s * 1_000_000_000,
        };
        // phys_base: guest PA p maps to host mem[p - aux_pa_base]
        cpu.phys_base = @intFromPtr(mem.ptr) -% aux_pa_base;
        kwemu.setPgd(cpu, shadow_root_pa);
        self.cpu.priv.dlog.n = 257; // full-scan flushes
        self.cpu.irq_pending = &self.irq_flag;
        if (builtin.cpu.arch == .x86_64) {
            self.jit = sysjit.Jit.create(std.heap.page_allocator) catch |err| blk: {
                elog("[sys] JIT init failed ({s}); interpreter only\n", .{@errorName(err)});
                break :blk null;
            };
            if (self.jit) |j| j.setSystemAddrs(@intFromPtr(&self.tpidr_el1), @intFromPtr(&self.tpidrro_el0), @intFromPtr(&self.cpacr_el1));
        }
        self.started_ns = hostNowNs();
        return self;
    }

    // ---- manual TLB fill (bypasses kwemu's Sv48-only translate, which
    // rejects high kernel VAs > 2^48) --------------------------------------
    const invalid_tag: u64 = std.math.maxInt(u64);
    const dtlb_n: usize = 1 << 14;
    const xtlb_n: usize = 256;

    fn flushTlbs(self: *System) void {
        // Force the core's full-scan path (not the fill log) and clear every
        // entry including ours.
        self.cpu.priv.dlog.n = 257;
        self.cpu.flushAll();
        self.cpu.priv.dlog.n = 257;
        if (self.jit) |j| j.invalidateChains();
    }
    fn wrmapLink(self: *System, i: usize, host_page: u64) void {
        const r = &self.cpu.priv.wrmap;
        const b: usize = @intCast((host_page >> 12) & (dtlb_n - 1));
        r.next[i] = r.head[b];
        r.head[b] = @intCast(i + 1);
    }
    fn wrmapUnlink(self: *System, i: usize) void {
        const r = &self.cpu.priv.wrmap;
        const e = self.cpu.priv.tlb_w[i];
        const host_page: u64 = ((e.tag & 0x7fff_ffff_ffff_ffff) << 12) +% e.add;
        const b: usize = @intCast((host_page >> 12) & (dtlb_n - 1));
        var p: *u16 = &r.head[b];
        while (p.* != 0) : (p = &r.next[p.* - 1]) {
            if (p.* - 1 == i) {
                p.* = r.next[i];
                return;
            }
        }
    }
    fn xmapLink(self: *System, i: usize, host_page: u64) void {
        const r = &self.cpu.priv.xrmap;
        const b: usize = @intCast((host_page >> 12) & (xtlb_n - 1));
        r.next[i] = r.head[b];
        r.head[b] = @intCast(i + 1);
    }
    fn xmapUnlink(self: *System, i: usize) void {
        const r = &self.cpu.priv.xrmap;
        const e = self.cpu.priv.tlb_x[i];
        const host_page: u64 = (e.tag << 12) +% e.add;
        const b: usize = @intCast((host_page >> 12) & (xtlb_n - 1));
        var p: *u16 = &r.head[b];
        while (p.* != 0) : (p = &r.next[p.* - 1]) {
            if (p.* - 1 == i) {
                p.* = r.next[i];
                return;
            }
        }
    }
    fn fillTlb(self: *System, va: u64, pa: u64, access: u32) void {
        const pa_page = pa & ~@as(u64, page_size - 1);
        const host_page: u64 = self.cpu.phys_base +% pa_page;
        const vpn = va >> 12;
        const add = host_page -% (vpn << 12);
        if (self.verbose and self.dbg_tlb < 40) {
            elog("[sys] tlb fill va=0x{x} pa=0x{x} access={d} pc=0x{x}\n", .{ va, pa, access, self.regs.pc });
            self.dbg_tlb += 1;
        }
        if (access == 2) { // exec
            const i: usize = @intCast(vpn & (xtlb_n - 1));
            const a = 2 * i;
            const x = &self.cpu.priv.tlb_x;
            if (x[a].tag != invalid_tag) {
                self.xmapUnlink(a);
                if (x[a + 1].tag != invalid_tag) self.xmapUnlink(a + 1);
                x[a + 1] = x[a];
                const hp1: u64 = (x[a + 1].tag << 12) +% x[a + 1].add;
                self.xmapLink(a + 1, hp1);
            }
            self.cpu.priv.gen += 1;
            x[a] = .{ .tag = vpn, .add = add, .gen = self.cpu.priv.gen, ._pad = 0 };
            self.xmapLink(a, host_page);
        } else if (access == 1) { // write
            const i: usize = @intCast(vpn & (dtlb_n - 1));
            if (self.cpu.priv.tlb_w[i].tag != invalid_tag) self.wrmapUnlink(i);
            self.cpu.priv.tlb_w[i] = .{ .tag = vpn | (@as(u64, 1) << 63), .add = add };
            self.wrmapLink(i, host_page);
        } else { // read
            const i: usize = @intCast(vpn & (dtlb_n - 1));
            self.cpu.priv.tlb_r[i] = .{ .tag = vpn, .add = add };
        }
    }

    fn physPtr(self: *System, pa: u64) ?[*]u8 {
        if (pa < aux_pa_base) return null;
        const off = pa - aux_pa_base;
        if (off >= self.buf.len) return null;
        return self.buf.ptr + @as(usize, @intCast(off));
    }
    fn readPhys(self: *System, comptime T: type, pa: u64) ?T {
        const p = self.physPtr(pa) orelse return null;
        return @as(*align(1) const T, @ptrCast(p)).*;
    }
    fn writePhys(self: *System, comptime T: type, pa: u64, v: T) bool {
        const p = self.physPtr(pa) orelse return false;
        @as(*align(1) T, @ptrCast(p)).* = v;
        return true;
    }
    fn inRam(self: *System, pa: u64) bool {
        return pa >= ram_base and pa - ram_base < self.mem_size;
    }

    // ---- ARMv8 stage-1 walker ------------------------------------------------
    pub fn translateVa(self: *System, va: u64, write: bool) ?u64 {
        const e = &self.cpu.priv.a64.el1;
        if ((e.sctlr_el1 & 1) == 0) {
            // MMU off: VA acts as PA (physical address space)
            const pa = va & 0x000f_ffff_ffff_ffff;
            if (self.inRam(pa) or (pa >= aux_pa_base and pa < ram_base)) return pa;
            return null;
        }
        return self.walkArm(e, va, write);
    }
    fn walkArm(self: *System, e: *state.El1State, va: u64, write: bool) ?u64 {
        const tcr = e.tcr_el1;
        const t0sz: u32 = @intCast(tcr & 0x3f);
        const t1sz: u32 = @intCast((tcr >> 16) & 0x3f);
        const eff = va;
        var use_ttbr1 = false;
        if (t1sz > 0 and t1sz < 64) {
            const bits: u32 = 64 - t1sz;
            if (bits < 64) {
                const top = va >> @intCast(bits);
                const want = (@as(u64, 1) << @intCast(t1sz)) - 1;
                if (top == want) use_ttbr1 = true;
            }
        }
        const tsz: u32 = if (use_ttbr1) t1sz else t0sz;
        if (tsz >= 64) return null;
        const addr_bits: u32 = 64 - tsz;
        if (addr_bits <= 12) return null;
        const levels: u32 = (addr_bits - 12 + 8) / 9;
        if (levels == 0 or levels > 5) return null;
        var lv: i32 = 4 - @as(i32, @intCast(levels));
        if (lv < -1) return null;
        const ttbr = if (use_ttbr1) e.ttbr1_el1 else e.ttbr0_el1;
        var table: u64 = ttbr & 0x0000_ffff_ffff_f000;
        if (table == 0) return null;
        while (true) : (lv += 1) {
            const shift: u6 = @intCast(12 + 9 * (3 - lv));
            const idx: u64 = (eff >> shift) & 0x1ff;
            const desc_pa = table + idx * 8;
            const desc = self.readPhys(u64, desc_pa) orelse return null;
            if (desc & 1 == 0) return null;
            if (lv == 3) {
                if ((desc & 3) != 3) return null;
                const pa = (desc & 0x0000_ffff_ffff_f000) | (eff & 0xfff);
                var nd = desc | (1 << 10); // AF
                if (write) nd |= (1 << 51); // dirty/DBM
                if (nd != desc) _ = self.writePhys(u64, desc_pa, nd);
                return pa;
            }
            if ((desc & 3) == 3) {
                table = desc & 0x0000_ffff_ffff_f000;
                continue;
            }
            if ((desc & 3) == 1 and lv >= 1) {
                const bshift: u6 = @intCast(12 + 9 * (3 - lv));
                const bmask: u64 = ~((@as(u64, 1) << bshift) - 1);
                const pa = (desc & 0x0000_ffff_ffff_f000 & bmask) | (eff & ((@as(u64, 1) << bshift) - 1));
                var nd = desc | (1 << 10);
                if (write) nd |= (1 << 51);
                if (nd != desc) _ = self.writePhys(u64, desc_pa, nd);
                return pa;
            }
            return null;
        }
    }

    fn fetchInsn(self: *System, va: u64) ?u32 {
        const pa = self.translateVa(va, false) orelse return null;
        return self.readPhys(u32, pa);
    }
    fn guestRead(self: *System, comptime T: type, va: u64) ?T {
        const pa = self.translateVa(va, false) orelse return null;
        return self.readPhys(T, pa);
    }
    fn guestWrite(self: *System, comptime T: type, va: u64, v: T) bool {
        const pa = self.translateVa(va, true) orelse return false;
        return self.writePhys(T, pa, v);
    }

    // ---- PL011 / GICv2 / timer MMIO -----------------------------------------
    fn mmioWrite(self: *System, pa: u64, size: u32, val64: u64) void {
        const val: u32 = @truncate(val64);
        if (pa >= 0x0900_0000 and pa < 0x0900_1000) {
            const off = pa - 0x0900_0000;
            switch (off) {
                0x00 => { // UARTDR
                    const ch: u8 = @truncate(val);
                    if (ch != 0) {
                        var b = [_]u8{ch};
                        hostWrite(1, &b);
                        self.console_bytes += 1;
                    }
                    if (self.console_bytes > 0 and ch == '\n') self.log_lines += 1;
                },
                0x24 => self.uart_ibrd = val & 0xffff,
                0x28 => self.uart_fbrd = val & 0x3f,
                0x2c => self.uart_lcr_h = val,
                0x30 => self.uart_cr = val,
                0x34 => self.uart_ifls = val,
                0x38 => self.uart_imsc = val,
                0x44 => self.uart_ris &= ~val,
                else => {},
            }
            return;
        }
        if (pa >= 0x0800_0000 and pa < 0x0801_0000) {
            const off = pa - 0x0800_0000;
            if (off >= 0x100 and off < 0x100 + 16) {
                const n = (off - 0x100) / 4;
                self.gicd_enable[@intCast(n)] |= val;
                return;
            }
            if (off >= 0x180 and off < 0x180 + 16) {
                const n = (off - 0x180) / 4;
                self.gicd_enable[@intCast(n)] &= ~val;
                return;
            }
            if (off >= 0x200 and off < 0x200 + 16) {
                const n = (off - 0x200) / 4;
                self.gicd_pending[@intCast(n)] |= val;
                return;
            }
            if (off >= 0x280 and off < 0x280 + 16) {
                const n = (off - 0x280) / 4;
                self.gicd_pending[@intCast(n)] &= ~val;
                return;
            }
            if (off >= 0x400 and off < 0x400 + 128) {
                const base: usize = @intCast(off - 0x400);
                inline for (0..4) |k| {
                    if (base + k < 128) self.gicd_priority[base + k] = @truncate(val >> @intCast(8 * k));
                }
                return;
            }
            if (off >= 0x800 and off < 0x800 + 128) {
                const base: usize = @intCast(off - 0x800);
                inline for (0..4) |k| {
                    if (base + k < 128) self.gicd_targets[base + k] = @truncate(val >> @intCast(8 * k));
                }
                return;
            }
            if (off >= 0xc00 and off < 0xc00 + 64 * 4) {
                const n: usize = @intCast((off - 0xc00) / 4);
                if (n < 64) self.gicd_config[n] = val;
                return;
            }
            switch (off) {
                0x000 => self.gicd_ctl = val,
                0xf00 => {}, // SGIR
                else => {},
            }
            return;
        }
        if (pa >= 0x0801_0000 and pa < 0x0802_0000) {
            const off = pa - 0x0801_0000;
            switch (off) {
                0x000 => self.gicc_ctl = val,
                0x004 => self.gicc_pmr = val,
                0x008 => self.gicc_bpr = val,
                0x010 => { // EOIR
                    const id = val & 0x3ff;
                    if (id < 128) self.gicd_active[id / 32] &= ~(@as(u32, 1) << @intCast(id % 32));
                    if (self.gicc_active_id == id) self.gicc_active_id = 1023;
                },
                0x024 => { // AEOIR
                    const id = val & 0x3ff;
                    if (id < 128) self.gicd_active[id / 32] &= ~(@as(u32, 1) << @intCast(id % 32));
                },
                else => {},
            }
            return;
        }
        elog("[sys] unknown MMIO write pa=0x{x} sz={d} val=0x{x} pc=0x{x}\n", .{ pa, size, val64, self.regs.pc });
    }

    fn mmioRead(self: *System, pa: u64, size: u32) u64 {
        if (pa >= 0x0900_0000 and pa < 0x0900_1000) {
            const off = pa - 0x0900_0000;
            const v: u32 = switch (off) {
                0x00 => 0, // UARTDR (RX empty)
                0x18 => 0x90, // UARTFR: TXFE|RXFE
                0x24 => self.uart_ibrd,
                0x28 => self.uart_fbrd,
                0x2c => self.uart_lcr_h,
                0x30 => self.uart_cr,
                0x34 => self.uart_ifls,
                0x38 => self.uart_imsc,
                0x3c => self.uart_ris | self.uart_imsc,
                0x40 => self.uart_ris,
                0x44 => self.uart_ris,
                0x48 => 0,
                // PrimeCell / PL011 ID registers (amba bus identification)
                0xfe0 => 0x11,
                0xfe4 => 0x10,
                0xfe8 => 0x04,
                0xfec => 0x00,
                0xff0 => 0x0d,
                0xff4 => 0xf0,
                0xff8 => 0x05,
                0xffc => 0xb1,
                else => 0,
            };
            return v;
        }
        if (pa >= 0x0800_0000 and pa < 0x0801_0000) {
            const off = pa - 0x0800_0000;
            if (off >= 0x100 and off < 0x100 + 16) return self.gicd_enable[@intCast((off - 0x100) / 4)];
            if (off >= 0x180 and off < 0x180 + 16) return self.gicd_enable[@intCast((off - 0x180) / 4)];
            if (off >= 0x200 and off < 0x200 + 16) return self.gicd_pending[@intCast((off - 0x200) / 4)];
            if (off >= 0x280 and off < 0x280 + 16) return self.gicd_pending[@intCast((off - 0x280) / 4)];
            if (off >= 0x400 and off < 0x400 + 128) {
                const base: usize = @intCast(off - 0x400);
                var v: u32 = 0;
                inline for (0..4) |k| {
                    if (base + k < 128) v |= @as(u32, self.gicd_priority[base + k]) << @intCast(8 * k);
                }
                return v;
            }
            if (off >= 0x800 and off < 0x800 + 128) {
                const base: usize = @intCast(off - 0x800);
                var v: u32 = 0;
                inline for (0..4) |k| {
                    if (base + k < 128) v |= @as(u32, self.gicd_targets[base + k]) << @intCast(8 * k);
                }
                return v;
            }
            if (off >= 0xc00 and off < 0xc00 + 64 * 4) {
                const n: usize = @intCast((off - 0xc00) / 4);
                return if (n < 64) self.gicd_config[n] else 0;
            }
            return switch (off) {
                0x000 => self.gicd_ctl,
                0x004 => 3, // ITLinesNumber = 3 (128 IRQs)
                0x008 => 0x0000_0000, // IIDR
                0x014 => 0x0000_0000, // TYPER2
                else => 0,
            };
        }
        if (pa >= 0x0801_0000 and pa < 0x0802_0000) {
            const off = pa - 0x0801_0000;
            switch (off) {
                0x000 => return self.gicc_ctl,
                0x004 => return self.gicc_pmr,
                0x008 => return self.gicc_bpr,
                0x00c => { // IAR
                    if ((self.gicc_ctl & 1) == 0) return 1023;
                    const id = self.gicPickPending();
                    if (id < 128) {
                        self.gicd_pending[id / 32] &= ~(@as(u32, 1) << @intCast(id % 32));
                        self.gicd_active[id / 32] |= (@as(u32, 1) << @intCast(id % 32));
                        self.gicc_active_id = id;
                        return id;
                    }
                    return 1023;
                },
                0x014 => return if (self.gicc_active_id < 128) self.gicc_active_id else 1023, // RPR
                0x018 => return self.gicPickPending(), // HPPIR
                0x0d0 => return 0x0202_043b, // DIR (GICv2)
                else => return 0,
            }
        }
        elog("[sys] unknown MMIO read pa=0x{x} sz={d} pc=0x{x}\n", .{ pa, size, self.regs.pc });
        return 0;
    }

    fn gicPickPending(self: *System) u32 {
        if ((self.gicd_ctl & 1) == 0) return 1023;
        if (self.gicc_pmr == 0) return 1023;
        for (0..128) |id| {
            const w = id / 32;
            const bit: u32 = @as(u32, 1) << @intCast(id % 32);
            const pend = self.gicd_pending[w] & bit != 0;
            const en = self.gicd_enable[w] & bit != 0;
            const act = self.gicd_active[w] & bit != 0;
            if (pend and en and !act and self.gicd_priority[id] < self.gicc_pmr) return @intCast(id);
        }
        return 1023;
    }
    fn gicSetPending(self: *System, id: usize) void {
        if (id < 128) self.gicd_pending[id / 32] |= (@as(u32, 1) << @intCast(id % 32));
    }
    fn timerExpiredVirt(self: *System) bool {
        return (self.cntv_ctl & 1) != 0 and (self.cntv_ctl & 2) == 0 and self.cpu.icount >= self.cntv_cval;
    }
    fn timerExpiredPhys(self: *System) bool {
        return (self.cntp_ctl & 1) != 0 and (self.cntp_ctl & 2) == 0 and self.cpu.icount >= self.cntp_cval;
    }
    fn updateTimer(self: *System) void {
        if (self.timerExpiredVirt()) self.gicSetPending(27);
        if (self.timerExpiredPhys()) self.gicSetPending(30);
    }

    // ---- va -> pa and fault handling ----------------------------------------
    fn mmioFault(self: *System, va: u64, access: u32) bool {
        // access 0 read, 1 write, 2 exec
        if (access == 2) return false;
        const pa = self.translateVa(va, access == 1) orelse return false;
        if (self.inRam(pa) or (pa >= aux_pa_base and pa < ram_base)) return false;
        const insn = self.fetchInsn(self.regs.pc) orelse return false;
        const op = self.decodeMemOp(insn) orelse return false;
        if (!op.valid) return false;
        if (!op.load) {
            if (op.pair) {
                self.mmioWrite(pa, op.size_bytes, getX(&self.regs, op.rt));
                self.mmioWrite(pa + op.size_bytes, op.size_bytes, getX(&self.regs, op.rt2));
            } else if (op.simd) {
                self.mmioWrite(pa, op.size_bytes, @truncate(self.regs.v[op.rt & 31]));
            } else {
                self.mmioWrite(pa, op.size_bytes, getX(&self.regs, op.rt));
            }
        } else {
            if (op.pair) {
                const v1 = self.mmioRead(pa, op.size_bytes);
                const v2 = self.mmioRead(pa + op.size_bytes, op.size_bytes);
                setX(&self.regs, op.rt, v1);
                setX(&self.regs, op.rt2, v2);
            } else if (op.simd) {
                const v = self.mmioRead(pa, op.size_bytes);
                self.regs.v[op.rt & 31] = v;
            } else {
                var v = self.mmioRead(pa, op.size_bytes);
                if (op.signed32 and op.size_bytes == 4) v = sext32(v);
                setX(&self.regs, op.rt, v);
            }
        }
        if (op.wb) setRegSp(&self.regs, op.wb_reg, op.wb_val);
        self.regs.pc +%= 4;
        return true;
    }

    fn decodeMemOp(self: *System, inst: u32) ?MemOp {
        var op: MemOp = .{};
        // single load/store: bits 29:27 == 111
        if ((inst & 0x3800_0000) == 0x3800_0000 and (inst & 0x3f00_0000) != 0x0800_0000 and (inst & 0x3b00_0000) != 0x1800_0000) {
            const size_bits: u5 = @intCast((inst >> 30) & 3);
            const opc: u32 = (inst >> 22) & 3;
            const simd = (inst >> 26) & 1 != 0;
            op.size_bytes = @intCast(@as(u32, 1) << size_bits);
            if (simd and size_bits == 0 and opc >= 2) op.size_bytes = 16;
            op.simd = simd;
            op.load = if (simd) (opc & 1) != 0 else (opc != 0);
            op.signed32 = (!simd and opc == 3);
            op.signed_small = (!simd and opc == 2);
            op.rt = @intCast(inst & 31);
            op.rt2 = 0;
            const rn: u32 = (inst >> 5) & 31;
            const base = getRegSp(&self.regs, rn);
            var off: i64 = 0;
            var mode: u32 = 0; // 0 offset, 1 post, 2 unpriv/offset, 3 pre
            if ((inst >> 24) & 1 != 0) {
                off = @as(i64, @intCast((inst >> 10) & 0xfff)) << @intCast(size_bits);
            } else {
                if ((inst >> 26) & 1 != 0) return null; // SIMD bit makes mode field differ; not needed
                if ((inst >> 21) & 1 != 0) return null; // register offset
                mode = (inst >> 10) & 3;
                const imm9: u32 = (inst >> 12) & 0x1ff;
                const s9: i64 = if (imm9 & 0x100 != 0) @as(i64, imm9) - 0x200 else @intCast(imm9);
                off = s9;
            }
            const offu: u64 = @bitCast(off);
            op.va = base +% offu;
            op.wb = (mode == 1 or mode == 3);
            op.wb_reg = @intCast(rn);
            op.wb_val = base +% offu;
            op.valid = true;
            return op;
        }
        // pair load/store: bits 29:27 == 101
        if ((inst & 0x3800_0000) == 0x2800_0000) {
            const opc: u32 = (inst >> 30) & 3;
            if (opc == 3) return null;
            const simd = (inst >> 26) & 1 != 0;
            const load = (inst >> 22) & 1 != 0;
            const idx: u32 = (inst >> 23) & 7;
            const scale: u5 = if (simd) @intCast(2 + opc) else if (opc == 2) 3 else 2;
            op.size_bytes = @intCast(@as(u32, 1) << scale);
            op.pair = true;
            op.load = load;
            op.simd = simd;
            op.rt = @intCast(inst & 31);
            op.rt2 = @intCast((inst >> 10) & 31);
            op.signed32 = (!simd and opc == 1);
            const rn: u32 = (inst >> 5) & 31;
            const base = getRegSp(&self.regs, rn);
            const imm7: u32 = (inst >> 15) & 0x7f;
            const s7: i64 = if (imm7 & 0x40 != 0) @as(i64, imm7) - 0x80 else @intCast(imm7);
            const off = s7 << @intCast(scale);
            const offu: u64 = @bitCast(off);
            const post = (idx == 1);
            op.va = base +% (if (post) 0 else offu);
            op.wb = (idx == 1 or idx == 3);
            op.wb_reg = @intCast(rn);
            op.wb_val = base +% offu;
            op.valid = true;
            return op;
        }
        return null;
    }

    fn injectGuestAbort(self: *System, va: u64, access: u32) bool {
        const e = &self.cpu.priv.a64.el1;
        if (e.current_el != 1 and e.current_el != 0) return false;
        const from_el = e.current_el;
        self.far_el1 = va;
        const is_exec = access == 2;
        const ec: u64 = if (is_exec) (if (from_el == 1) 0x21 else 0x20) else (if (from_el == 1) 0x25 else 0x24);
        const iss_write: u64 = if (!is_exec and access == 1) (1 << 6) else 0;
        const fsc: u64 = 0x4; // translation fault, level 0
        self.esr_el1 = (ec << 26) | (1 << 25) | iss_write | fsc;
        self.pending_esr = self.esr_el1;
        self.pending_esr_valid = true;
        e.elr_el1 = self.regs.pc;
        e.spsr_el1 = (@as(u64, self.regs.nzcv) & 0xf000_0000) | (@as(u64, e.daif & 0xf) << 6) | (@as(u64, 1) << 4) | (@as(u64, from_el) << 2);
        if (from_el == 1) {
            e.sp_el1 = getRegSp(&self.regs, 31);
        } else {
            e.sp_el0 = getRegSp(&self.regs, 31);
            setRegSp(&self.regs, 31, e.sp_el1);
        }
        e.current_el = 1;
        e.daif = 0xf;
        const vec_off: u64 = if (from_el == 1) (if (is_exec) 0x200 else 0x200) else (if (is_exec) 0x400 else 0x400);
        self.regs.pc = self.vbar_real + vec_off;
        if (self.verbose and self.guest_aborts < 12) {
            elog("[sys] inject {s} abort to EL1 from EL{d} va=0x{x} pc=0x{x} esr=0x{x}\n", .{ if (is_exec) "instr" else "data", from_el, va, e.elr_el1, self.esr_el1 });
        }
        self.guest_aborts += 1;
        return true;
    }

    fn faultHandler(self: *System, va: u64, access: u32) bool {
        const pa = self.translateVa(va, access == 1) orelse {
            // Guest translation fault: deliver a synchronous abort to the
            // guest kernel (demand paging, BSS zeroing, user stack growth).
            return self.injectGuestAbort(va, access);
        };
        if (self.inRam(pa) or (pa >= aux_pa_base and pa < ram_base)) {
            self.fillTlb(va, pa, access);
            return true;
        }
        if (access == 2) {
            elog("[sys] exec fault at non-RAM pa=0x{x} va=0x{x}\n", .{ pa, va });
            return false;
        }
        return self.mmioFault(va, access);
    }

    // ---- system register emulation (illegal path) ---------------------------
    fn sysregSeen(self: *System, enc: u32) bool {
        for (self.seen_sysreg[0..self.seen_sysreg_n]) |x| if (x == enc) return true;
        if (self.seen_sysreg_n < self.seen_sysreg.len) {
            self.seen_sysreg[self.seen_sysreg_n] = enc;
            self.seen_sysreg_n += 1;
        }
        return false;
    }
    fn emulateSysReg(self: *System, op0: u32, op1: u32, crn: u32, crm: u32, op2: u32, rt: u32, is_read: bool) bool {
        const e = &self.cpu.priv.a64.el1;
        const enc = (op0 << 14) | (op1 << 11) | (crn << 7) | (crm << 3) | op2;
        const x = if (is_read) @as(u64, 0) else getX(&self.regs, rt);
        // Patched MRS/MSR TPIDRRO_EL0 (op1=3, CRn 15, CRm 0, op2 3).
        if (op0 == 3 and op1 == 3 and crn == 15 and crm == 0 and op2 == 3) {
            if (is_read) setX(&self.regs, rt, self.tpidrro_el0) else self.tpidrro_el0 = x;
            return true;
        }
        // Patched MRS/MSR SP_EL0 (CRn 15, CRm 1, op2 0): real architectural
        // SP_EL0 bank (E0-a maps the real encoding to .sp_el1).
        if (op0 == 3 and op1 == 0 and crn == 15 and crm == 1 and op2 == 0) {
            if (is_read) setX(&self.regs, rt, self.cpu.priv.a64.el1.sp_el0) else self.cpu.priv.a64.el1.sp_el0 = x;
            return true;
        }
        // Patched MRS ID_AA64* (CRn 15): serve sensible EL1 values.
        if (op0 == 3 and op1 == 0 and crn == 15) {
            if (is_read) setX(&self.regs, rt, idRegValue(crm, op2)) else {}
            return true;
        }
        // match common encodings by exact tuple
        const is = struct {
            fn f(a: u32, b: u32, c: u32, d: u32, f_: u32, op0_: u32, op1_: u32, crn_: u32, crm_: u32, op2_: u32) bool {
                _ = a; _ = b; _ = c; _ = d; _ = f_;
                _ = op0_; _ = op1_; _ = crn_; _ = crm_; _ = op2_;
                return false;
            }
        }.f;
        _ = is;
        // CurrentEL: S3_0_C4_C2_2
        if (!is_read and false) {}
        if (op0 == 3 and op1 == 0 and crn == 4 and crm == 2 and op2 == 2) {
            if (is_read) setX(&self.regs, rt, @as(u64, e.current_el) << 2) else {}
            return true;
        }
        // DAIF: S3_3_C4_C2_1
        if (op0 == 3 and op1 == 3 and crn == 4 and crm == 2 and op2 == 1) {
            if (is_read) setX(&self.regs, rt, @as(u64, e.daif) << 6) else e.daif = @truncate((x >> 6) & 0xf);
            return true;
        }
        // SP_EL1 real encoding: S3_0_C4_C1_1 (E0-a handles op2=0 = SP_EL0 wrongly)
        if (op0 == 3 and op1 == 0 and crn == 4 and crm == 1 and op2 == 1) {
            if (is_read) {
                setX(&self.regs, rt, getRegSp(&self.regs, 31));
            } else {
                setRegSp(&self.regs, 31, x);
                e.sp_el1 = x;
            }
            return true;
        }
        // TPIDR_EL1: S3_0_C13_C0_4
        if (op0 == 3 and op1 == 0 and crn == 13 and crm == 0 and op2 == 4) {
            if (is_read) setX(&self.regs, rt, self.tpidr_el1) else self.tpidr_el1 = x;
            return true;
        }
        // CPACR_EL1: S3_0_C1_C0_2
        if (op0 == 3 and op1 == 0 and crn == 1 and crm == 0 and op2 == 2) {
            if (is_read) setX(&self.regs, rt, self.cpacr_el1) else self.cpacr_el1 = x;
            return true;
        }
        // ESR_EL1: S3_0_C5_C2_0; FAR_EL1: S3_0_C6_C0_0
        if (op0 == 3 and op1 == 0 and crn == 5 and crm == 2 and op2 == 0) {
            if (is_read) {
                var v = self.esr_el1;
                if (self.pending_esr_valid) {
                    v = self.pending_esr;
                    self.pending_esr_valid = false;
                } else if (e.current_el == 1 and e.elr_el1 != 0) {
                    // E0-a's SVC entry does not update ESR_EL1; synthesize
                    // the architectural SVC64 ESR (EC=0x15, IL=1, imm16=0).
                    v = (0x15 << 26) | (1 << 25);
                    self.esr_el1 = v;
                }
                setX(&self.regs, rt, v);
            } else self.esr_el1 = x;
            return true;
        }
        if (op0 == 3 and op1 == 0 and crn == 6 and crm == 0 and op2 == 0) {
            if (is_read) setX(&self.regs, rt, self.far_el1) else self.far_el1 = x;
            return true;
        }
        // CNTFRQ read / writes ignored
        if (op0 == 3 and op1 == 3 and crn == 14 and crm == 0 and op2 == 0) {
            if (is_read) setX(&self.regs, rt, 1_000_000_000) else {}
            return true;
        }
        // CNTPCT_EL0: S3_3_C14_C0_1; CNTVCT_EL0 core handles
        if (op0 == 3 and op1 == 3 and crn == 14 and crm == 0 and op2 == 1) {
            if (is_read) setX(&self.regs, rt, self.cpu.icount) else {}
            return true;
        }
        // CNTP timer: CRm=2: TVAL op0? op2=0, CTL=1, CVAL=2
        if (op0 == 3 and op1 == 3 and crn == 14 and crm == 2) {
            if (op2 == 0) { // TVAL
                if (is_read) {
                    const diff = self.cntp_cval -% self.cpu.icount;
                    setX(&self.regs, rt, sext32(diff));
                } else {
                    self.cntp_cval = self.cpu.icount +% sext32(x);
                }
                return true;
            }
            if (op2 == 1) { // CTL
                if (is_read) setX(&self.regs, rt, self.cntp_ctl) else self.cntp_ctl = @as(u32, @truncate(x)) & 7;
                return true;
            }
            if (op2 == 2) { // CVAL
                if (is_read) setX(&self.regs, rt, self.cntp_cval) else self.cntp_cval = x;
                return true;
            }
        }
        // CNTV timer: CRm=3: TVAL op2=0, CTL=1, CVAL=2
        if (op0 == 3 and op1 == 3 and crn == 14 and crm == 3) {
            if (op2 == 0) {
                if (is_read) {
                    const diff = self.cntv_cval -% self.cpu.icount;
                    setX(&self.regs, rt, sext32(diff));
                } else {
                    self.cntv_cval = self.cpu.icount +% sext32(x);
                }
                return true;
            }
            if (op2 == 1) {
                if (is_read) {
                    var v = self.cntv_ctl;
                    if (self.timerExpiredVirt()) v |= 4;
                    setX(&self.regs, rt, v);
                } else self.cntv_ctl = @as(u32, @truncate(x)) & 7;
                return true;
            }
            if (op2 == 2) {
                if (is_read) setX(&self.regs, rt, self.cntv_cval) else self.cntv_cval = x;
                return true;
            }
        }
        // CNTKCTL_EL1: S3_0_C14_C1_0
        if (op0 == 3 and op1 == 0 and crn == 14 and crm == 1 and op2 == 0) {
            if (is_read) setX(&self.regs, rt, self.cntkctl) else self.cntkctl = x;
            return true;
        }
        // Cache ID registers: return 0 to advertise no cache geometry quirks
        if (op0 == 3 and op1 == 1 and crn == 0 and (crm == 0 or crm == 1)) {
            if (is_read) setX(&self.regs, rt, 0) else {}
            return true;
        }
        // ID_AA64MMFR0 etc core handles crn=0 crm>=2; fallback unknown
        if (!self.sysregSeen(enc)) {
            elog("[sys] unhandled sysreg {s} op0={d} op1={d} crn={d} crm={d} op2={d} rt={d} pc=0x{x}\n", .{ if (is_read) "MRS" else "MSR", op0, op1, crn, crm, op2, rt, self.regs.pc });
        }
        if (is_read) setX(&self.regs, rt, 0);
        return true;
    }

    fn emulateSystem(self: *System, inst: u32) bool {
        const l = (inst >> 21) & 1;
        const op0 = (inst >> 19) & 3;
        const op1 = (inst >> 16) & 7;
        const crn = (inst >> 12) & 0xf;
        const crm = (inst >> 8) & 0xf;
        const op2 = (inst >> 5) & 7;
        const rt = inst & 31;
        const is_read = l == 1;
        const e = &self.cpu.priv.a64.el1;
        if (op0 == 0) {
            // MSR (immediate) / hints / barriers not handled by core
            if (l != 0) return false;
            if (op1 == 3 and (crn == 2 or crn == 3)) return true;
            if (crn == 4) {
                // MSR immediate PSTATE fields: DAIF handled by core; SPSel etc
                if (op1 == 0 and op2 == 0) { // SPSel
                    const sel = (crm & 1) != 0;
                    if (e.current_el == 1) {
                        if (sel) {
                            // already on SP_EL1 in our model
                        } else {
                            e.sp_el1 = getRegSp(&self.regs, 31);
                            setRegSp(&self.regs, 31, e.sp_el0);
                        }
                    }
                    return true;
                }
                return true; // PAN, UAO, SSBS, DIT, TCO: no-op
            }
            return false;
        }
        if (op0 == 1) {
            if (l != 0) return false; // SYSL
            if (crn == 8) { // TLBI
                if ((crm == 3 or crm == 7) and (op2 & 1) == 1) {
                    // VA-based (VAE1*/VAAE1*/VALE1*/VAALE1*): operand Xt has
                    // VA[55:12] in bits [43:0] (ASID in [63:48]).
                    const raw = getX(&self.regs, rt);
                    const v44 = raw & 0x0000_0fff_ffff_ffff;
                    const vpn = if ((v44 & (@as(u64, 1) << 43)) != 0) v44 | 0xffff_f000_0000_0000 else v44;
                    self.cpu.flushRange(vpn << 12, (vpn << 12) +% 0x1000);
                    if (self.jit) |j| j.invalidateRange(vpn << 12, (vpn << 12) +% 0x1000);
                } else {
                    self.flushTlbs();
                }
                return true;
            }
            if (crn == 7) { // DC / IC EL1
                if (crm == 5 and op2 == 1) { // IC IVAU
                    const va = getX(&self.regs, rt);
                    self.cpu.icInvalidate(va);
                    if (self.jit) |j| j.invalidateRange(va & ~@as(u64, page_size - 1), (va & ~@as(u64, page_size - 1)) +% page_size);
                    return true;
                }
                if (crm == 4 and op2 == 1) { // DC ZVA
                    const va = getX(&self.regs, rt);
                    const base = va & ~@as(u64, 63);
                    var i: u64 = 0;
                    while (i < 64) : (i += 8) _ = self.guestWrite(u64, base + i, 0);
                    return true;
                }
                // DC CVAC/CVAU/CIVAC/IVAC, etc: no-op
                return true;
            }
            if (crn == 0 and op1 == 3 and crm == 0) return true; // AT? no-op
            if (crn == 0 and op1 == 3 and crm >= 4) return true; // AT S1E1R etc
            if (crn == 7 and op1 == 3) return true; // EL0 DC/IC handled by core mostly
            if (!self.sysregSeen(0x1000_0000 | inst)) {
                elog("[sys] unhandled SYS inst=0x{x} op1={d} crn={d} crm={d} op2={d} pc=0x{x}\n", .{ inst, op1, crn, crm, op2, self.regs.pc });
            }
            return true;
        }
        if (op0 == 2 or op0 == 3) {
            return self.emulateSysReg(op0, op1, crn, crm, op2, rt, is_read);
        }
        return false;
    }

    fn emulatePsci(self: *System, inst: u32) bool {
        const id = getX(&self.regs, 0);
        const func = id & 0x0000_ffff;
        // PSCI 0.2/1.1 32-bit (0x8400xxxx) and 64-bit (0xC400xxxx)
        const is_psci = (id >> 16) == 0x8400 or (id >> 16) == 0xc400 or (id >> 24) == 0x84 or (id >> 24) == 0xc4;
        const base_id = id & 0xffff_fff0;
        const ok_base = (base_id == 0x8400_0000) or (base_id == 0xc400_0000);
        if (!is_psci or !ok_base) {
            if (!self.sysregSeen(0x2000_0000 | inst)) elog("[sys] unhandled HVC/SMC inst=0x{x} x0=0x{x} pc=0x{x}\n", .{ inst, id, self.regs.pc });
            setX(&self.regs, 0, 0xffff_ffff);
            return true;
        }
        switch (func & 0xff) {
            0x00 => setX(&self.regs, 0, 0x0001_0001), // PSCI_VERSION 1.1
            0x01 => setX(&self.regs, 0, 0xffff_ffff), // CPU_SUSPEND unsupported
            0x02 => { // CPU_OFF
                @atomicStore(bool, &self.stopped, true, .release);
                self.stop_reason = "psci-cpu-off";
                self.exit_code = 0;
                setX(&self.regs, 0, 0);
            },
            0x03 => setX(&self.regs, 0, 0xffff_ffff), // CPU_ON unsupported
            0x04 => setX(&self.regs, 0, 0xffff_ffff), // AFFINITY_INFO
            0x06 => setX(&self.regs, 0, 0xffff_ffff), // MIGRATE
            0x08 => { // SYSTEM_OFF
                @atomicStore(bool, &self.stopped, true, .release);
                self.stop_reason = "psci-system-off";
                self.exit_code = 0;
                setX(&self.regs, 0, 0);
            },
            0x09 => { // SYSTEM_RESET
                @atomicStore(bool, &self.stopped, true, .release);
                self.stop_reason = "psci-system-reset";
                self.exit_code = 0;
                setX(&self.regs, 0, 0);
            },
            0x0a => setX(&self.regs, 0, 0xffff_ffff), // PSCI_FEATURES
            0x0b => setX(&self.regs, 0, 0xffff_ffff), // CPU_FREEZE
            else => setX(&self.regs, 0, 0xffff_ffff),
        }
        return true;
    }

    fn illegalHandler(self: *System) bool {
        const inst = self.fetchInsn(self.regs.pc) orelse {
            elog("[sys] illegal at unfetchable pc=0x{x}\n", .{self.regs.pc});
            return false;
        };
        if ((inst & 0xffc0_0000) == 0xd500_0000) {
            if (self.emulateSystem(inst)) {
                self.regs.pc +%= 4;
                return true;
            }
        }
        if ((inst & 0xffe0_001f) == 0xd400_0002 or (inst & 0xffe0_001f) == 0xd400_0003) { // HVC/SMC
            if (self.emulatePsci(inst)) {
                self.regs.pc +%= 4;
                return true;
            }
        }
        if (self.panic_events < 16) {
            elog("[sys] ILLEGAL inst=0x{x} at pc=0x{x} (event insn=0x{x})\n", .{ inst, self.regs.pc, self.cpu.ev.insn });
            self.panic_events += 16;
        }
        return false;
    }

    // ---- state sync / interrupt injection -----------------------------------
    fn syncTranslationState(self: *System) void {
        const e = &self.cpu.priv.a64.el1;
        // VBAR bias accounting: kernel must write +0x400 before SVC works.
        if (e.vbar_el1 != self.vbar_biased) {
            if (e.vbar_el1 != self.vbar_real) {
                self.vbar_real = e.vbar_el1;
            }
            self.vbar_biased = self.vbar_real + 0x400;
            e.vbar_el1 = self.vbar_biased;
        }
        const new_ttbr1 = e.ttbr1_el1 != self.last_ttbr1;
        const old_b1 = self.last_ttbr1 & 0x0000_ffff_ffff_f000;
        const new_b1 = e.ttbr1_el1 & 0x0000_ffff_ffff_f000;
        const kpti_pair = (old_b1 == 0x41f2_6000 or old_b1 == 0x41f2_8000) and (new_b1 == 0x41f2_6000 or new_b1 == 0x41f2_8000);
        if (e.sctlr_el1 != self.last_sctlr or e.ttbr0_el1 != self.last_ttbr0 or
            (new_ttbr1 and !kpti_pair) or e.tcr_el1 != self.last_tcr or e.mair_el1 != self.last_mair)
        {
            self.last_sctlr = e.sctlr_el1;
            self.last_ttbr0 = e.ttbr0_el1;
            self.last_ttbr1 = e.ttbr1_el1;
            self.last_tcr = e.tcr_el1;
            self.last_mair = e.mair_el1;
            if (self.verbose) {
                elog("[sys] mmu state changed pc=0x{x} sctlr=0x{x} ttbr0=0x{x} ttbr1=0x{x} tcr=0x{x} mair=0x{x}\n", .{ self.regs.pc, e.sctlr_el1, e.ttbr0_el1, e.ttbr1_el1, e.tcr_el1, e.mair_el1 });
            }
            self.flushTlbs();
        } else if (new_ttbr1) {
            self.last_ttbr1 = e.ttbr1_el1;
        }
    }
    fn injectPendingIrq(self: *System) bool {
        self.updateTimer();
        const e = &self.cpu.priv.a64.el1;
        if ((self.gicd_ctl & 1) == 0 or (self.gicc_ctl & 1) == 0) return false;
        if (self.gicPickPending() >= 128) return false;
        if (e.current_el == 1) {
            if ((e.daif & 2) != 0) return false; // I masked
        }
        const from_el = e.current_el;
        e.elr_el1 = self.regs.pc;
        e.spsr_el1 = (@as(u64, self.regs.nzcv) & 0xf000_0000) | (@as(u64, e.daif & 0xf) << 6) | (@as(u64, 1) << 4) | (@as(u64, from_el) << 2);
        if (from_el == 1) {
            e.sp_el1 = getRegSp(&self.regs, 31);
        } else {
            e.sp_el0 = getRegSp(&self.regs, 31);
            setRegSp(&self.regs, 31, e.sp_el1);
        }
        e.current_el = 1;
        e.daif = 0xf;
        self.regs.pc = self.vbar_real + (if (from_el == 0) @as(u64, 0x480) else @as(u64, 0x280));
        return true;
    }

    pub fn loadArtifacts(self: *System, kernel: []const u8, initrd: []const u8) !void {
        const hdr = parseImageHeader(kernel);
        if (!hdr.valid) return error.BadImage;
        if (kernel_load_pa - ram_base + kernel.len > self.mem_size) return error.KernelTooBig;
        const koff: usize = @intCast(kernel_load_pa - aux_pa_base);
        @memcpy(self.buf[koff .. koff + kernel.len], kernel);
        // E1-a workaround: kwemu's core returns EL0-safe ID_AA64* values with
        // TGRan4 = 0xf, which makes Linux park (unsupported 4KB pages). Patch
        // every MRS ID_AA64* in .text to an unallocated sysreg encoding
        // (S3_0_C0_C15_*) that our illegal path serves with sensible EL1 ID
        // values, until the core grows proper EL1 ID registers.
        const text_start: usize = koff + 0x10000;
        const text_len: usize = @min(@as(usize, 0x01e1_0000), kernel.len -| 0x10000);
        var id_patched: usize = 0;
        var sp0_patched: usize = 0;
        var tpidrro_patched: usize = 0;
        var off: usize = text_start & ~@as(usize, 3);
        const text_end = @min(text_start + text_len, self.buf.len);
        const V = @Vector(8, u32);
        const v_id_p: V = @splat(0xd538_0000);
        const v_id_m: V = @splat(0xffff_f000);
        const v_sp_m: V = @splat(0xffff_ffe0);
        const v_sp_p1: V = @splat(0xd538_4100);
        const v_sp_p2: V = @splat(0xd518_4100);
        const v_tp_p1: V = @splat(0xd53b_d060);
        const v_tp_p2: V = @splat(0xd51b_d060);
        while (off + 32 <= text_end) : (off += 32) {
            const v: V = @bitCast(self.buf[off..][0..32].*);
            const hit = @reduce(.Or, ((v & v_id_m) == v_id_p) | ((v & v_sp_m) == v_sp_p1) | ((v & v_sp_m) == v_sp_p2) | ((v & v_sp_m) == v_tp_p1) | ((v & v_sp_m) == v_tp_p2));
            if (!hit) continue;
            const seg_end = off + 32;
            var w = off;
            while (w < seg_end) : (w += 4) {
                const inst = rd32le(self.buf[w .. w + 4]);
                if ((inst & 0xffff_f000) == 0xd538_0000) {
                    const crn = (inst >> 12) & 0xf;
                    const crm = (inst >> 8) & 0xf;
                    if (crn == 0 and crm >= 2 and crm <= 7) {
                        wr32le(self.buf[w .. w + 4], inst | (0xf << 12));
                        id_patched += 1;
                        if (self.verbose) elog("[sys] patched ID MRS @0x{x} inst=0x{x}\n", .{ kernel_load_pa + (w - koff), inst });
                    }
                }
                if (((inst & 0xffff_ffe0) == 0xd538_4100) or ((inst & 0xffff_ffe0) == 0xd518_4100)) {
                    const ni = (inst & ~@as(u32, 0xf << 12)) | (0xf << 12);
                    wr32le(self.buf[w .. w + 4], ni);
                    sp0_patched += 1;
                    if (self.verbose) elog("[sys] patched SP_EL0 @0x{x} inst=0x{x}\n", .{ kernel_load_pa + (w - koff), inst });
                }
                if (((inst & 0xffff_ffe0) == 0xd53b_d060) or ((inst & 0xffff_ffe0) == 0xd51b_d060)) {
                    const ni = (inst & ~@as(u32, 0xf << 12)) | (0xf << 12);
                    wr32le(self.buf[w .. w + 4], ni);
                    tpidrro_patched += 1;
                    if (self.verbose) elog("[sys] patched TPIDRRO_EL0 @0x{x} inst=0x{x}\n", .{ kernel_load_pa + (w - koff), inst });
                }
            }
        }
        while (off + 4 <= text_end) : (off += 4) {
            const inst = rd32le(self.buf[off .. off + 4]);
            if ((inst & 0xffff_f000) == 0xd538_0000) {
                const crn = (inst >> 12) & 0xf;
                const crm = (inst >> 8) & 0xf;
                if (crn == 0 and crm >= 2 and crm <= 7) {
                    wr32le(self.buf[off .. off + 4], inst | (0xf << 12));
                    id_patched += 1;
                    if (self.verbose) elog("[sys] patched ID MRS @0x{x} inst=0x{x}\n", .{ kernel_load_pa + (off - koff), inst });
                }
            }
            if (((inst & 0xffff_ffe0) == 0xd538_4100) or ((inst & 0xffff_ffe0) == 0xd518_4100)) {
                const ni = (inst & ~@as(u32, 0xf << 12)) | (0xf << 12);
                wr32le(self.buf[off .. off + 4], ni);
                sp0_patched += 1;
                if (self.verbose) elog("[sys] patched SP_EL0 @0x{x} inst=0x{x}\n", .{ kernel_load_pa + (off - koff), inst });
            }
            if (((inst & 0xffff_ffe0) == 0xd53b_d060) or ((inst & 0xffff_ffe0) == 0xd51b_d060)) {
                const ni = (inst & ~@as(u32, 0xf << 12)) | (0xf << 12);
                wr32le(self.buf[off .. off + 4], ni);
                tpidrro_patched += 1;
                if (self.verbose) elog("[sys] patched TPIDRRO_EL0 @0x{x} inst=0x{x}\n", .{ kernel_load_pa + (off - koff), inst });
            }
        }
        elog("[sys] workaround patches: {d} ID_AA64* MRS, {d} SP_EL0, {d} TPIDRRO_EL0\n", .{ id_patched, sp0_patched, tpidrro_patched });
        const kend = kernel_load_pa + @max(kernel.len, @as(usize, @intCast(hdr.image_size)));
        const initrd_pa = (kend + page_size - 1) & ~(page_size - 1);
        if (initrd_pa - ram_base + initrd.len > self.mem_size) return error.InitrdTooBig;
        const ioff: usize = @intCast(initrd_pa - aux_pa_base);
        @memcpy(self.buf[ioff .. ioff + initrd.len], initrd);
        const initrd_end = initrd_pa + initrd.len;

        var dtb_buf: [8192]u8 = undefined;
        const dtb = try buildDtb(&dtb_buf, .{
            .mem_size = self.mem_size,
            .initrd_start = initrd_pa,
            .initrd_end = initrd_end,
        });
        const doff: usize = @intCast(dtb_load_pa - aux_pa_base);
        @memcpy(self.buf[doff .. doff + dtb.len], dtb);
        if (self.dtb_dump) |path| {
            writeFileRaw(path, dtb);
        }

        elog("[sys] Image: magic=ARMd text_offset=0x{x} image_size=0x{x} flags=0x{x} loaded@0x{x} entry=0x{x}\n", .{ hdr.text_offset, hdr.image_size, hdr.flags, kernel_load_pa, kernel_load_pa + hdr.text_offset });
        elog("[sys] initrd@0x{x}..0x{x} ({d} bytes) dtb@0x{x} ({d} bytes)\n", .{ initrd_pa, initrd_end, initrd.len, dtb_load_pa, dtb.len });
        if (self.verbose) {
            elog("[sys] dtb: ", .{});
            for (dtb) |b| if (b >= 32 and b < 127) elog("{c}", .{b});
            elog("\n", .{});
        }

        const stack_top = ram_base + self.mem_size - 0x10000;
        const e = &self.cpu.priv.a64.el1;
        e.el1_active = true;
        e.current_el = 1;
        e.sctlr_el1 = 0x30d0_0800; // MMU off initially
        e.ttbr0_el1 = 0;
        e.ttbr1_el1 = 0;
        e.tcr_el1 = 0;
        e.mair_el1 = 0;
        e.vbar_el1 = 0;
        e.daif = 0xf;
        e.sp_el1 = stack_top;
        e.sp_el0 = 0;
        self.sp_el1_real = stack_top;
        self.regs = .{};
        self.regs.x[0] = dtb_load_pa;
        self.regs.pc = kernel_load_pa + hdr.text_offset;
        self.regs.sp = stack_top;
        self.last_sctlr = e.sctlr_el1;
        self.last_ttbr0 = 0;
        self.last_ttbr1 = 0;
        self.last_tcr = 0;
        self.last_mair = 0;
    }

    pub fn run(self: *System) RunResult {
        // Start the 100 Hz host timer thread flag.
        var ticker = std.Thread.spawn(.{}, tickerMain, .{self}) catch null;
        defer if (ticker) |*t| t.join();

        var slices: u64 = 0;
        while (!self.stopped) {
            if ((slices & 0x3ff) == 0 or self.irq_flag != 0) {
                if (hostNowNs() - self.started_ns >= self.timeout_ns) {
                    self.stop_reason = "timeout";
                    @atomicStore(bool, &self.stopped, true, .release);
                    break;
                }
            }
            self.syncTranslationState();
            self.updateTimer();
            if (self.irq_flag != 0 or self.timerExpiredVirt()) {
                self.irq_flag = 0;
                while (self.injectPendingIrq()) {
                    // run injected handler below
                    break;
                }
            }
            self.cpu.budget = self.slice_budget;
            const ev = if (self.jit) |j| j.runSlice(self.cpu, &self.regs) else run_mod.run(self.cpu, &self.regs);
            self.syncTranslationState();
            slices += 1;
            const kind: core.Kind = @enumFromInt(ev);
            switch (kind) {
                .budget => {
                    self.updateTimer();
                    if (self.irq_flag != 0) {
                        self.irq_flag = 0;
                        _ = self.injectPendingIrq();
                    }
                },
                .interrupt => {
                    self.irq_flag = 0;
                    _ = self.injectPendingIrq();
                },
                .fault => {
                    if (!self.faultHandler(self.cpu.ev.addr, self.cpu.ev.access)) {
                        elog("[sys] STOP fault va=0x{x} access={d} pc=0x{x} insn=0x{x}\n", .{ self.cpu.ev.addr, self.cpu.ev.access, self.regs.pc, self.fetchInsn(self.regs.pc) orelse 0 });
                        self.stop_reason = "fault";
                        self.exit_code = 1;
                        @atomicStore(bool, &self.stopped, true, .release);
                    }
                },
                .illegal => {
                    if (!self.illegalHandler()) {
                        elog("[sys] STOP illegal pc=0x{x} insn=0x{x}\n", .{ self.regs.pc, self.cpu.ev.insn });
                        self.stop_reason = "illegal";
                        self.exit_code = 1;
                        @atomicStore(bool, &self.stopped, true, .release);
                    }
                },
                .syscall => {
                    if (!self.sysregSeen(0x3000_0000 | 1)) {
                        elog("[sys] SVC event at pc=0x{x} el={d}\n", .{ self.regs.pc, self.cpu.priv.a64.el1.current_el });
                    }
                    self.regs.pc +%= 4;
                },
                .breakpoint => {
                    if (!self.sysregSeen(0x3000_0000 | 2)) elog("[sys] BRK at pc=0x{x} insn=0x{x}\n", .{ self.regs.pc, self.cpu.ev.insn });
                    self.stop_reason = "breakpoint";
                    self.exit_code = 1;
                    @atomicStore(bool, &self.stopped, true, .release);
                },
                .misaligned => {
                    if (!self.sysregSeen(0x3000_0000 | 3)) elog("[sys] MISALIGNED addr=0x{x} pc=0x{x}\n", .{ self.cpu.ev.addr, self.regs.pc });
                    self.stop_reason = "misaligned";
                    self.exit_code = 1;
                    @atomicStore(bool, &self.stopped, true, .release);
                },
                .counter => {},
            }
        }
        if (self.jit) |j| j.report();
        elog("[sys] stop reason={s} pc=0x{x} icount={d} console_bytes={d} guest_aborts={d}\n", .{ self.stop_reason, self.regs.pc, self.cpu.icount, self.console_bytes, self.guest_aborts });
        return .{ .reason = self.stop_reason, .exit_code = self.exit_code };
    }
};

fn tickerMain(self: *System) void {
    while (!@atomicLoad(bool, &self.stopped, .acquire)) {
        var ts: linux.timespec = .{ .sec = 0, .nsec = 10_000_000 };
        _ = linux.syscall2(.nanosleep, @intFromPtr(&ts), 0);
        @atomicStore(u32, &self.irq_flag, 1, .release);
    }
}

fn hostNowNs() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.syscall2(.clock_gettime, 1, @intFromPtr(&ts));
    return @intCast(@as(i128, ts.sec) * 1_000_000_000 + ts.nsec);
}

fn idRegValue(crm: u32, op2: u32) u64 {
    // ID_AA64* values for an ARMv8.0-ish 4KB-page, 48-bit VA/PA CPU with
    // FP+AdvSIMD, GICv2, no SVE/MTE/PAuth/LPA2.
    if (crm == 4 and op2 == 0) return 0x0000_0000_0011_0011; // PFR0: EL0/EL1 A64, FP, AdvSIMD
    if (crm == 4 and op2 == 1) return 0; // PFR1
    if (crm == 5 and op2 == 0) return 0x6; // DFR0: DebugVer=6
    if (crm == 6 and op2 == 0) return 0; // ISAR0 (no optional crypto/atomics advertised)
    if (crm == 6 and op2 == 1) return 0; // ISAR1
    if (crm == 6 and op2 == 2) return 0; // ISAR2
    if (crm == 7 and op2 == 0) return 0x0000_0000_0010_0025; // MMFR0: PARange=5(48b), ASID=2, TGRAN16=1, TGRAN4=0
    if (crm == 7 and op2 == 1) return 1 << 20; // MMFR1: PAN supported
    if (crm == 7 and op2 == 2) return 0; // MMFR2
    if (crm == 7 and op2 == 3) return 0; // MMFR3
    if (crm == 7 and op2 == 4) return 0; // MMFR4
    return 0;
}

fn sext32(v: u64) u64 {
    const t: i32 = @bitCast(@as(u32, @truncate(v)));
    return @bitCast(@as(i64, t));
}
fn getX(r: *const Regs, n: u32) u64 {
    return if (n == 31) 0 else r.x[n];
}
fn setX(r: *Regs, n: u32, v: u64) void {
    if (n != 31) r.x[n] = v;
}
fn getRegSp(r: *const Regs, n: u32) u64 {
    return if (n == 31) r.sp else r.x[n];
}
fn setRegSp(r: *Regs, n: u32, v: u64) void {
    if (n == 31) r.sp = v else r.x[n] = v;
}

fn writeFileRaw(path: []const u8, data: []const u8) void {
    const pathz = std.heap.page_allocator.dupeZ(u8, path) catch return;
    defer std.heap.page_allocator.free(pathz);
    const AT_FDCWD: i64 = -100;
    const rc = linux.syscall4(.openat, @bitCast(AT_FDCWD), @intFromPtr(pathz.ptr), 0x241, 0o644);
    if (linux.errno(rc) != .SUCCESS) return;
    const fd: i32 = @intCast(rc);
    _ = linux.write(fd, data.ptr, data.len);
    _ = linux.close(fd);
}

fn readFileAlloc(alloc: std.mem.Allocator, path: []const u8, max: usize) ![]u8 {
    const pathz = try alloc.dupeZ(u8, path);
    defer alloc.free(pathz);
    const AT_FDCWD: i64 = -100;
    const rc = linux.syscall4(.openat, @bitCast(AT_FDCWD), @intFromPtr(pathz.ptr), 0, 0);
    if (linux.errno(rc) != .SUCCESS) return error.OpenFailed;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    const sz = linux.lseek(fd, 0, 2);
    if (linux.errno(sz) != .SUCCESS or sz <= 0 or sz > max) return error.BadFile;
    _ = linux.lseek(fd, 0, 0);
    const buf = try alloc.alloc(u8, @intCast(sz));
    var len: usize = 0;
    while (len < buf.len) {
        const n = linux.read(fd, buf.ptr + len, buf.len - len);
        if (linux.errno(n) != .SUCCESS or n == 0) break;
        len += n;
    }
    if (len != buf.len) return error.ShortRead;
    return buf;
}

fn usage() void {
    elog("usage: kwemu-sys --kernel <Image> --initrd <cpio.gz> [--mem MiB] [--timeout S] [--verbose]\n", .{});
}

pub fn main(init: std.process.Init) !u8 {
    const alloc = init.arena.allocator();
    const args = try init.minimal.args.toSlice(alloc);
    var kernel_path: ?[]const u8 = null;
    var initrd_path: ?[]const u8 = null;
    var mem_mb: u64 = 1024;
    var timeout_s: u64 = 180;
    var verbose = false;
    var no_jit = false;
    var dtb_dump: ?[]const u8 = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--kernel")) {
            i += 1;
            if (i >= args.len) { usage(); return 2; }
            kernel_path = args[i];
        } else if (std.mem.eql(u8, a, "--initrd")) {
            i += 1;
            if (i >= args.len) { usage(); return 2; }
            initrd_path = args[i];
        } else if (std.mem.eql(u8, a, "--mem")) {
            i += 1;
            if (i >= args.len) { usage(); return 2; }
            mem_mb = try std.fmt.parseInt(u64, args[i], 10);
        } else if (std.mem.eql(u8, a, "--timeout")) {
            i += 1;
            if (i >= args.len) { usage(); return 2; }
            timeout_s = try std.fmt.parseInt(u64, args[i], 10);
        } else if (std.mem.eql(u8, a, "--verbose")) {
            verbose = true;
        } else if (std.mem.eql(u8, a, "--no-jit")) {
            no_jit = true;
        } else if (std.mem.eql(u8, a, "--dump-dtb")) {
            i += 1;
            if (i >= args.len) { usage(); return 2; }
            dtb_dump = args[i];
        } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            usage();
            return 0;
        } else {
            elog("kwemu-sys: unknown argument '{s}'\n", .{a});
            usage();
            return 2;
        }
    }
    if (kernel_path == null or initrd_path == null) {
        usage();
        return 2;
    }
    const kernel = readFileAlloc(std.heap.page_allocator, kernel_path.?, 128 << 20) catch |err| {
        elog("kwemu-sys: cannot read kernel '{s}': {s}\n", .{ kernel_path.?, @errorName(err) });
        return 2;
    };
    const initrd = readFileAlloc(std.heap.page_allocator, initrd_path.?, 256 << 20) catch |err| {
        elog("kwemu-sys: cannot read initrd '{s}': {s}\n", .{ initrd_path.?, @errorName(err) });
        return 2;
    };
    const sys = System.init(mem_mb, timeout_s) catch |err| {
        elog("kwemu-sys: init failed: {s}\n", .{@errorName(err)});
        return 1;
    };
    sys.verbose = verbose;
    sys.dtb_dump = dtb_dump;
    if (sys.jit) |j| j.verbose = verbose;
    if (no_jit) if (sys.jit) |j| {
        j.threshold = std.math.maxInt(u32);
    };
    sys.loadArtifacts(kernel, initrd) catch |err| {
        elog("kwemu-sys: load failed: {s}\n", .{@errorName(err)});
        return 1;
    };
    const res = sys.run();
    return res.exit_code;
}
