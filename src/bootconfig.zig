// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 SaibaWaipu <SaibaWaipu@users.noreply.github.com>
//! Linux bootconfig initrd trailer encoder/verifier (standalone, std-only).
//!
//! The Linux kernel can read a structured boot config ("bootconfig") that is
//! piggybacked on the end of the initrd image.  With `bootconfig` on the kernel
//! command line, `setup_boot_config()` in `init/main.c` calls
//! `get_boot_config_from_initrd()`, which looks for this trailer:
//!
//!     [initrd][bootconfig text][NUL][zero padding][size:le32][csum:le32]["#BOOTCONFIG\n"]
//!                              \___________________________/
//!                                  `size` bytes (padded)
//!
//! * `magic`  = `#BOOTCONFIG\n` (12 bytes, includes the trailing LF).
//! * `size`   = length in bytes of text + terminating NUL + zero padding.
//!              The whole initrd+trailer image is 4-byte aligned, so `size`
//!              accounts for the padding needed to make the total multiple of 4.
//! * `csum`   = byte-wise unsigned sum with 32-bit wrapping of the `size`
//!              bytes of padded config data (NUL padding contributes zero, so
//!              this equals the sum of the NUL-terminated text).  It is NOT a
//!              32-bit word sum.  See `xbc_calc_checksum()` in
//!              `include/linux/bootconfig.h`.
//! * both fields are little-endian u32.
//!
//! Reference: Linux `Documentation/admin-guide/bootconfig.rst`,
//! `include/linux/bootconfig.h`, `init/main.c`, `tools/bootconfig/main.c`.
//!
//! API sketch:
//!     const bc = @import("bootconfig.zig");
//!     const with_bc = try bc.appendToInitrd(alloc, initrd, config_text);
//!     const text = bc.verify(with_bc).?; // roundtrip / validation
//!
//! The module allocates with the caller's allocator and owns no global state.
const std = @import("std");

/// Bootconfig footer magic: ASCII "#BOOTCONFIG\n", exactly 12 bytes.
pub const MAGIC: []const u8 = "#BOOTCONFIG\n";
pub const MAGIC_LEN: usize = 12;

/// Trailer alignment: total initrd+trailer size must be a multiple of 4.
pub const ALIGN: usize = 4;

/// Footer = le32 size + le32 checksum + 12-byte magic = 20 bytes.
pub const FOOTER_SIZE: usize = 8 + MAGIC_LEN;

/// Kernel `XBC_DATA_MAX` = 32768 - 1 (the high bit of xbc_node.data flags a
/// value node).  For an initrd trailer the limit includes the terminating NUL;
/// alignment padding is excluded (Linux >= 6.6 checks the padded `size` with
/// `size >= XBC_DATA_MAX`, so we keep padded size <= 32766 to be safe there).
pub const DATA_MAX: usize = 32767;

pub const Error = error{
    /// Config text is larger than the kernel's bootconfig data limit.
    ConfigTooLarge,
    /// Config text contains an embedded NUL byte.
    InvalidConfig,
    OutOfMemory,
};

/// Locate and validate a bootconfig trailer at the end of `initrd`.
///
/// Mirrors the kernel's `get_boot_config_from_initrd()`: starting at
/// `initrd.len - MAGIC_LEN`, scan up to 3 bytes backwards for `MAGIC` (the
/// kernel tolerates up to 3 trailing alignment bytes), read the 8-byte footer
/// immediately preceding the magic, bounds-check `size`, and verify the
/// byte-sum checksum over the padded config data.
///
/// Returns null if there is no valid trailer (bad magic, truncated image,
/// out-of-range size, or checksum mismatch).  Returned slices borrow `initrd`.
pub const Trailer = struct {
    /// Padded config bytes covered by `size` and `checksum` (includes the
    /// terminal NUL and zero alignment padding).
    data: []const u8,
    /// Config text with trailing NUL padding stripped (does not include NUL).
    text: []const u8,
    /// Footer `size` field (length of `data`, padded).
    size: u32,
    /// Footer `checksum` field.
    checksum: u32,
    /// Offset in `initrd` where the bootconfig trailer (data+footer) starts;
    /// everything before this is the original initramfs/initrd image.
    trailer_start: usize,
};

/// Byte-wise checksum used by bootconfig: sum of every byte, wrapping u32.
pub fn checksum(data: []const u8) u32 {
    var sum: u32 = 0;
    for (data) |b| sum +%= b;
    return sum;
}

/// Build just the trailer bytes: `[config text][NUL][padding][size][csum][magic]`.
///
/// Alignment assumes the image the trailer will be appended to has a
/// 4-byte-aligned length (an initrd whose length is not a multiple of 4 should
/// go through `appendToInitrd()`, which accounts for the base length).  The
/// returned slice length is always a multiple of 4.
pub fn encode(alloc: std.mem.Allocator, config_text: []const u8) ![]u8 {
    return encodeWithBaseLen(alloc, 0, config_text);
}

/// Append the bootconfig trailer to `initrd`, returning a newly allocated
/// image = `initrd` ++ padded config ++ footer.  The original `initrd` slice is
/// not modified; its bytes are copied verbatim at the start of the result.
/// The total output length is always 4-byte aligned, as the kernel's
/// `tools/bootconfig -a` does.
pub fn appendToInitrd(
    alloc: std.mem.Allocator,
    initrd: []const u8,
    config_text: []const u8,
) ![]u8 {
    const text_len = try normalizedTextLen(config_text);
    const unpadded = text_len + 1; // text + terminal NUL
    const pad = paddingFor(initrd.len, unpadded);
    const padded = unpadded + pad;
    if (padded >= DATA_MAX) return error.ConfigTooLarge;

    const total = initrd.len + padded + FOOTER_SIZE;
    const out = try alloc.alloc(u8, total);
    errdefer alloc.free(out);

    @memcpy(out[0..initrd.len], initrd);
    writeTrailer(out[initrd.len..], config_text[0..text_len], unpadded, pad);
    return out;
}

/// Convenience helper: join key=value lines with `\n`, appending a final
/// newline when non-empty.  Does not validate bootconfig syntax.
pub fn buildFromKv(alloc: std.mem.Allocator, kvs: []const []const u8) ![]u8 {
    var total: usize = 0;
    for (kvs, 0..) |kv, i| {
        total += kv.len;
        if (i + 1 < kvs.len or kv.len != 0) total += 1;
    }
    const out = try alloc.alloc(u8, total);
    var pos: usize = 0;
    for (kvs) |kv| {
        @memcpy(out[pos..][0..kv.len], kv);
        pos += kv.len;
        if (kv.len != 0) {
            out[pos] = '\n';
            pos += 1;
        }
    }
    return out;
}

/// Find and validate a bootconfig trailer; returns its text slice or null.
pub fn verify(initrd: []const u8) ?[]const u8 {
    const t = findConfig(initrd) orelse return null;
    return t.text;
}

/// Detailed form of `verify()`: returns the trailer metadata and slices.
pub fn findConfig(initrd: []const u8) ?Trailer {
    if (initrd.len < FOOTER_SIZE) return null;

    // Kernel: data = initrd_end - MAGIC_LEN; for i in 0..4 check magic,
    // decrementing data each time (Grub may pad the initrd end to 4 bytes).
    var trailing: usize = 0;
    while (trailing < 4) : (trailing += 1) {
        if (initrd.len < FOOTER_SIZE + trailing) break;
        const magic_start = initrd.len - MAGIC_LEN - trailing;
        if (!std.mem.eql(u8, initrd[magic_start..][0..MAGIC_LEN], MAGIC)) continue;

        const footer_start = magic_start - 8;
        const size = std.mem.readInt(u32, initrd[footer_start..][0..4], .little);
        const csum = std.mem.readInt(u32, initrd[footer_start + 4 ..][0..4], .little);
        if (size == 0) return null;
        const usize_size: usize = size;
        if (usize_size > footer_start) return null;

        const data_start = footer_start - usize_size;
        const data = initrd[data_start..footer_start];
        if (checksum(data) != csum) return null;

        const text = std.mem.trimEnd(u8, data, &[_]u8{0});
        return .{
            .data = data,
            .text = text,
            .size = size,
            .checksum = csum,
            .trailer_start = data_start,
        };
    }
    return null;
}

// --- internals -------------------------------------------------------------

/// Validate config_text and return length without an optional trailing NUL.
/// Interior NUL bytes are rejected; a single trailing NUL is accepted and
/// normalized away (encode always writes exactly one terminal NUL).
fn normalizedTextLen(config_text: []const u8) !usize {
    var len = config_text.len;
    if (len > 0 and config_text[len - 1] == 0) len -= 1;
    if (std.mem.indexOfScalar(u8, config_text[0..len], 0) != null) {
        return error.InvalidConfig;
    }
    return len;
}

fn paddingFor(base_len: usize, unpadded: usize) usize {
    const total = base_len + unpadded + FOOTER_SIZE;
    return (ALIGN - (total % ALIGN)) % ALIGN;
}

fn encodeWithBaseLen(alloc: std.mem.Allocator, base_len: usize, config_text: []const u8) ![]u8 {
    const text_len = try normalizedTextLen(config_text);
    const unpadded = text_len + 1;
    const pad = paddingFor(base_len, unpadded);
    const padded = unpadded + pad;
    if (padded >= DATA_MAX) return error.ConfigTooLarge;

    const out = try alloc.alloc(u8, padded + FOOTER_SIZE);
    writeTrailer(out, config_text[0..text_len], unpadded, pad);
    return out;
}

/// Fill `dest` of length `padded + FOOTER_SIZE`:
/// text, NUL, zero padding, le32 size, le32 checksum, magic.
fn writeTrailer(dest: []u8, text: []const u8, unpadded: usize, pad: usize) void {
    const padded = unpadded + pad;
    @memset(dest, 0);
    @memcpy(dest[0..text.len], text);
    // dest[text.len] is already NUL; dest[unpadded..padded] is zero padding.
    const csum = checksum(dest[0..padded]);
    std.mem.writeInt(u32, dest[padded..][0..4], @intCast(padded), .little);
    std.mem.writeInt(u32, dest[padded + 4 ..][0..4], csum, .little);
    @memcpy(dest[padded + 8 ..][0..MAGIC_LEN], MAGIC);
}

// --- tests -----------------------------------------------------------------

const android_api35_sample =
    \\androidboot.hardware=ranchu
    \\androidboot.qemu=1
    \\androidboot.dynamic_partitions=true
    \\androidboot.veritymode=disabled
    \\androidboot.vbmeta.device_state=unlocked
    \\androidboot.vbmeta.size=6720
    \\androidboot.vbmeta.hash_alg=sha256
    \\androidboot.vbmeta.digest=d86517453be30669cdb7a7b57307f2ae3122a095509b92c7256b9a3665c7d025
    \\androidboot.first_stage_console=1
    \\
;

test "checksum is byte-wise wrapping sum" {
    try std.testing.expectEqual(@as(u32, 10), checksum(&[_]u8{ 1, 2, 3, 4 }));
    try std.testing.expectEqual(@as(u32, 0), checksum(""));
    try std.testing.expectEqual(@as(u32, 0xff * 4), checksum(&[_]u8{ 0xff, 0xff, 0xff, 0xff }));

    // Wrapping: 16_843_010 bytes of 0xff overflows u32.
    const buf = try std.testing.allocator.alloc(u8, 16_843_010);
    defer std.testing.allocator.free(buf);
    @memset(buf, 0xff);
    const expected: u32 = @truncate(@as(u64, 0xff) * 16_843_010);
    try std.testing.expectEqual(expected, checksum(buf));
}

test "encode Android API35 sample: footer layout and roundtrip" {
    const alloc = std.testing.allocator;
    const raw = try encode(alloc, android_api35_sample);
    defer alloc.free(raw);

    // Total trailer is 4-byte aligned, at least footer + one NUL.
    try std.testing.expectEqual(@as(usize, 0), raw.len % ALIGN);
    try std.testing.expect(raw.len >= FOOTER_SIZE + 1);

    // Magic is the last 12 bytes.
    try std.testing.expectEqualStrings(MAGIC, raw[raw.len - MAGIC_LEN ..]);

    // Footer fields.
    const footer_start = raw.len - FOOTER_SIZE;
    const size = std.mem.readInt(u32, raw[footer_start..][0..4], .little);
    const csum = std.mem.readInt(u32, raw[footer_start + 4 ..][0..4], .little);
    try std.testing.expectEqual(@as(usize, raw.len - FOOTER_SIZE), @as(usize, size));
    try std.testing.expectEqual(checksum(raw[0..size]), csum);
    // Direct byte sum over text+NUL equals sum over padded data.
    try std.testing.expectEqual(@as(u32, @truncate(blk: {
        var s: u64 = 0;
        for (android_api35_sample) |b| s += b;
        break :blk s;
    })), csum);

    // Config data ends with NUL and padding is 0..3 bytes of 0.
    try std.testing.expectEqual(@as(u8, 0), raw[size - 1]);
    const unpadded = android_api35_sample.len + 1;
    try std.testing.expect(size >= unpadded);
    try std.testing.expect(size - unpadded < ALIGN);
    for (raw[unpadded..size]) |b| try std.testing.expectEqual(@as(u8, 0), b);

    // Roundtrip through findConfig/verify.
    const t = findConfig(raw) orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings(android_api35_sample, t.text);
    try std.testing.expectEqual(size, t.size);
    try std.testing.expectEqual(csum, t.checksum);
    try std.testing.expectEqual(@as(usize, 0), t.trailer_start);
    try std.testing.expectEqualStrings(android_api35_sample, verify(raw).?);

    // Aliasing the input trailer as if it were the whole initrd works too.
    try std.testing.expectEqualStrings(android_api35_sample, verify(raw).?);
}

test "alignment and padding for all config lengths mod 4 and base lengths" {
    const alloc = std.testing.allocator;
    const base_text = "androidboot.hardware=ranchu";

    // encode(): trailer alone is 4-byte aligned for every text length.
    var n: usize = 0;
    while (n <= 13) : (n += 1) {
        const text = base_text[0..@min(n, base_text.len)];
        const trailer = try encode(alloc, text);
        defer alloc.free(trailer);
        try std.testing.expectEqual(@as(usize, 0), trailer.len % ALIGN);
        const t = findConfig(trailer) orelse return error.TestExpectedEqual;
        try std.testing.expectEqualStrings(text, t.text);
        // Padded data must contain terminal NUL and 0..3 pad bytes.
        const unpadded = text.len + 1;
        try std.testing.expect(t.size >= unpadded);
        try std.testing.expect(t.size - unpadded < ALIGN);
        try std.testing.expectEqual(@as(u8, 0), t.data[t.size - 1]);
        for (t.data[unpadded..]) |b| try std.testing.expectEqual(@as(u8, 0), b);
    }

    // appendToInitrd(): total size aligned even if initrd length is not.
    var base_len: usize = 0;
    while (base_len <= 9) : (base_len += 1) {
        const initrd = try alloc.alloc(u8, base_len);
        defer alloc.free(initrd);
        for (initrd, 0..) |*b, i| b.* = @intCast('A' + (i % 26));

        const text = base_text[0..@min(base_len + 3, base_text.len)];
        const out = try appendToInitrd(alloc, initrd, text);
        defer alloc.free(out);

        try std.testing.expectEqual(@as(usize, 0), out.len % ALIGN);
        const t = findConfig(out) orelse return error.TestExpectedEqual;
        try std.testing.expectEqual(base_len, t.trailer_start);
        try std.testing.expectEqualStrings(text, t.text);
    }
}

test "empty config encodes and roundtrips" {
    const alloc = std.testing.allocator;
    const raw = try encode(alloc, "");
    defer alloc.free(raw);

    // 1 NUL + 3 padding = 4 bytes data, 20 bytes footer = 24.
    try std.testing.expectEqual(@as(usize, 24), raw.len);
    const footer_start = raw.len - FOOTER_SIZE;
    try std.testing.expectEqual(@as(u32, 4), std.mem.readInt(u32, raw[footer_start..][0..4], .little));
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, raw[footer_start + 4 ..][0..4], .little));
    try std.testing.expectEqualStrings(MAGIC, raw[raw.len - MAGIC_LEN ..]);

    const t = findConfig(raw) orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 0), t.text.len);
    try std.testing.expectEqual(@as(usize, 0), verify(raw).?.len);

    // A trailer consisting only of empty config is still lost in a plain
    // empty initrd and in random data.
    try std.testing.expect(findConfig("") == null);
    try std.testing.expect(findConfig("not a bootconfig trailer") == null);
}

test "trailing NUL in config_text is normalized" {
    const alloc = std.testing.allocator;
    const a = try encode(alloc, "foo=bar");
    defer alloc.free(a);
    const b = try encode(alloc, "foo=bar\x00");
    defer alloc.free(b);
    try std.testing.expectEqualSlices(u8, a, b);
    try std.testing.expectEqualStrings("foo=bar", verify(a).?);
    try std.testing.expectError(error.InvalidConfig, encode(alloc, "foo\x00bar"));
}

test "large config and size limit" {
    const alloc = std.testing.allocator;

    // Large but valid config (~30 KiB of key=value lines).
    var list = std.ArrayList([]const u8).empty;
    defer list.deinit(alloc);
    var line_buf: [32]u8 = undefined;
    var i: usize = 0;
    var approx: usize = 0;
    while (approx < 30_000) : (i += 1) {
        const line = try std.fmt.bufPrint(&line_buf, "androidboot.k{d:0>4}=value", .{i});
        // Copy out because line_buf is reused.
        const owned = try alloc.dupe(u8, line);
        try list.append(alloc, owned);
        approx += owned.len + 1;
    }
    defer for (list.items) |s| alloc.free(s);
    const big_text = try buildFromKv(alloc, list.items);
    defer alloc.free(big_text);
    try std.testing.expect(big_text.len > 20_000 and big_text.len < DATA_MAX);

    const raw = try encode(alloc, big_text);
    defer alloc.free(raw);
    try std.testing.expectEqual(@as(usize, 0), raw.len % ALIGN);
    const t = findConfig(raw) orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings(big_text, t.text);

    // Oversized config is rejected (kernel limit 32767 incl. terminal NUL).
    const too_big = try alloc.alloc(u8, DATA_MAX);
    defer alloc.free(too_big);
    @memset(too_big, 'a');
    try std.testing.expectError(error.ConfigTooLarge, encode(alloc, too_big));

    // Largest single-byte-padded trailer accepted (< DATA_MAX padded size):
    // 32763 + NUL = 32764 unpadded, 32764 + 20 is already 4-aligned.
    const max_ok = try alloc.alloc(u8, DATA_MAX - 4);
    defer alloc.free(max_ok);
    @memset(max_ok, 'a');
    const max_raw = try encode(alloc, max_ok);
    defer alloc.free(max_raw);
    try std.testing.expectEqualStrings(max_ok, verify(max_raw).?);

    // One byte more pads to 32768, which the 6.6 kernel's
    // `size >= XBC_DATA_MAX` guard would reject.
    const one_more = try alloc.alloc(u8, DATA_MAX - 3);
    defer alloc.free(one_more);
    @memset(one_more, 'a');
    try std.testing.expectError(error.ConfigTooLarge, encode(alloc, one_more));
}

test "verify rejects corrupted checksum, magic, size and truncation" {
    const alloc = std.testing.allocator;
    const good = try encode(alloc, android_api35_sample);
    defer alloc.free(good);
    const text_len = android_api35_sample.len;
    const footer_start = good.len - FOOTER_SIZE;

    // Corrupt a config byte (breaks checksum only).
    {
        const bad = try alloc.dupe(u8, good);
        defer alloc.free(bad);
        bad[0] ^= 0x01;
        try std.testing.expect(findConfig(bad) == null);
    }
    // Corrupt checksum field.
    {
        const bad = try alloc.dupe(u8, good);
        defer alloc.free(bad);
        bad[footer_start + 4] ^= 0x01;
        try std.testing.expect(findConfig(bad) == null);
    }
    // Corrupt size field: smaller (checksum/slice mismatch) and larger
    // (out of bounds relative to image start).
    {
        const bad = try alloc.dupe(u8, good);
        defer alloc.free(bad);
        const smaller: u32 = @as(u32, @intCast(good.len - FOOTER_SIZE)) - 4;
        std.mem.writeInt(u32, bad[footer_start..][0..4], smaller, .little);
        try std.testing.expect(findConfig(bad) == null);
    }
    {
        const bad = try alloc.dupe(u8, good);
        defer alloc.free(bad);
        const larger: u32 = @as(u32, @intCast(good.len)) + 100;
        std.mem.writeInt(u32, bad[footer_start..][0..4], larger, .little);
        try std.testing.expect(findConfig(bad) == null);
    }
    // Corrupt magic.
    {
        const bad = try alloc.dupe(u8, good);
        defer alloc.free(bad);
        bad[bad.len - 1] ^= 0x01; // LF -> CR
        try std.testing.expect(findConfig(bad) == null);
    }
    // Zero size field is rejected even though checksum of empty is 0.
    {
        const bad = try alloc.dupe(u8, good);
        defer alloc.free(bad);
        std.mem.writeInt(u32, bad[footer_start..][0..4], 0, .little);
        std.mem.writeInt(u32, bad[footer_start + 4 ..][0..4], 0, .little);
        try std.testing.expect(findConfig(bad) == null);
    }
    // Truncation and appended garbage (past the kernel's 3-byte magic scan)
    // lose the trailer.
    try std.testing.expect(findConfig(good[0 .. good.len - 1]) == null);
    try std.testing.expect(findConfig(good[0 .. FOOTER_SIZE - 1]) == null);
    {
        var padded_magic = try alloc.alloc(u8, good.len + 4);
        defer alloc.free(padded_magic);
        @memcpy(padded_magic[0..good.len], good);
        @memset(padded_magic[good.len..], 0);
        try std.testing.expect(findConfig(padded_magic) == null);
    }
    _ = text_len;
}

test "findConfig tolerates 1..3 trailing alignment bytes after magic (kernel scan)" {
    const alloc = std.testing.allocator;
    const good = try encode(alloc, android_api35_sample);
    defer alloc.free(good);

    var extra: usize = 1;
    while (extra <= 3) : (extra += 1) {
        const buf = try alloc.alloc(u8, good.len + extra);
        defer alloc.free(buf);
        @memcpy(buf[0..good.len], good);
        @memset(buf[good.len..], 0);
        const t = findConfig(buf) orelse return error.TestExpectedEqual;
        try std.testing.expectEqualStrings(android_api35_sample, t.text);
    }
}

test "appendToInitrd preserves original bytes and places trailer at end" {
    const alloc = std.testing.allocator;

    // Fake newc cpio-ish initrd with arbitrary length and byte pattern.
    const initrd = try alloc.alloc(u8, 4099);
    defer alloc.free(initrd);
    for (initrd, 0..) |*b, idx| b.* = @intCast((idx * 37 + 11) & 0xff);

    const out = try appendToInitrd(alloc, initrd, android_api35_sample);
    defer alloc.free(out);

    try std.testing.expect(out.len > initrd.len + FOOTER_SIZE);
    try std.testing.expectEqual(@as(usize, 0), out.len % ALIGN);
    try std.testing.expectEqualSlices(u8, initrd, out[0..initrd.len]);
    try std.testing.expectEqualStrings(MAGIC, out[out.len - MAGIC_LEN ..]);

    const t = findConfig(out) orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(initrd.len, t.trailer_start);
    try std.testing.expectEqualStrings(android_api35_sample, t.text);
    try std.testing.expectEqualStrings(android_api35_sample, verify(out).?);

    // Appending to an already-aligned initrd matches initrd ++ encode(text).
    const aligned = try alloc.alloc(u8, 4096);
    defer alloc.free(aligned);
    @memset(aligned, 0x5a);
    const trailer = try encode(alloc, android_api35_sample);
    defer alloc.free(trailer);
    const out2 = try appendToInitrd(alloc, aligned, android_api35_sample);
    defer alloc.free(out2);
    try std.testing.expectEqual(aligned.len + trailer.len, out2.len);
    try std.testing.expectEqualSlices(u8, aligned, out2[0..aligned.len]);
    try std.testing.expectEqualSlices(u8, trailer, out2[aligned.len..]);
}

test "buildFromKv joins with newlines" {
    const alloc = std.testing.allocator;
    const text = try buildFromKv(alloc, &[_][]const u8{
        "androidboot.hardware=ranchu",
        "androidboot.qemu=1",
        "androidboot.dynamic_partitions=true",
    });
    defer alloc.free(text);
    try std.testing.expectEqualStrings(
        "androidboot.hardware=ranchu\nandroidboot.qemu=1\nandroidboot.dynamic_partitions=true\n",
        text,
    );

    const empty = try buildFromKv(alloc, &[_][]const u8{});
    defer alloc.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);

    const raw = try appendToInitrd(alloc, "initrd-bytes", text);
    defer alloc.free(raw);
    try std.testing.expectEqualStrings(text, verify(raw).?);
}
