// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 SaibaWaipu <SaibaWaipu@users.noreply.github.com>
// Standalone virtio-mmio block device model for the kwemu arm64 machine
// (QEMU virt layout: MMIO window at 0x0a000000 + slot*0x200, SPI IRQ 16+slot).
//
// Implements:
//   * virtio MMIO v2 (modern, Version=2) full split-virtqueue transport
//   * virtio MMIO v1 (legacy, Version=1) basic split-virtqueue transport
//     (GuestPageSize/QueueAlign/QueuePFN layout)
//   * virtio-blk requests: IN (read), OUT (write), FLUSH, GET_ID; all other
//     request types complete with UNSUPP status.
//   * synchronous request pump (handleNotify) with no background thread.
//
// Only std is imported.  Guest physical memory is accessed exclusively through
// the Mem callback interface supplied by the machine driver.

const std = @import("std");
const linux = std.os.linux;

pub const magic_value: u32 = 0x7472_6976; // "virt"
pub const vendor_id: u32 = 0x554d_4551; // "QEMU"
pub const device_id_blk: u32 = 2;
pub const sector_size: u64 = 512;
pub const max_queue_size: u32 = 256;
pub const default_num_queues: u32 = 1;

const max_num_queues: u32 = 8;
const max_chain_descs: usize = 16;
const max_transfer_chunk: usize = 64 * 1024;

// Feature bits (low word / high word).
pub const VIRTIO_BLK_F_RO: u64 = 1 << 5;
pub const VIRTIO_BLK_F_BLK_SIZE: u64 = 1 << 6;
pub const VIRTIO_BLK_F_FLUSH: u64 = 1 << 9;
pub const VIRTIO_F_VERSION_1: u64 = 1 << 32;

// Descriptor flags.
const DESC_F_NEXT: u16 = 1;
const DESC_F_WRITE: u16 = 2;
const DESC_F_INDIRECT: u16 = 4;

// MMIO register offsets.
pub const Reg = struct {
    pub const magic_value: u64 = 0x000;
    pub const version: u64 = 0x004;
    pub const device_id: u64 = 0x008;
    pub const vendor_id: u64 = 0x00c;
    pub const device_features: u64 = 0x010;
    pub const device_features_sel: u64 = 0x014;
    pub const driver_features: u64 = 0x020;
    pub const driver_features_sel: u64 = 0x024;
    pub const guest_page_size: u64 = 0x028; // v1 only
    pub const queue_sel: u64 = 0x030;
    pub const queue_num_max: u64 = 0x034;
    pub const queue_num: u64 = 0x038;
    pub const queue_align: u64 = 0x03c; // v1 only
    pub const queue_pfn: u64 = 0x040; // v1 only
    pub const queue_ready: u64 = 0x044; // v2 only
    pub const queue_notify: u64 = 0x050;
    pub const interrupt_status: u64 = 0x060;
    pub const interrupt_ack: u64 = 0x064;
    pub const status: u64 = 0x070;
    pub const queue_desc_low: u64 = 0x080;
    pub const queue_desc_high: u64 = 0x084;
    pub const queue_driver_low: u64 = 0x090;
    pub const queue_driver_high: u64 = 0x094;
    pub const queue_device_low: u64 = 0x0a0;
    pub const queue_device_high: u64 = 0x0a4;
    pub const config_generation: u64 = 0x0fc;
    pub const config: u64 = 0x100;
};

// Status bits.
pub const STATUS_ACKNOWLEDGE: u8 = 1;
pub const STATUS_DRIVER: u8 = 2;
pub const STATUS_DRIVER_OK: u8 = 4;
pub const STATUS_FEATURES_OK: u8 = 8;
pub const STATUS_FAILED: u8 = 128;

// virtio-blk request types.
pub const BLK_T_IN: u32 = 0;
pub const BLK_T_OUT: u32 = 1;
pub const BLK_T_FLUSH: u32 = 4;
pub const BLK_T_GET_ID: u32 = 8;

// virtio-blk status bytes.
pub const BLK_S_OK: u8 = 0;
pub const BLK_S_IOERR: u8 = 1;
pub const BLK_S_UNSUPP: u8 = 2;

const blk_id: [20]u8 = blk: {
    var id = [_]u8{0} ** 20;
    const name = "kwemu-virtio-blk";
    @memcpy(id[0..name.len], name);
    break :blk id;
};

/// Guest physical memory access callback contract.
/// The machine driver owns the PA -> host mapping.  readFn copies `buf.len`
/// bytes from guest PA `pa`; writeFn copies `buf.len` bytes to guest PA `pa`.
/// Both return false if any part of [pa, pa+len) is not backed/valid or on
/// overflow.  Callbacks must not panic on invalid addresses.
pub const Mem = struct {
    ctx: *anyopaque,
    readFn: *const fn (ctx: *anyopaque, pa: u64, buf: []u8) bool,
    writeFn: *const fn (ctx: *anyopaque, pa: u64, buf: []const u8) bool,

    pub fn read(self: Mem, pa: u64, buf: []u8) bool {
        if (buf.len != 0) {
            if (std.math.add(u64, pa, buf.len) catch null == null) return false;
        }
        return self.readFn(self.ctx, pa, buf);
    }

    pub fn write(self: Mem, pa: u64, buf: []const u8) bool {
        if (buf.len != 0) {
            if (std.math.add(u64, pa, buf.len) catch null == null) return false;
        }
        return self.writeFn(self.ctx, pa, buf);
    }
};

const Desc = struct {
    addr: u64,
    len: u32,
    flags: u16,
    next: u16,
};

const Seg = struct {
    addr: u64,
    len: u64,
    writable: bool,
};

const Queue = struct {
    num: u32 = 0,
    desc_addr: u64 = 0,
    avail_addr: u64 = 0,
    used_addr: u64 = 0,
    ready: bool = false,
    last_avail_idx: u16 = 0,
    legacy_pfn: u32 = 0,
};

pub const Blk = struct {
    allocator: std.mem.Allocator,
    fd: std.posix.fd_t,
    readonly: bool,
    capacity_sec: u64,
    version: u32,
    num_queues: u32,
    queues: []Queue,

    device_features_sel: u32 = 0,
    driver_features_sel: u32 = 0,
    driver_features: u64 = 0,

    queue_sel: u32 = 0,

    // Legacy v1 transport state.
    guest_page_size: u32 = 4096,
    queue_align: u32 = 4096,

    status: u8 = 0,
    interrupt_status: u32 = 0,
    irq_pending: bool = false,
    // Release-fence sink: touched before publishing used->idx so guest RAM
    // writes performed via Mem.write are ordered before the index update.
    sync_word: u32 = 0,

    /// Open a backing file for a modern (virtio MMIO v2) block device.
    /// num_queues == 0 selects the default of 1 queue.
    pub fn init(allocator: std.mem.Allocator, path: []const u8, readonly: bool, num_queues: u32) !*Blk {
        return initVersion(allocator, path, readonly, num_queues, 2);
    }

    /// Like init, but allows selecting the legacy v1 transport (version = 1)
    /// or modern v2 (version = 2).
    pub fn initVersion(
        allocator: std.mem.Allocator,
        path: []const u8,
        readonly: bool,
        num_queues_in: u32,
        version: u32,
    ) !*Blk {
        if (version != 1 and version != 2) return error.UnsupportedVersion;
        const num_queues = if (num_queues_in == 0) default_num_queues else num_queues_in;
        if (num_queues > max_num_queues) return error.InvalidNumQueues;

        const flags: std.posix.O = if (readonly)
            .{ .ACCMODE = .RDONLY, .CLOEXEC = true }
        else
            .{ .ACCMODE = .RDWR, .CLOEXEC = true };
        const fd = try std.posix.openat(std.posix.AT.FDCWD, path, flags, 0);
        errdefer _ = linux.close(fd);

        const sz_rc = linux.lseek(fd, 0, 2); // SEEK_END
        if (linux.errno(sz_rc) != .SUCCESS) return error.SeekFailed;
        _ = linux.lseek(fd, 0, 0);
        const size: u64 = @intCast(sz_rc);

        const queues = try allocator.alloc(Queue, num_queues);
        errdefer allocator.free(queues);
        for (queues) |*q| q.* = .{};

        const self = try allocator.create(Blk);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .fd = fd,
            .readonly = readonly,
            .capacity_sec = size / sector_size,
            .version = version,
            .num_queues = num_queues,
            .queues = queues,
        };
        return self;
    }

    pub fn deinit(self: *Blk) void {
        _ = linux.close(self.fd);
        self.allocator.free(self.queues);
        self.allocator.destroy(self);
    }

    pub fn capacity_sectors(self: *const Blk) u64 {
        return self.capacity_sec;
    }

    /// Level-triggered IRQ line state: asserted while InterruptStatus != 0,
    /// cleared by an InterruptACK write.  Does not itself clear status.
    pub fn takeIrq(self: *const Blk) bool {
        return self.interrupt_status != 0;
    }

    pub fn takeInterruptPending(self: *const Blk) bool {
        return self.takeIrq();
    }

    fn featureWord0(self: *const Blk) u64 {
        var f: u64 = VIRTIO_BLK_F_BLK_SIZE | VIRTIO_BLK_F_FLUSH;
        if (self.readonly) f |= VIRTIO_BLK_F_RO;
        return f;
    }

    fn deviceFeatures(self: *const Blk, sel: u32) u64 {
        if (self.version == 1) {
            return if (sel == 0) self.featureWord0() else 0;
        }
        return switch (sel) {
            0 => self.featureWord0(),
            1 => VIRTIO_F_VERSION_1 >> 32,
            else => 0,
        };
    }

    fn selectedQueue(self: *Blk) ?*Queue {
        if (self.queue_sel >= self.num_queues) return null;
        return &self.queues[self.queue_sel];
    }

    fn selectedQueueConst(self: *const Blk) ?*const Queue {
        if (self.queue_sel >= self.num_queues) return null;
        return &self.queues[self.queue_sel];
    }

    fn resetDevice(self: *Blk) void {
        self.device_features_sel = 0;
        self.driver_features_sel = 0;
        self.driver_features = 0;
        self.queue_sel = 0;
        self.guest_page_size = 4096;
        self.queue_align = 4096;
        self.status = 0;
        self.interrupt_status = 0;
        self.irq_pending = false;
        for (self.queues) |*q| q.* = .{};
    }

    fn configRead(self: *const Blk, rel: u64) u64 {
        if (rel < 8) {
            const shift: u6 = @intCast(rel * 8);
            return self.capacity_sec >> shift;
        }
        // blk_size u32 at config offset 0x14 (20).
        if (rel >= 0x14 and rel < 0x18) {
            const shift: u6 = @intCast((rel - 0x14) * 8);
            return sector_size >> shift;
        }
        return 0;
    }

    pub fn mmioRead(self: *const Blk, offset: u64) u64 {
        return switch (offset) {
            Reg.magic_value => magic_value,
            Reg.version => self.version,
            Reg.device_id => device_id_blk,
            Reg.vendor_id => vendor_id,
            Reg.device_features => self.deviceFeatures(self.device_features_sel),
            Reg.guest_page_size => if (self.version == 1) self.guest_page_size else 0,
            Reg.queue_sel => self.queue_sel,
            Reg.queue_num_max => if (self.selectedQueueConst() != null) max_queue_size else 0,
            Reg.queue_num => if (self.selectedQueueConst()) |q| q.num else 0,
            Reg.queue_align => if (self.version == 1) self.queue_align else 0,
            Reg.queue_pfn => blk: {
                if (self.version != 1) break :blk 0;
                const q = self.selectedQueueConst() orelse break :blk 0;
                break :blk if (q.ready) q.legacy_pfn else 0;
            },
            Reg.queue_ready => blk: {
                if (self.version != 2) break :blk 0;
                const q = self.selectedQueueConst() orelse break :blk 0;
                break :blk @intFromBool(q.ready);
            },
            Reg.interrupt_status => self.interrupt_status,
            Reg.status => self.status,
            Reg.config_generation => 0,
            else => if (offset >= Reg.config) self.configRead(offset - Reg.config) else 0,
        };
    }

    pub fn mmioWrite(self: *Blk, offset: u64, value: u64, mem: Mem) void {
        switch (offset) {
            Reg.device_features_sel => self.device_features_sel = @truncate(value),
            Reg.driver_features_sel => self.driver_features_sel = @truncate(value),
            Reg.driver_features => {
                const sel: u32 = @truncate(self.driver_features_sel);
                if (sel == 0) {
                    const allowed = self.deviceFeatures(0) & 0xffff_ffff;
                    self.driver_features = (self.driver_features & 0xffff_ffff_0000_0000) |
                        (value & allowed & 0xffff_ffff);
                } else if (sel == 1) {
                    const allowed = self.deviceFeatures(1) & 0xffff_ffff;
                    self.driver_features = (self.driver_features & 0x0000_0000_ffff_ffff) |
                        ((value & allowed & 0xffff_ffff) << 32);
                }
            },
            Reg.guest_page_size => if (self.version == 1) {
                self.guest_page_size = @truncate(value);
            },
            Reg.queue_sel => {
                self.queue_sel = if (value > 0xffff_ffff) 0xffff_ffff else @intCast(value);
            },
            Reg.queue_num => {
                const q = self.selectedQueue() orelse return;
                if (q.ready) return;
                if (value == 0 or value > max_queue_size) return;
                const n: u32 = @intCast(value);
                if ((n & (n - 1)) != 0) return;
                q.num = n;
            },
            Reg.queue_align => if (self.version == 1) {
                self.queue_align = @truncate(value);
            },
            Reg.queue_pfn => {
                if (self.version != 1) return;
                const q = self.selectedQueue() orelse return;
                if (value > 0xffff_ffff) return;
                const pfn: u32 = @intCast(value);
                if (pfn == 0) {
                    q.ready = false;
                    q.legacy_pfn = 0;
                    q.last_avail_idx = 0;
                    return;
                }
                if (!isValidQueueSize(q.num)) return;
                const page_size = self.guest_page_size;
                const align_val = self.queue_align;
                if (!isPow2(page_size) or !isPow2(align_val)) return;
                const desc_addr = std.math.mul(u64, pfn, page_size) catch return;
                const desc_end = std.math.add(u64, desc_addr, @as(u64, q.num) * 16) catch return;
                const avail_addr = alignUp(desc_end, align_val) orelse return;
                const avail_end = std.math.add(u64, avail_addr, 6 + @as(u64, q.num) * 2) catch return;
                const used_addr = alignUp(avail_end, align_val) orelse return;
                q.desc_addr = desc_addr;
                q.avail_addr = avail_addr;
                q.used_addr = used_addr;
                q.legacy_pfn = pfn;
                q.ready = true;
                q.last_avail_idx = 0;
            },
            Reg.queue_ready => {
                if (self.version != 2) return;
                const q = self.selectedQueue() orelse return;
                if ((value & 1) == 0) {
                    q.ready = false;
                    q.last_avail_idx = 0;
                    return;
                }
                if (q.ready) return;
                if (!isValidQueueSize(q.num)) return;
                if ((q.desc_addr & 15) != 0 or (q.avail_addr & 1) != 0 or (q.used_addr & 3) != 0) return;
                if (q.desc_addr == 0 or q.avail_addr == 0 or q.used_addr == 0) return;
                q.ready = true;
                q.last_avail_idx = 0;
            },
            Reg.queue_notify => {
                if (value >= self.num_queues) return;
                handleNotify(self, mem, @intCast(value));
            },
            Reg.interrupt_ack => {
                const ack: u32 = @truncate(value);
                self.interrupt_status &= ~ack;
                self.irq_pending = self.interrupt_status != 0;
            },
            Reg.status => {
                const v: u8 = @truncate(value);
                if (v == 0) {
                    self.resetDevice();
                    return;
                }
                self.status = v;
            },
            Reg.queue_desc_low => self.writeAddrLow(.desc, value),
            Reg.queue_desc_high => self.writeAddrHigh(.desc, value),
            Reg.queue_driver_low => self.writeAddrLow(.avail, value),
            Reg.queue_driver_high => self.writeAddrHigh(.avail, value),
            Reg.queue_device_low => self.writeAddrLow(.used, value),
            Reg.queue_device_high => self.writeAddrHigh(.used, value),
            else => {},
        }
    }

    const AddrKind = enum { desc, avail, used };

    fn writeAddrLow(self: *Blk, kind: AddrKind, value: u64) void {
        if (self.version != 2) return;
        const q = self.selectedQueue() orelse return;
        if (q.ready) return;
        const cur = switch (kind) {
            .desc => q.desc_addr,
            .avail => q.avail_addr,
            .used => q.used_addr,
        };
        const next = (cur & 0xffff_ffff_0000_0000) | (value & 0xffff_ffff);
        switch (kind) {
            .desc => q.desc_addr = next,
            .avail => q.avail_addr = next,
            .used => q.used_addr = next,
        }
    }

    fn writeAddrHigh(self: *Blk, kind: AddrKind, value: u64) void {
        if (self.version != 2) return;
        const q = self.selectedQueue() orelse return;
        if (q.ready) return;
        const cur = switch (kind) {
            .desc => q.desc_addr,
            .avail => q.avail_addr,
            .used => q.used_addr,
        };
        const next = (cur & 0x0000_0000_ffff_ffff) | ((value & 0xffff_ffff) << 32);
        switch (kind) {
            .desc => q.desc_addr = next,
            .avail => q.avail_addr = next,
            .used => q.used_addr = next,
        }
    }

    /// Device-model entry point for a QueueNotify write.  Drains all currently
    /// available descriptors on the selected queue synchronously.  Safe to call
    /// from the machine driver's MMIO-write path (single-threaded guest).
    pub fn handleNotify(self: *Blk, mem: Mem, queue_idx: u16) void {
        if (queue_idx >= self.num_queues) return;
        const q = &self.queues[queue_idx];
        if (!q.ready or q.num == 0) return;

        var idx_buf: [2]u8 = undefined;
        const avail_idx_pa = std.math.add(u64, q.avail_addr, 2) catch return;
        if (!mem.read(avail_idx_pa, &idx_buf)) return;
        const avail_idx = std.mem.readInt(u16, &idx_buf, .little);

        var did_work = false;
        while (q.last_avail_idx != avail_idx) {
            const slot: u64 = @as(u64, q.last_avail_idx) % q.num;
            const head_off = std.math.add(u64, 4, slot * 2) catch break;
            const head_pa = std.math.add(u64, q.avail_addr, head_off) catch break;
            var head_buf: [2]u8 = undefined;
            if (!mem.read(head_pa, &head_buf)) break;
            const head = std.mem.readInt(u16, &head_buf, .little);
            q.last_avail_idx +%= 1;

            const used_len = self.processChain(mem, q, head);
            self.pushUsed(mem, q, head, used_len);
            did_work = true;
        }
        if (did_work) {
            self.interrupt_status |= 1;
            self.irq_pending = true;
        }
    }

    fn readDesc(self: *const Blk, mem: Mem, q: *const Queue, idx: u16) ?Desc {
        _ = self;
        if (idx >= q.num) return null;
        const off = std.math.mul(u64, idx, 16) catch return null;
        const base = std.math.add(u64, q.desc_addr, off) catch return null;
        var b: [16]u8 = undefined;
        if (!mem.read(base, &b)) return null;
        return .{
            .addr = std.mem.readInt(u64, b[0..8], .little),
            .len = std.mem.readInt(u32, b[8..12], .little),
            .flags = std.mem.readInt(u16, b[12..14], .little),
            .next = std.mem.readInt(u16, b[14..16], .little),
        };
    }

    fn pushUsed(self: *Blk, mem: Mem, q: *Queue, head: u16, len: u32) void {
        if (q.num == 0) return;
        const idx_pa = std.math.add(u64, q.used_addr, 2) catch return;
        var ib: [2]u8 = undefined;
        if (!mem.read(idx_pa, &ib)) return;
        const uidx = std.mem.readInt(u16, &ib, .little);
        const slot: u64 = @as(u64, uidx) % q.num;
        const entry_off = std.math.add(u64, 4, slot * 8) catch return;
        const entry_pa = std.math.add(u64, q.used_addr, entry_off) catch return;
        var eb: [8]u8 = undefined;
        std.mem.writeInt(u32, eb[0..4], head, .little);
        std.mem.writeInt(u32, eb[4..8], len, .little);
        _ = mem.write(entry_pa, &eb);
        @atomicStore(u32, &self.sync_word, 1, .release);
        const new_idx = uidx +% 1;
        var nb: [2]u8 = undefined;
        std.mem.writeInt(u16, &nb, new_idx, .little);
        _ = mem.write(idx_pa, &nb);
    }

    fn writeStatus(self: *const Blk, mem: Mem, status_addr: ?u64, status: u8) bool {
        _ = self;
        const pa = status_addr orelse return false;
        const b = [_]u8{status};
        return mem.write(pa, &b);
    }

    fn processChain(self: *Blk, mem: Mem, q: *const Queue, head: u16) u32 {
        var chain: [max_chain_descs]Desc = undefined;
        var nchain: usize = 0;
        var total_descs: usize = 0;
        var cur: u16 = head;
        var steps: u32 = 0;
        var malformed = false;
        var indirect = false;
        var have_last = false;
        var last_desc: Desc = undefined;

        while (true) {
            if (steps >= q.num) {
                malformed = true;
                break;
            }
            steps += 1;
            if (cur >= q.num) {
                malformed = true;
                break;
            }
            const desc = self.readDesc(mem, q, cur) orelse {
                malformed = true;
                break;
            };
            if ((desc.flags & DESC_F_INDIRECT) != 0) indirect = true;
            if (nchain < max_chain_descs) {
                chain[nchain] = desc;
                nchain += 1;
            } else {
                malformed = true;
            }
            total_descs += 1;
            last_desc = desc;
            have_last = true;
            if ((desc.flags & DESC_F_NEXT) == 0) break;
            cur = desc.next;
        }

        var st_addr: ?u64 = null;
        if (have_last and last_desc.len >= 1) {
            st_addr = std.math.add(u64, last_desc.addr, last_desc.len - 1) catch null;
        }

        if (malformed or indirect or total_descs == 0 or nchain != total_descs) {
            const st: u8 = if (indirect) BLK_S_UNSUPP else BLK_S_IOERR;
            const written = self.writeStatus(mem, st_addr, st);
            return if (written) 1 else 0;
        }

        // Validate header/status extents.
        const first = chain[0];
        if (first.len < 16 or (nchain == 1 and first.len < 17)) {
            const written = self.writeStatus(mem, st_addr, BLK_S_IOERR);
            return if (written) 1 else 0;
        }

        var hdr: [16]u8 = undefined;
        if (!mem.read(first.addr, &hdr)) {
            const written = self.writeStatus(mem, st_addr, BLK_S_IOERR);
            return if (written) 1 else 0;
        }
        const req_type = std.mem.readInt(u32, hdr[0..4], .little);
        const sector = std.mem.readInt(u64, hdr[8..16], .little);

        var segs: [max_chain_descs]Seg = undefined;
        var nsegs: usize = 0;
        var data_len: u64 = 0;
        var segs_ok = true;
        for (chain[0..nchain], 0..) |d, i| {
            const is_first = (i == 0);
            const is_last = (i + 1 == nchain);
            const start: u64 = if (is_first) 16 else 0;
            var end: u64 = d.len;
            if (is_last) end -= 1; // status byte; len >= 1 checked above
            if (end < start) {
                segs_ok = false;
                break;
            }
            if (end > start) {
                const seg_len = end - start;
                const seg_addr = std.math.add(u64, d.addr, start) catch {
                    segs_ok = false;
                    break;
                };
                if (nsegs >= segs.len) {
                    segs_ok = false;
                    break;
                }
                segs[nsegs] = .{
                    .addr = seg_addr,
                    .len = seg_len,
                    .writable = (d.flags & DESC_F_WRITE) != 0,
                };
                nsegs += 1;
                data_len = std.math.add(u64, data_len, seg_len) catch {
                    segs_ok = false;
                    break;
                };
            }
        }
        if (!segs_ok) {
            const written = self.writeStatus(mem, st_addr, BLK_S_IOERR);
            return if (written) 1 else 0;
        }

        var status: u8 = BLK_S_OK;
        var data_written: u64 = 0;

        switch (req_type) {
            BLK_T_IN => {
                var ok = true;
                for (segs[0..nsegs]) |seg| {
                    if (!seg.writable) {
                        ok = false;
                        break;
                    }
                }
                const byte_off = std.math.mul(u64, sector, sector_size) catch blk: {
                    ok = false;
                    break :blk 0;
                };
                const capacity_bytes = self.capacity_sec * sector_size;
                if (ok) {
                    if (byte_off > capacity_bytes or data_len > capacity_bytes - byte_off) {
                        ok = false;
                    }
                }
                if (ok and data_len > 0) {
                    const chunk_len: usize = @intCast(@min(data_len, max_transfer_chunk));
                    const buf = self.allocator.alloc(u8, chunk_len) catch blk: {
                        ok = false;
                        break :blk null;
                    };
                    if (buf) |b| {
                        defer self.allocator.free(b);
                        var cur_off = byte_off;
                        var written: u64 = 0;
                        outer_in: for (segs[0..nsegs]) |seg| {
                            var seg_off: u64 = 0;
                            while (seg_off < seg.len) {
                                const n: usize = @intCast(@min(@as(u64, b.len), seg.len - seg_off));
                                if (!self.preadAll(b[0..n], cur_off)) {
                                    ok = false;
                                    break :outer_in;
                                }
                                const pa = std.math.add(u64, seg.addr, seg_off) catch {
                                    ok = false;
                                    break :outer_in;
                                };
                                if (!mem.write(pa, b[0..n])) {
                                    ok = false;
                                    break :outer_in;
                                }
                                seg_off += n;
                                cur_off += n;
                                written += n;
                            }
                        }
                        data_written = written;
                    }
                }
                if (!ok) status = BLK_S_IOERR;
            },
            BLK_T_OUT => {
                var ok = !self.readonly;
                const byte_off = std.math.mul(u64, sector, sector_size) catch blk: {
                    ok = false;
                    break :blk 0;
                };
                const capacity_bytes = self.capacity_sec * sector_size;
                if (ok) {
                    if (byte_off > capacity_bytes or data_len > capacity_bytes - byte_off) {
                        ok = false;
                    }
                }
                if (ok and data_len > 0) {
                    const chunk_len: usize = @intCast(@min(data_len, max_transfer_chunk));
                    const buf = self.allocator.alloc(u8, chunk_len) catch blk: {
                        ok = false;
                        break :blk null;
                    };
                    if (buf) |b| {
                        defer self.allocator.free(b);
                        var cur_off = byte_off;
                        outer_out: for (segs[0..nsegs]) |seg| {
                            var seg_off: u64 = 0;
                            while (seg_off < seg.len) {
                                const n: usize = @intCast(@min(@as(u64, b.len), seg.len - seg_off));
                                const pa = std.math.add(u64, seg.addr, seg_off) catch {
                                    ok = false;
                                    break :outer_out;
                                };
                                if (!mem.read(pa, b[0..n])) {
                                    ok = false;
                                    break :outer_out;
                                }
                                if (!self.pwriteAll(b[0..n], cur_off)) {
                                    ok = false;
                                    break :outer_out;
                                }
                                seg_off += n;
                                cur_off += n;
                            }
                        }
                    }
                }
                if (!ok) status = BLK_S_IOERR;
            },
            BLK_T_FLUSH => {
                const rc = linux.fdatasync(self.fd);
                if (linux.errno(rc) != .SUCCESS) status = BLK_S_IOERR;
            },
            BLK_T_GET_ID => {
                var ok = true;
                for (segs[0..nsegs]) |seg| {
                    if (!seg.writable) {
                        ok = false;
                        break;
                    }
                }
                if (ok) {
                    var id_off: u64 = 0;
                    var written: u64 = 0;
                    outer_id: for (segs[0..nsegs]) |seg| {
                        var seg_off: u64 = 0;
                        while (seg_off < seg.len) {
                            const n: u64 = @min(seg.len - seg_off, @as(u64, blk_id.len) - id_off);
                            if (n == 0) break :outer_id;
                            const pa = std.math.add(u64, seg.addr, seg_off) catch {
                                ok = false;
                                break :outer_id;
                            };
                            if (!mem.write(pa, blk_id[@intCast(id_off)..][0..@intCast(n)])) {
                                ok = false;
                                break :outer_id;
                            }
                            seg_off += n;
                            id_off += n;
                            written += n;
                        }
                    }
                    data_written = written;
                }
                if (!ok) status = BLK_S_IOERR;
            },
            else => status = BLK_S_UNSUPP,
        }

        const status_written = self.writeStatus(mem, st_addr, status);
        const total = data_written + @as(u64, @intFromBool(status_written));
        const capped = @min(total, std.math.maxInt(u32));
        return @intCast(capped);
    }

    fn preadAll(self: *const Blk, buf: []u8, offset: u64) bool {
        if (buf.len == 0) return true;
        var done: usize = 0;
        while (done < buf.len) {
            const off = std.math.cast(u64, offset) orelse return false;
            const cur = std.math.add(u64, off, done) catch return false;
            const off_i64 = std.math.cast(i64, cur) orelse return false;
            const rc = linux.syscall4(
                .pread64,
                @as(u64, @bitCast(@as(i64, self.fd))),
                @intFromPtr(buf.ptr + done),
                @as(u64, buf.len - done),
                @bitCast(@as(i64, off_i64)),
            );
            const e = linux.errno(rc);
            if (e == .INTR) continue;
            if (e != .SUCCESS) return false;
            if (rc == 0) return false;
            done += @intCast(rc);
        }
        return true;
    }

    fn pwriteAll(self: *const Blk, buf: []const u8, offset: u64) bool {
        if (buf.len == 0) return true;
        var done: usize = 0;
        while (done < buf.len) {
            const cur = std.math.add(u64, offset, done) catch return false;
            const off_i64 = std.math.cast(i64, cur) orelse return false;
            const rc = linux.syscall4(
                .pwrite64,
                @as(u64, @bitCast(@as(i64, self.fd))),
                @intFromPtr(buf.ptr + done),
                @as(u64, buf.len - done),
                @bitCast(@as(i64, off_i64)),
            );
            const e = linux.errno(rc);
            if (e == .INTR) continue;
            if (e != .SUCCESS) return false;
            if (rc == 0) return false;
            done += @intCast(rc);
        }
        return true;
    }
};

fn isPow2(v: u32) bool {
    return v != 0 and (v & (v - 1)) == 0;
}

fn isValidQueueSize(n: u32) bool {
    return n >= 1 and n <= max_queue_size and isPow2(n);
}

fn alignUp(v: u64, alignment: u64) ?u64 {
    if (alignment == 0) return null;
    const rem = v % alignment;
    if (rem == 0) return v;
    return std.math.add(u64, v, alignment - rem) catch null;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const GuestMem = struct {
    bytes: []u8,

    fn mem(self: *GuestMem) Mem {
        return .{ .ctx = @ptrCast(self), .readFn = memRead, .writeFn = memWrite };
    }
};

fn memRead(ctx: *anyopaque, pa: u64, buf: []u8) bool {
    const g: *GuestMem = @ptrCast(@alignCast(ctx));
    if (pa > g.bytes.len) return false;
    const off: usize = @intCast(pa);
    if (buf.len > g.bytes.len - off) return false;
    @memcpy(buf, g.bytes[off .. off + buf.len]);
    return true;
}

fn memWrite(ctx: *anyopaque, pa: u64, buf: []const u8) bool {
    const g: *GuestMem = @ptrCast(@alignCast(ctx));
    if (pa > g.bytes.len) return false;
    const off: usize = @intCast(pa);
    if (buf.len > g.bytes.len - off) return false;
    @memcpy(g.bytes[off .. off + buf.len], buf);
    return true;
}

const test_qnum: u32 = 16;
const desc_pa: u64 = 0x1000;
const avail_pa: u64 = 0x2000;
const used_pa: u64 = 0x3000;
const hdr_pa: u64 = 0x4000;
const status_pa: u64 = 0x4100;
const data_pa: u64 = 0x5000;

fn makeBacking(tmp: *std.testing.TmpDir, alloc: std.mem.Allocator, data: []const u8) ![]u8 {
    const f = try tmp.dir.createFile(std.testing.io, "disk.img", .{ .read = true, .truncate = true });
    defer f.close(std.testing.io);
    try f.writePositionalAll(std.testing.io, data, 0);
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(std.testing.io, &path_buf);
    return try std.fmt.allocPrint(alloc, "{s}/disk.img", .{path_buf[0..n]});
}

fn readBackingFile(tmp: *std.testing.TmpDir, offset: u64, buf: []u8) !void {
    const f = try tmp.dir.openFile(std.testing.io, "disk.img", .{});
    defer f.close(std.testing.io);
    const n = try f.readPositionalAll(std.testing.io, buf, offset);
    try std.testing.expectEqual(buf.len, n);
}

fn putHeader(g: *GuestMem, pa: u64, req_type: u32, sector: u64) void {
    var b = [_]u8{0} ** 16;
    std.mem.writeInt(u32, b[0..4], req_type, .little);
    std.mem.writeInt(u64, b[8..16], sector, .little);
    @memcpy(g.bytes[@intCast(pa)..][0..16], &b);
}

fn putDesc(g: *GuestMem, idx: u16, addr: u64, len: u32, flags: u16, next: u16) void {
    var b: [16]u8 = undefined;
    std.mem.writeInt(u64, b[0..8], addr, .little);
    std.mem.writeInt(u32, b[8..12], len, .little);
    std.mem.writeInt(u16, b[12..14], flags, .little);
    std.mem.writeInt(u16, b[14..16], next, .little);
    const off: usize = @intCast(desc_pa + @as(u64, idx) * 16);
    @memcpy(g.bytes[off..][0..16], &b);
}

fn getU16(g: *GuestMem, pa: u64) u16 {
    var b: [2]u8 = undefined;
    const off: usize = @intCast(pa);
    @memcpy(&b, g.bytes[off..][0..2]);
    return std.mem.readInt(u16, &b, .little);
}

fn putU16(g: *GuestMem, pa: u64, v: u16) void {
    var b: [2]u8 = undefined;
    std.mem.writeInt(u16, &b, v, .little);
    const off: usize = @intCast(pa);
    @memcpy(g.bytes[off..][0..2], &b);
}

fn getU32(g: *GuestMem, pa: u64) u32 {
    var b: [4]u8 = undefined;
    const off: usize = @intCast(pa);
    @memcpy(&b, g.bytes[off..][0..4]);
    return std.mem.readInt(u32, &b, .little);
}

fn pushAvail(g: *GuestMem, head: u16) void {
    const idx = getU16(g, avail_pa + 2);
    const slot = idx % test_qnum;
    putU16(g, avail_pa + 4 + @as(u64, slot) * 2, head);
    putU16(g, avail_pa + 2, idx +% 1);
}

fn setupModern(blk: *Blk, g: *GuestMem) !void {
    const mem = g.mem();
    try std.testing.expectEqual(@as(u64, magic_value), blk.mmioRead(Reg.magic_value));
    try std.testing.expectEqual(@as(u64, 2), blk.mmioRead(Reg.version));
    try std.testing.expectEqual(@as(u64, device_id_blk), blk.mmioRead(Reg.device_id));
    try std.testing.expectEqual(@as(u64, vendor_id), blk.mmioRead(Reg.vendor_id));

    blk.mmioWrite(Reg.status, 0, mem);
    blk.mmioWrite(Reg.status, STATUS_ACKNOWLEDGE, mem);
    blk.mmioWrite(Reg.status, STATUS_ACKNOWLEDGE | STATUS_DRIVER, mem);

    blk.mmioWrite(Reg.device_features_sel, 0, mem);
    const f0 = blk.mmioRead(Reg.device_features);
    blk.mmioWrite(Reg.device_features_sel, 1, mem);
    const f1 = blk.mmioRead(Reg.device_features);
    try std.testing.expectEqual(@as(u64, 0), f0 & VIRTIO_F_VERSION_1);
    try std.testing.expectEqual(@as(u64, 1), f1);

    blk.mmioWrite(Reg.driver_features_sel, 0, mem);
    blk.mmioWrite(Reg.driver_features, f0, mem);
    blk.mmioWrite(Reg.driver_features_sel, 1, mem);
    blk.mmioWrite(Reg.driver_features, f1, mem);

    blk.mmioWrite(Reg.status, STATUS_ACKNOWLEDGE | STATUS_DRIVER | STATUS_FEATURES_OK, mem);
    try std.testing.expect((blk.mmioRead(Reg.status) & STATUS_FEATURES_OK) != 0);
    blk.mmioWrite(Reg.status, STATUS_ACKNOWLEDGE | STATUS_DRIVER | STATUS_FEATURES_OK | STATUS_DRIVER_OK, mem);
    try std.testing.expectEqual(@as(u64, 15), blk.mmioRead(Reg.status));

    blk.mmioWrite(Reg.queue_sel, 0, mem);
    try std.testing.expectEqual(@as(u64, max_queue_size), blk.mmioRead(Reg.queue_num_max));
    blk.mmioWrite(Reg.queue_num, test_qnum, mem);
    blk.mmioWrite(Reg.queue_desc_low, desc_pa, mem);
    blk.mmioWrite(Reg.queue_desc_high, desc_pa >> 32, mem);
    blk.mmioWrite(Reg.queue_driver_low, avail_pa, mem);
    blk.mmioWrite(Reg.queue_driver_high, avail_pa >> 32, mem);
    blk.mmioWrite(Reg.queue_device_low, used_pa, mem);
    blk.mmioWrite(Reg.queue_device_high, used_pa >> 32, mem);
    blk.mmioWrite(Reg.queue_ready, 1, mem);
    try std.testing.expectEqual(@as(u64, 1), blk.mmioRead(Reg.queue_ready));
}

fn setupLegacy(blk: *Blk, g: *GuestMem) !void {
    const mem = g.mem();
    try std.testing.expectEqual(@as(u64, 1), blk.mmioRead(Reg.version));
    blk.mmioWrite(Reg.status, 0, mem);
    blk.mmioWrite(Reg.status, STATUS_ACKNOWLEDGE, mem);
    blk.mmioWrite(Reg.status, STATUS_ACKNOWLEDGE | STATUS_DRIVER, mem);
    blk.mmioWrite(Reg.device_features_sel, 0, mem);
    const f0 = blk.mmioRead(Reg.device_features);
    blk.mmioWrite(Reg.driver_features_sel, 0, mem);
    blk.mmioWrite(Reg.driver_features, f0, mem);
    blk.mmioWrite(Reg.status, STATUS_ACKNOWLEDGE | STATUS_DRIVER | STATUS_DRIVER_OK, mem);
    try std.testing.expectEqual(@as(u64, 7), blk.mmioRead(Reg.status));

    blk.mmioWrite(Reg.guest_page_size, 4096, mem);
    blk.mmioWrite(Reg.queue_sel, 0, mem);
    try std.testing.expectEqual(@as(u64, max_queue_size), blk.mmioRead(Reg.queue_num_max));
    blk.mmioWrite(Reg.queue_num, test_qnum, mem);
    blk.mmioWrite(Reg.queue_align, 4096, mem);
    blk.mmioWrite(Reg.queue_pfn, desc_pa / 4096, mem);
    try std.testing.expectEqual(@as(u64, desc_pa / 4096), blk.mmioRead(Reg.queue_pfn));
}

test "virtio-blk: feature negotiation, status handshake, queue setup" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const backing = [_]u8{0x11} ** (512 * 3);
    const path = try makeBacking(&tmp, alloc, &backing);
    defer alloc.free(path);

    var guest_buf = [_]u8{0} ** 65536;
    var g = GuestMem{ .bytes = &guest_buf };

    const blk = try Blk.init(alloc, path, false, 1);
    defer blk.deinit();

    try setupModern(blk, &g);
    try std.testing.expectEqual(@as(u64, 15), blk.mmioRead(Reg.status));
    try std.testing.expectEqual(@as(u64, test_qnum), blk.mmioRead(Reg.queue_num));
    try std.testing.expect(!blk.takeIrq());
}

test "virtio-blk: read request via QueueNotify" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var backing: [512 * 3]u8 = undefined;
    for (&backing, 0..) |*b, i| b.* = @intCast(i % 251);
    const path = try makeBacking(&tmp, alloc, &backing);
    defer alloc.free(path);

    var guest_buf = [_]u8{0} ** 65536;
    var g = GuestMem{ .bytes = &guest_buf };
    const mem = g.mem();

    const blk = try Blk.init(alloc, path, false, 1);
    defer blk.deinit();
    try setupModern(blk, &g);

    putHeader(&g, hdr_pa, BLK_T_IN, 1);
    putDesc(&g, 0, hdr_pa, 16, DESC_F_NEXT, 1);
    putDesc(&g, 1, data_pa, 512, DESC_F_NEXT | DESC_F_WRITE, 2);
    putDesc(&g, 2, status_pa, 1, DESC_F_WRITE, 0);
    pushAvail(&g, 0);

    blk.mmioWrite(Reg.queue_notify, 0, mem);

    const data_off: usize = @intCast(data_pa);
    try std.testing.expectEqualSlices(u8, backing[512..1024], guest_buf[data_off .. data_off + 512]);
    try std.testing.expectEqual(@as(u8, BLK_S_OK), guest_buf[@intCast(status_pa)]);
    try std.testing.expectEqual(@as(u16, 1), getU16(&g, used_pa + 2));
    try std.testing.expectEqual(@as(u32, 0), getU32(&g, used_pa + 4));
    try std.testing.expectEqual(@as(u32, 513), getU32(&g, used_pa + 8));

    try std.testing.expect(blk.takeIrq());
    try std.testing.expect(blk.irq_pending);
    try std.testing.expectEqual(@as(u64, 1), blk.mmioRead(Reg.interrupt_status));
    blk.mmioWrite(Reg.interrupt_ack, 1, mem);
    try std.testing.expect(!blk.takeIrq());
    try std.testing.expect(!blk.irq_pending);
    try std.testing.expectEqual(@as(u64, 0), blk.mmioRead(Reg.interrupt_status));
}

test "virtio-blk: write request updates backing file" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const backing = [_]u8{0} ** (512 * 2);
    const path = try makeBacking(&tmp, alloc, &backing);
    defer alloc.free(path);

    var guest_buf = [_]u8{0} ** 65536;
    var g = GuestMem{ .bytes = &guest_buf };
    const mem = g.mem();
    const data_off: usize = @intCast(data_pa);
    for (guest_buf[data_off .. data_off + 512], 0..) |*b, i| b.* = @intCast((i * 7) & 0xff);

    const blk = try Blk.init(alloc, path, false, 1);
    defer blk.deinit();
    try setupModern(blk, &g);

    putHeader(&g, hdr_pa, BLK_T_OUT, 1);
    putDesc(&g, 0, hdr_pa, 16, DESC_F_NEXT, 1);
    putDesc(&g, 1, data_pa, 512, DESC_F_NEXT, 2);
    putDesc(&g, 2, status_pa, 1, DESC_F_WRITE, 0);
    pushAvail(&g, 0);

    blk.mmioWrite(Reg.queue_notify, 0, mem);

    try std.testing.expectEqual(@as(u8, BLK_S_OK), guest_buf[@intCast(status_pa)]);
    try std.testing.expectEqual(@as(u16, 1), getU16(&g, used_pa + 2));
    try std.testing.expectEqual(@as(u32, 1), getU32(&g, used_pa + 8));

    var verify: [512]u8 = undefined;
    try readBackingFile(&tmp, 512, &verify);
    try std.testing.expectEqualSlices(u8, guest_buf[data_off .. data_off + 512], &verify);
}

test "virtio-blk: invalid guest PA still returns chain with IOERR status" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const backing = [_]u8{0x5a} ** 512;
    const path = try makeBacking(&tmp, alloc, &backing);
    defer alloc.free(path);

    var guest_buf = [_]u8{0} ** 65536;
    var g = GuestMem{ .bytes = &guest_buf };
    const mem = g.mem();

    const blk = try Blk.init(alloc, path, false, 1);
    defer blk.deinit();
    try setupModern(blk, &g);

    putHeader(&g, hdr_pa, BLK_T_IN, 0);
    putDesc(&g, 0, hdr_pa, 16, DESC_F_NEXT, 1);
    putDesc(&g, 1, 0x100000, 512, DESC_F_NEXT | DESC_F_WRITE, 2); // beyond guest RAM
    putDesc(&g, 2, status_pa, 1, DESC_F_WRITE, 0);
    pushAvail(&g, 0);

    blk.mmioWrite(Reg.queue_notify, 0, mem);

    try std.testing.expectEqual(@as(u8, BLK_S_IOERR), guest_buf[@intCast(status_pa)]);
    try std.testing.expectEqual(@as(u16, 1), getU16(&g, used_pa + 2));
    try std.testing.expectEqual(@as(u32, 0), getU32(&g, used_pa + 4));
    try std.testing.expectEqual(@as(u32, 1), getU32(&g, used_pa + 8));
    try std.testing.expect(blk.takeIrq());
}

test "virtio-blk: capacity config and blk_size" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const backing = [_]u8{0} ** (512 * 5 + 100);
    const path = try makeBacking(&tmp, alloc, &backing);
    defer alloc.free(path);

    const blk = try Blk.init(alloc, path, false, 1);
    defer blk.deinit();

    try std.testing.expectEqual(@as(u64, 5), blk.capacity_sectors());
    try std.testing.expectEqual(@as(u64, 5), blk.mmioRead(Reg.config));
    try std.testing.expectEqual(@as(u64, 0), blk.mmioRead(Reg.config + 4));
    try std.testing.expectEqual(@as(u64, 512), blk.mmioRead(Reg.config + 0x14));
    try std.testing.expectEqual(@as(u64, 0), blk.mmioRead(Reg.config_generation));
}

test "virtio-blk: queue size and selection validation" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const backing = [_]u8{0} ** 512;
    const path = try makeBacking(&tmp, alloc, &backing);
    defer alloc.free(path);

    var guest_buf = [_]u8{0} ** 65536;
    var g = GuestMem{ .bytes = &guest_buf };
    const mem = g.mem();

    const blk = try Blk.init(alloc, path, false, 1);
    defer blk.deinit();

    blk.mmioWrite(Reg.status, 1, mem);
    blk.mmioWrite(Reg.status, 3, mem);

    blk.mmioWrite(Reg.queue_sel, 0, mem);
    try std.testing.expectEqual(@as(u64, max_queue_size), blk.mmioRead(Reg.queue_num_max));
    try std.testing.expectEqual(@as(u64, 0), blk.mmioRead(Reg.queue_num));

    // Non-power-of-two and oversized queues are rejected.
    blk.mmioWrite(Reg.queue_num, 3, mem);
    try std.testing.expectEqual(@as(u64, 0), blk.mmioRead(Reg.queue_num));
    blk.mmioWrite(Reg.queue_num, 512, mem);
    try std.testing.expectEqual(@as(u64, 0), blk.mmioRead(Reg.queue_num));
    blk.mmioWrite(Reg.queue_num, 0, mem);
    try std.testing.expectEqual(@as(u64, 0), blk.mmioRead(Reg.queue_num));

    blk.mmioWrite(Reg.queue_num, 256, mem);
    try std.testing.expectEqual(@as(u64, 256), blk.mmioRead(Reg.queue_num));
    blk.mmioWrite(Reg.queue_num, test_qnum, mem);
    try std.testing.expectEqual(@as(u64, test_qnum), blk.mmioRead(Reg.queue_num));

    // Queue cannot become ready without valid ring addresses.
    blk.mmioWrite(Reg.queue_ready, 1, mem);
    try std.testing.expectEqual(@as(u64, 0), blk.mmioRead(Reg.queue_ready));

    // Out-of-range queue selection reports zero max size.
    blk.mmioWrite(Reg.queue_sel, 1, mem);
    try std.testing.expectEqual(@as(u64, 0), blk.mmioRead(Reg.queue_num_max));
    blk.mmioWrite(Reg.queue_num, 16, mem);
    try std.testing.expectEqual(@as(u64, 0), blk.mmioRead(Reg.queue_num));
    blk.mmioWrite(Reg.queue_sel, 0, mem);
    try std.testing.expectEqual(@as(u64, test_qnum), blk.mmioRead(Reg.queue_num));
}

test "virtio-blk: legacy v1 queue layout and read" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var backing: [512 * 2]u8 = undefined;
    for (&backing, 0..) |*b, i| b.* = @intCast((i * 3 + 1) & 0xff);
    const path = try makeBacking(&tmp, alloc, &backing);
    defer alloc.free(path);

    var guest_buf = [_]u8{0} ** 65536;
    var g = GuestMem{ .bytes = &guest_buf };
    const mem = g.mem();

    const blk = try Blk.initVersion(alloc, path, false, 1, 1);
    defer blk.deinit();
    try setupLegacy(blk, &g);

    putHeader(&g, hdr_pa, BLK_T_IN, 0);
    putDesc(&g, 0, hdr_pa, 16, DESC_F_NEXT, 1);
    putDesc(&g, 1, data_pa, 512, DESC_F_NEXT | DESC_F_WRITE, 2);
    putDesc(&g, 2, status_pa, 1, DESC_F_WRITE, 0);
    pushAvail(&g, 0);

    blk.mmioWrite(Reg.queue_notify, 0, mem);

    const data_off: usize = @intCast(data_pa);
    try std.testing.expectEqualSlices(u8, backing[0..512], guest_buf[data_off .. data_off + 512]);
    try std.testing.expectEqual(@as(u8, BLK_S_OK), guest_buf[@intCast(status_pa)]);
    try std.testing.expectEqual(@as(u16, 1), getU16(&g, used_pa + 2));
    try std.testing.expectEqual(@as(u32, 513), getU32(&g, used_pa + 8));
}

test "virtio-blk: readonly write fails, flush/unsupported/single-desc" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var backing: [512]u8 = undefined;
    for (&backing, 0..) |*b, i| b.* = @intCast((i * 13 + 7) & 0xff);
    const path = try makeBacking(&tmp, alloc, &backing);
    defer alloc.free(path);

    var guest_buf = [_]u8{0} ** 65536;
    var g = GuestMem{ .bytes = &guest_buf };
    const mem = g.mem();
    const data_off: usize = @intCast(data_pa);
    for (guest_buf[data_off .. data_off + 512], 0..) |*b, i| b.* = @intCast((i + 99) & 0xff);

    const blk = try Blk.init(alloc, path, true, 1);
    defer blk.deinit();
    try setupModern(blk, &g);

    blk.mmioWrite(Reg.device_features_sel, 0, mem);
    try std.testing.expect((blk.mmioRead(Reg.device_features) & VIRTIO_BLK_F_RO) != 0);

    // OUT on a read-only backing file: IOERR, backing unchanged, chain returned.
    putHeader(&g, hdr_pa, BLK_T_OUT, 0);
    putDesc(&g, 0, hdr_pa, 16, DESC_F_NEXT, 1);
    putDesc(&g, 1, data_pa, 512, DESC_F_NEXT, 2);
    putDesc(&g, 2, status_pa, 1, DESC_F_WRITE, 0);
    pushAvail(&g, 0);
    blk.mmioWrite(Reg.queue_notify, 0, mem);
    try std.testing.expectEqual(@as(u8, BLK_S_IOERR), guest_buf[@intCast(status_pa)]);
    try std.testing.expectEqual(@as(u16, 1), getU16(&g, used_pa + 2));
    try std.testing.expectEqual(@as(u32, 1), getU32(&g, used_pa + 8));
    var verify: [512]u8 = undefined;
    try readBackingFile(&tmp, 0, &verify);
    try std.testing.expectEqualSlices(u8, &backing, &verify);

    // FLUSH succeeds.
    putHeader(&g, hdr_pa, BLK_T_FLUSH, 0);
    putDesc(&g, 0, hdr_pa, 16, DESC_F_NEXT, 1);
    putDesc(&g, 1, status_pa, 1, DESC_F_WRITE, 0);
    pushAvail(&g, 0);
    blk.mmioWrite(Reg.queue_notify, 0, mem);
    try std.testing.expectEqual(@as(u8, BLK_S_OK), guest_buf[@intCast(status_pa)]);
    try std.testing.expectEqual(@as(u16, 2), getU16(&g, used_pa + 2));

    // Unsupported request type (WRITE_ZEROES=13) returns UNSUPP.
    putHeader(&g, hdr_pa, 13, 0);
    pushAvail(&g, 0);
    blk.mmioWrite(Reg.queue_notify, 0, mem);
    try std.testing.expectEqual(@as(u8, BLK_S_UNSUPP), guest_buf[@intCast(status_pa)]);
    try std.testing.expectEqual(@as(u16, 3), getU16(&g, used_pa + 2));

    // Single-descriptor request: hdr | data | status in one writable buffer.
    const single_pa: u64 = 0x6000;
    putHeader(&g, single_pa, BLK_T_IN, 0);
    putDesc(&g, 0, single_pa, 16 + 512 + 1, DESC_F_WRITE, 0);
    pushAvail(&g, 0);
    blk.mmioWrite(Reg.queue_notify, 0, mem);
    const single_off: usize = @intCast(single_pa);
    try std.testing.expectEqualSlices(u8, &backing, guest_buf[single_off + 16 .. single_off + 16 + 512]);
    try std.testing.expectEqual(@as(u8, BLK_S_OK), guest_buf[single_off + 16 + 512]);
    try std.testing.expectEqual(@as(u16, 4), getU16(&g, used_pa + 2));
    // Used ring slot 3 (wrap-free): id=0, len=513.
    try std.testing.expectEqual(@as(u32, 0), getU32(&g, used_pa + 4 + 3 * 8));
    try std.testing.expectEqual(@as(u32, 513), getU32(&g, used_pa + 4 + 3 * 8 + 4));
    blk.mmioWrite(Reg.interrupt_ack, 1, mem);
    try std.testing.expect(!blk.takeIrq());
}
