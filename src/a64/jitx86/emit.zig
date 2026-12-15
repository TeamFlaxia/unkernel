// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 SaibaWaipu <SaibaWaipu@users.noreply.github.com>
//! x86-64 native JIT emitter for the decoded-op tier (MVP slice).
//!
//! Design constraint for the MVP: guest registers stay memory-resident in
//! the kw_regs slot array exactly as in the interpreter (slots are u64
//! indexes from &regs.x; slot 32 is regs.pc, which reads as XZR while ops
//! run). Emitted code loads/stores slots through rdi (= &regs.x), so the
//! compiled block is semantically identical to runOps by construction;
//! only the per-op dispatch is removed. Register allocation is a later
//! phase.
//!
//! compileBlock is all-or-nothing: any op kind outside the MVP set
//! returns error.UnsupportedOp and the caller falls back to the
//! interpreter for the whole block. Emitted code is a plain function
//! `u32 fn([*]u64, [*]u8)` (rdi = &regs.x slots, rsi = host pointer of
//! guest PA `pa_base`) returning an exit code in eax; it makes no calls
//! and clobbers only caller-saved registers (rax/rcx/rdx/rsi).
//! Exit codes (standalone protocol; tier integration maps them onto the
//! jitcore codes later):
//!   0 = fallthrough: block end reached, or a conditional terminator was
//!       not taken (slot 32 is then end_pc, as in opexec; a plain
//!       fallthrough / not-taken side exit leaves slot 32 untouched);
//!   1 = taken branch: slot 32 = target guest pc (imm) before returning;
//!   2 = indirect branch (.br/.blr): slot 32 = target register value.
//! MVP kinds so far: nop, movi, movk, mov, add_i, adds_i, logic_i,
//! ands_i, add_rr, adds_rr, logic_r (plain), ands_r (plain),
//! ldr*_i, str*_i, ldp32/64, stp32/64 (flat-PA direct accesses; the
//! tier-integrated TLB-tag-checked forms are a later step), and
//! the branch kinds bcond(_x), cbz(_x), tbz(_x), b, bl, b_f, bl_f, br,
//! blr, goto. `end_pc` is the block's end pc (Block.end_pc): .bl/.blr
//! link x30 to it and a not-taken conditional terminator falls through
//! to it, exactly as opexec's end_pc parameter.
//! Flag-setting ops materialize NZCV into slot 33 from host RFLAGS
//! (pushfq/pop), preserving the FPCR high half; shifts/extends and
//! _w/_r/Q memory forms hand back to the interpreter.

const std = @import("std");
const ops = @import("../ops.zig");
const Op = ops.Op;
const H = ops.H;

/// Guest physical base (state.pa_base): host addr = rsi + (va - pa_base)
/// for the flat-PA MVP memory forms.
pub const pa_base: u64 = 0x8000_0000;

pub const EmitError = error{ UnsupportedOp, BufferTooSmall };

fn emitByte(buf: []u8, pos: *usize, b: u8) EmitError!void {
    if (pos.* >= buf.len) return error.BufferTooSmall;
    buf[pos.*] = b;
    pos.* += 1;
}

fn emitBytes(buf: []u8, pos: *usize, bytes: []const u8) EmitError!void {
    for (bytes) |b| try emitByte(buf, pos, b);
}

fn emitDisp32(buf: []u8, pos: *usize, slot: u8) EmitError!void {
    const disp: u32 = @as(u32, slot) * 8;
    try emitBytes(buf, pos, std.mem.asBytes(&disp));
}

/// movabs rax, imm64  (48 B8 imm64)
fn emitMovabsRax(buf: []u8, pos: *usize, imm: u64) EmitError!void {
    try emitBytes(buf, pos, &.{ 0x48, 0xb8 });
    try emitBytes(buf, pos, std.mem.asBytes(&imm));
}

/// movabs rcx, imm64  (48 B9 imm64)
fn emitMovabsRcx(buf: []u8, pos: *usize, imm: u64) EmitError!void {
    try emitBytes(buf, pos, &.{ 0x48, 0xb9 });
    try emitBytes(buf, pos, std.mem.asBytes(&imm));
}

/// mov rax/eax, [rdi + slot*8]
fn emitLoad(buf: []u8, pos: *usize, slot: u8, w32: bool) EmitError!void {
    if (w32) {
        try emitBytes(buf, pos, &.{ 0x8b, 0x87 });
    } else {
        try emitBytes(buf, pos, &.{ 0x48, 0x8b, 0x87 });
    }
    try emitDisp32(buf, pos, slot);
}

/// movabs rdx, imm64  (48 BA imm64)
fn emitMovabsRdx(buf: []u8, pos: *usize, imm: u64) EmitError!void {
    try emitBytes(buf, pos, &.{ 0x48, 0xba });
    try emitBytes(buf, pos, std.mem.asBytes(&imm));
}

/// mov rcx/rdx, [rdi + slot*8]
fn emitLoadCxDx(buf: []u8, pos: *usize, slot: u8, is_dx: bool) EmitError!void {
    if (is_dx) {
        try emitBytes(buf, pos, &.{ 0x48, 0x8b, 0x97 });
    } else {
        try emitBytes(buf, pos, &.{ 0x48, 0x8b, 0x8f });
    }
    try emitDisp32(buf, pos, slot);
}

/// mov [rdi + slot*8], rax/eax
fn emitStore(buf: []u8, pos: *usize, slot: u8, w32: bool) EmitError!void {
    if (w32) {
        try emitBytes(buf, pos, &.{ 0x89, 0x87 });
    } else {
        try emitBytes(buf, pos, &.{ 0x48, 0x89, 0x87 });
    }
    try emitDisp32(buf, pos, slot);
}

/// rax = va - pa_base (offset into guest RAM), i.e.
/// host address = rsi + rax via SIB [rax+rsi].
fn emitAddrRax(buf: []u8, pos: *usize, base_slot: u8, imm: u64) EmitError!void {
    try emitLoad(buf, pos, base_slot, false);
    try emitMovabsRcx(buf, pos, imm -% pa_base);
    try emitBytes(buf, pos, &.{ 0x48, 0x01, 0xc8 }); // add rax, rcx
}

/// Load from [rax+rsi] into rax by width/sign-extension fields:
/// d = sx (0 = zero-extend, else 64-width), g bit0 = sext32 (mask to 32).
/// Encodings (mod=00, reg varies, rm=100 SIB 0x30 = [rax+rsi]):
///   movzx rax, byte  48 0F B6 04 30     movsx rax, byte  48 0F BE 04 30
///   movsx eax, byte  0F BE 04 30        movzx rax, word  48 0F B7 04 30
///   movsx rax, word  48 0F BF 04 30     movsx eax, word  0F BF 04 30
///   mov eax, [addr]  8B 04 30           movsxd rax, [addr] 48 63 04 30
///   mov rax, [addr]  48 8B 04 30
fn emitLoadMemRax(buf: []u8, pos: *usize, width: u8, d: u8, g: u8) EmitError!void {
    const sext64 = @as(u8, 64) - width * 8;
    switch (width) {
        1 => {
            if (d == 0) {
                try emitBytes(buf, pos, &.{ 0x48, 0x0f, 0xb6, 0x04, 0x30 });
            } else if (d == sext64 and g == 0) {
                try emitBytes(buf, pos, &.{ 0x48, 0x0f, 0xbe, 0x04, 0x30 });
            } else if (d == sext64 and g == 1) {
                try emitBytes(buf, pos, &.{ 0x0f, 0xbe, 0x04, 0x30 });
            } else return error.UnsupportedOp;
        },
        2 => {
            if (d == 0) {
                try emitBytes(buf, pos, &.{ 0x48, 0x0f, 0xb7, 0x04, 0x30 });
            } else if (d == sext64 and g == 0) {
                try emitBytes(buf, pos, &.{ 0x48, 0x0f, 0xbf, 0x04, 0x30 });
            } else if (d == sext64 and g == 1) {
                try emitBytes(buf, pos, &.{ 0x0f, 0xbf, 0x04, 0x30 });
            } else return error.UnsupportedOp;
        },
        4 => {
            if (d == 0) {
                try emitBytes(buf, pos, &.{ 0x8b, 0x04, 0x30 });
            } else if (d == sext64 and g == 0) {
                try emitBytes(buf, pos, &.{ 0x48, 0x63, 0x04, 0x30 });
            } else return error.UnsupportedOp;
        },
        8 => {
            if (d != 0) return error.UnsupportedOp;
            try emitBytes(buf, pos, &.{ 0x48, 0x8b, 0x04, 0x30 });
        },
        else => return error.UnsupportedOp,
    }
}

/// Materialize host RFLAGS (saved in rcx by pushfq/pop rcx) into the
/// guest NZCV slot (slot 33, low 32 bits; high 32 bits are FPCR and are
/// preserved). RFLAGS bits: CF=0, ZF=6, SF=7, OF=11. NZCV: N=31,Z=30,C=29,V=28.
/// Clobbers rax/rcx/rdx/rsi. Callers must pushfq/pop rcx immediately
/// before this (after the flag-setting host op and any mov stores).
fn emitMaterializeNzcv(buf: []u8, pos: *usize) EmitError!void {
    // edx = N
    try emitBytes(buf, pos, &.{ 0x89, 0xca }); // mov edx, ecx
    try emitBytes(buf, pos, &.{ 0xc1, 0xea, 0x07 }); // shr edx, 7
    try emitBytes(buf, pos, &.{ 0x83, 0xe2, 0x01 }); // and edx, 1
    try emitBytes(buf, pos, &.{ 0xc1, 0xe2, 0x1f }); // shl edx, 31
    // edx |= Z<<30, C<<29, V<<28
    try emitBytes(buf, pos, &.{ 0x89, 0xce }); // mov esi, ecx
    try emitBytes(buf, pos, &.{ 0xc1, 0xee, 0x06 }); // shr esi, 6
    try emitBytes(buf, pos, &.{ 0x83, 0xe6, 0x01 }); // and esi, 1
    try emitBytes(buf, pos, &.{ 0xc1, 0xe6, 0x1e }); // shl esi, 30
    try emitBytes(buf, pos, &.{ 0x09, 0xf2 }); // or edx, esi
    try emitBytes(buf, pos, &.{ 0x89, 0xce, 0x83, 0xe6, 0x01, 0xc1, 0xe6, 0x1d, 0x09, 0xf2 }); // C
    try emitBytes(buf, pos, &.{ 0x89, 0xce }); // mov esi, ecx
    try emitBytes(buf, pos, &.{ 0xc1, 0xee, 0x0b }); // shr esi, 11
    try emitBytes(buf, pos, &.{ 0x83, 0xe6, 0x01 }); // and esi, 1
    try emitBytes(buf, pos, &.{ 0xc1, 0xe6, 0x1c }); // shl esi, 28
    try emitBytes(buf, pos, &.{ 0x09, 0xf2 }); // or edx, esi
    // rax = (slot33 & 0xFFFFFFFF00000000) | rdx(nzcv, zero-extended)
    try emitLoad(buf, pos, 33, false);
    try emitMovabsRcx(buf, pos, 0xffff_ffff_0000_0000);
    try emitBytes(buf, pos, &.{ 0x48, 0x21, 0xc8 }); // and rax, rcx
    try emitBytes(buf, pos, &.{ 0x48, 0x09, 0xd0 }); // or rax, rdx
    try emitStore(buf, pos, 33, false);
}

/// A forward rel32 jump to a taken-exit stub emitted at block end:
/// rel_pos is the offset of the rel32 field, imm the taken target.
const Patch = struct { rel_pos: usize, imm: u64 };

fn addPatch(patches: []Patch, n: *usize, rel_pos: usize, imm: u64) EmitError!void {
    if (n.* >= patches.len) return error.BufferTooSmall;
    patches[n.*] = .{ .rel_pos = rel_pos, .imm = imm };
    n.* += 1;
}

/// mov eax, imm32  (B8 imm32)
fn emitMovEaxImm(buf: []u8, pos: *usize, v: u32) EmitError!void {
    try emitByte(buf, pos, 0xb8);
    try emitBytes(buf, pos, std.mem.asBytes(&v));
}

/// jcc rel32 with a zero placeholder (0F cc 00 00 00 00); returns the
/// offset of the rel32 field for later patching.
fn emitJccRel32(buf: []u8, pos: *usize, cc: u8) EmitError!usize {
    try emitBytes(buf, pos, &.{ 0x0f, cc });
    const rel_pos = pos.*;
    try emitBytes(buf, pos, &.{ 0, 0, 0, 0 });
    return rel_pos;
}

/// Exit sequence: slot 32 = imm, eax = code, ret.
/// (movabs rax,imm; mov [rdi+32*8],rax; mov eax,code; ret)
fn emitExitImm(buf: []u8, pos: *usize, imm: u64, code: u32) EmitError!void {
    try emitMovabsRax(buf, pos, imm);
    try emitStore(buf, pos, 32, false);
    try emitMovEaxImm(buf, pos, code);
    try emitByte(buf, pos, 0xc3); // ret
}

/// Compile `in_ops` into buf as an x86-64 function
/// `u32 ([*]u64, [*]u8)` (rdi = &regs.x slots; exit codes per header).
/// `end_pc` is the block end pc (Block.end_pc) for .bl/.blr links and
/// not-taken conditional terminators. Returns bytes written.
pub fn compileBlock(in_ops: []const Op, buf: []u8, end_pc: u64) EmitError!usize {
    var pos: usize = 0;
    var patches: [256]Patch = undefined;
    var npatch: usize = 0;
    for (in_ops) |o| {
        switch (o.h) {
            .nop => {},
            .movi => {
                try emitMovabsRax(buf, &pos, o.imm);
                try emitStore(buf, &pos, o.a, false);
            },
            .mov => {
                // a = b & imm (imm holds the W/X result mask).
                try emitLoad(buf, &pos, o.b, false);
                try emitMovabsRcx(buf, &pos, o.imm);
                try emitBytes(buf, &pos, &.{ 0x48, 0x21, 0xc8 }); // and rax, rcx
                try emitStore(buf, &pos, o.a, false);
            },
            .add_i => {
                // a = (b + imm) & (~0 >> d); d is w32(sf): 32 for W, 0 for X.
                const w32 = o.d == 32;
                try emitLoad(buf, &pos, o.b, w32);
                if (w32) {
                    const imm32: u32 = @truncate(o.imm);
                    try emitBytes(buf, &pos, &.{0x05});
                    try emitBytes(buf, &pos, std.mem.asBytes(&imm32));
                } else if (@as(i64, @bitCast(o.imm)) == @as(i64, @intCast(@as(i32, @bitCast(@as(u32, @truncate(o.imm))))))) {
                    const imm32: u32 = @truncate(o.imm);
                    try emitBytes(buf, &pos, &.{ 0x48, 0x05 });
                    try emitBytes(buf, &pos, std.mem.asBytes(&imm32));
                } else {
                    try emitMovabsRcx(buf, &pos, o.imm);
                    try emitBytes(buf, &pos, &.{ 0x48, 0x01, 0xc8 }); // add rax, rcx
                }
                try emitStore(buf, &pos, o.a, w32);
            },
            .add_rr => {
                // Plain (unshifted) add/sub register: g bit0 = sub, bit3 = W.
                const w32 = o.g & 0x8 != 0;
                const sub = o.g & 0x1 != 0;
                try emitLoad(buf, &pos, o.b, w32);
                if (w32) {
                    try emitBytes(buf, &pos, &.{ if (sub) @as(u8, 0x2b) else 0x03, 0x87 });
                } else {
                    try emitBytes(buf, &pos, &.{ 0x48, if (sub) @as(u8, 0x2b) else 0x03, 0x87 });
                }
                try emitDisp32(buf, &pos, o.c);
                try emitStore(buf, &pos, o.a, w32);
            },
            .movk => {
                // a = (a & imm) | (lane16 << d); lane16 = e | f<<8, shift = d.
                try emitLoad(buf, &pos, o.a, false);
                try emitMovabsRcx(buf, &pos, o.imm);
                try emitBytes(buf, &pos, &.{ 0x48, 0x21, 0xc8 }); // and rax, rcx
                const lane: u64 = @as(u64, o.e) | (@as(u64, o.f) << 8);
                try emitMovabsRcx(buf, &pos, lane);
                if (o.d != 0) {
                    try emitBytes(buf, &pos, &.{ 0x48, 0xc1, 0xe1, o.d }); // shl rcx, d
                }
                try emitBytes(buf, &pos, &.{ 0x48, 0x09, 0xc8 }); // or rax, rcx
                try emitStore(buf, &pos, o.a, false);
            },
            .logic_i => {
                // r = ((b&imm)&all(e&1)) | ((b^imm)&all(e>>1)), then W-mask.
                try emitLoad(buf, &pos, o.b, false);
                if (o.e & 1 != 0) {
                    try emitMovabsRcx(buf, &pos, o.imm);
                    try emitBytes(buf, &pos, &.{ 0x48, 0x21, 0xc8 }); // and rax, rcx
                } else {
                    try emitBytes(buf, &pos, &.{ 0x31, 0xc0 }); // xor eax, eax
                }
                try emitLoadCxDx(buf, &pos, o.b, true);
                try emitMovabsRcx(buf, &pos, o.imm);
                try emitBytes(buf, &pos, &.{ 0x48, 0x31, 0xca }); // xor rdx, rcx
                if (o.e >> 1 & 1 == 0) {
                    try emitBytes(buf, &pos, &.{ 0x31, 0xd2 }); // xor edx, edx
                }
                try emitBytes(buf, &pos, &.{ 0x48, 0x09, 0xd0 }); // or rax, rdx
                if (o.d == 32) try emitBytes(buf, &pos, &.{ 0x21, 0xc0 }); // and eax, eax
                try emitStore(buf, &pos, o.a, false);
            },
            .adds_i => {
                // 64-bit shifted-world add (interp addFlags trick): operands
                // are (b<<cw) and imm, plus cin folded into the immediate.
                // Host flags of the single add are the architectural NZCV.
                const cw = o.d;
                try emitLoad(buf, &pos, o.b, false);
                if (cw == 32) try emitBytes(buf, &pos, &.{ 0x48, 0xc1, 0xe0, 32 }); // shl rax, 32
                try emitMovabsRcx(buf, &pos, o.imm +% @as(u64, o.e));
                try emitBytes(buf, &pos, &.{ 0x48, 0x01, 0xc8 }); // add rax, rcx
                try emitBytes(buf, &pos, &.{ 0x9c, 0x59 }); // pushfq; pop rcx
                if (cw == 32) try emitBytes(buf, &pos, &.{ 0x48, 0xc1, 0xe8, 32 }); // shr rax, 32
                if (o.f != 0) try emitStore(buf, &pos, o.a, false);
                try emitMaterializeNzcv(buf, &pos);
            },
            .adds_rr => {
                // r = addFlags(a<<cw, (c<<cw) ^ all(cin), cin); SUB via
                // a + ~c + 1 folded into one add (flags stay exact).
                const cw: u8 = @intCast((o.g & 8) << 2);
                const cin = o.g & 1;
                try emitLoad(buf, &pos, o.b, false);
                if (cw == 32) try emitBytes(buf, &pos, &.{ 0x48, 0xc1, 0xe0, 32 });
                try emitLoadCxDx(buf, &pos, o.c, false);
                if (cw == 32) try emitBytes(buf, &pos, &.{ 0x48, 0xc1, 0xe1, 32 }); // shl rcx, 32
                if (cin != 0) {
                    try emitBytes(buf, &pos, &.{ 0x48, 0xf7, 0xd1 }); // not rcx
                    try emitBytes(buf, &pos, &.{ 0x48, 0x89, 0xca }); // mov rdx, rcx
                    try emitBytes(buf, &pos, &.{ 0x48, 0x83, 0xc2, 0x01 }); // add rdx, 1
                    try emitBytes(buf, &pos, &.{ 0x48, 0x89, 0xd1 }); // mov rcx, rdx
                }
                try emitBytes(buf, &pos, &.{ 0x48, 0x01, 0xc8 }); // add rax, rcx
                try emitBytes(buf, &pos, &.{ 0x9c, 0x59 }); // pushfq; pop rcx
                if (cw == 32) try emitBytes(buf, &pos, &.{ 0x48, 0xc1, 0xe8, 32 });
                if ((o.g >> 1) & 1 != 0) try emitStore(buf, &pos, o.a, false);
                try emitMaterializeNzcv(buf, &pos);
            },
            .logic_r => {
                // Plain forms only (no shift/extend): d,e are the op2 shift
                // amounts and imm the op2 mask; anything else hands back.
                // W-plain carries a 32-bit op2 mask (final W-truncation in
                // the interpreter makes the two equivalent here).
                if (o.d != 0 or o.e != 0 or (o.imm != std.math.maxInt(u64) and !(o.g & 8 != 0 and o.imm == 0xffff_ffff))) return error.UnsupportedOp;
                const w32 = o.g & 8 != 0;
                try emitLoad(buf, &pos, o.b, false);
                try emitLoadCxDx(buf, &pos, o.c, false);
                if ((o.g >> 2) & 1 != 0) try emitBytes(buf, &pos, &.{ 0x48, 0xf7, 0xd1 }); // not rcx
                try emitBytes(buf, &pos, &.{ 0x48, 0x89, 0xc2 }); // mov rdx, rax
                try emitBytes(buf, &pos, &.{ 0x48, 0x21, 0xca }); // and rdx, rcx
                if (o.g & 1 == 0) try emitBytes(buf, &pos, &.{ 0x31, 0xd2 }); // xor edx, edx
                try emitBytes(buf, &pos, &.{ 0x48, 0x31, 0xc8 }); // xor rax, rcx
                if ((o.g >> 1) & 1 == 0) try emitBytes(buf, &pos, &.{ 0x31, 0xc0 }); // xor eax, eax
                try emitBytes(buf, &pos, &.{ 0x48, 0x09, 0xd0 }); // or rax, rdx
                if (w32) try emitBytes(buf, &pos, &.{ 0x21, 0xc0 }); // and eax, eax
                try emitStore(buf, &pos, o.a, false);
            },
            .ands_i => {
                const w32 = o.d == 32;
                try emitLoad(buf, &pos, o.b, w32);
                try emitMovabsRcx(buf, &pos, o.imm);
                if (w32) {
                    try emitBytes(buf, &pos, &.{ 0x21, 0xc8 }); // and eax, ecx
                } else {
                    try emitBytes(buf, &pos, &.{ 0x48, 0x21, 0xc8 }); // and rax, rcx
                }
                if (o.f != 0) try emitStore(buf, &pos, o.a, w32);
                try emitBytes(buf, &pos, &.{ 0x9c, 0x59 }); // pushfq; pop rcx
                try emitMaterializeNzcv(buf, &pos);
            },
            .ands_r => {
                if (o.d != 0 or o.e != 0 or (o.imm != std.math.maxInt(u64) and !(o.g & 8 != 0 and o.imm == 0xffff_ffff))) return error.UnsupportedOp;
                const w32 = o.g & 8 != 0;
                try emitLoad(buf, &pos, o.b, w32);
                try emitLoadCxDx(buf, &pos, o.c, false);
                if ((o.g >> 2) & 1 != 0) try emitBytes(buf, &pos, &.{ 0x48, 0xf7, 0xd1 }); // not rcx
                if (w32) {
                    try emitBytes(buf, &pos, &.{ 0x21, 0xc8 }); // and eax, ecx
                } else {
                    try emitBytes(buf, &pos, &.{ 0x48, 0x21, 0xc8 }); // and rax, rcx
                }
                if ((o.g >> 1) & 1 != 0) try emitStore(buf, &pos, o.a, w32);
                try emitBytes(buf, &pos, &.{ 0x9c, 0x59 }); // pushfq; pop rcx
                try emitMaterializeNzcv(buf, &pos);
            },
            .ldr8_i, .ldr16_i, .ldr32_i, .ldr64_i => {
                const width: u8 = switch (o.h) {
                    .ldr8_i => 1,
                    .ldr16_i => 2,
                    .ldr32_i => 4,
                    else => 8,
                };
                try emitAddrRax(buf, &pos, o.b, o.imm);
                try emitLoadMemRax(buf, &pos, width, o.d, o.g & 1);
                if (o.a != ops.zr) try emitStore(buf, &pos, o.a, false);
            },
            .str8_i, .str16_i, .str32_i, .str64_i => {
                const width: u8 = switch (o.h) {
                    .str8_i => 1,
                    .str16_i => 2,
                    .str32_i => 4,
                    else => 8,
                };
                try emitLoadCxDx(buf, &pos, o.a, true); // rdx = data
                try emitAddrRax(buf, &pos, o.b, o.imm);
                switch (width) {
                    1 => try emitBytes(buf, &pos, &.{ 0x88, 0x14, 0x30 }),
                    2 => try emitBytes(buf, &pos, &.{ 0x66, 0x89, 0x14, 0x30 }),
                    4 => try emitBytes(buf, &pos, &.{ 0x89, 0x14, 0x30 }),
                    else => try emitBytes(buf, &pos, &.{ 0x48, 0x89, 0x14, 0x30 }),
                }
            },
            .ldp32, .ldp64 => {
                const width: u8 = if (o.h == .ldp32) 4 else 8;
                try emitAddrRax(buf, &pos, o.b, o.imm);
                const disp: u32 = width;
                if (width == 4 and o.d == 32) { // LDPSW: sign-extend both
                    try emitBytes(buf, &pos, &.{ 0x48, 0x63, 0x0c, 0x30 });
                    try emitBytes(buf, &pos, &.{ 0x48, 0x63, 0x94, 0x30 });
                    try emitBytes(buf, &pos, std.mem.asBytes(&disp));
                } else if (width == 4) {
                    try emitBytes(buf, &pos, &.{ 0x8b, 0x0c, 0x30 });
                    try emitBytes(buf, &pos, &.{ 0x8b, 0x94, 0x30 });
                    try emitBytes(buf, &pos, std.mem.asBytes(&disp));
                } else {
                    try emitBytes(buf, &pos, &.{ 0x48, 0x8b, 0x0c, 0x30 });
                    try emitBytes(buf, &pos, &.{ 0x48, 0x8b, 0x94, 0x30 });
                    try emitBytes(buf, &pos, std.mem.asBytes(&disp));
                }
                if (o.a != ops.zr) {
                    try emitBytes(buf, &pos, &.{ 0x48, 0x89, 0x8f });
                    try emitDisp32(buf, &pos, o.a);
                }
                if (o.c != ops.zr) {
                    try emitBytes(buf, &pos, &.{ 0x48, 0x89, 0x97 });
                    try emitDisp32(buf, &pos, o.c);
                }
            },
            .stp32, .stp64 => {
                const width: u8 = if (o.h == .stp32) 4 else 8;
                try emitAddrRax(buf, &pos, o.b, o.imm);
                try emitLoadCxDx(buf, &pos, o.a, true); // rdx = Rt
                switch (width) {
                    4 => try emitBytes(buf, &pos, &.{ 0x89, 0x14, 0x30 }),
                    else => try emitBytes(buf, &pos, &.{ 0x48, 0x89, 0x14, 0x30 }),
                }
                try emitLoadCxDx(buf, &pos, o.c, false); // rcx = Rt2
                const disp: u32 = width;
                switch (width) {
                    4 => try emitBytes(buf, &pos, &.{ 0x89, 0x8c, 0x30 }),
                    else => try emitBytes(buf, &pos, &.{ 0x48, 0x89, 0x8c, 0x30 }),
                }
                try emitBytes(buf, &pos, std.mem.asBytes(&disp));
            },
            .b_f => {},
            .bl_f => {
                // x30 = (imm & ~0xfff) + (d:e) link offset (tier decode);
                // the next op is the call target, execution continues.
                const link = (o.imm & ~@as(u64, 0xfff)) +% (@as(u64, o.d) | (@as(u64, o.e) << 8));
                try emitMovabsRax(buf, &pos, link);
                try emitStore(buf, &pos, 30, false);
            },
            .goto, .b => {
                // Exit 1 to imm (slot 32 = imm, opexec .goto/.b). Ops
                // after the ret are dead but still emitted.
                try emitExitImm(buf, &pos, o.imm, 1);
            },
            .bl => {
                // x30 = end_pc, then exit 1 to imm (opexec .bl).
                try emitMovabsRax(buf, &pos, end_pc);
                try emitStore(buf, &pos, 30, false);
                try emitExitImm(buf, &pos, o.imm, 1);
            },
            .br => {
                // slot 32 = slot b, exit 2 (opexec .br).
                try emitLoad(buf, &pos, o.b, false);
                try emitStore(buf, &pos, 32, false);
                try emitMovEaxImm(buf, &pos, 2);
                try emitByte(buf, &pos, 0xc3); // ret
            },
            .blr => {
                // Target read BEFORE the x30 write (BLR x30 jumps to the
                // old x30; opexec .blr): rax holds the target across the
                // x30 store (via rcx), then slot 32 = rax, exit 2.
                try emitLoad(buf, &pos, o.b, false); // rax = target
                try emitMovabsRcx(buf, &pos, end_pc);
                try emitBytes(buf, &pos, &.{ 0x48, 0x89, 0x8f }); // mov [rdi+30*8], rcx
                try emitDisp32(buf, &pos, 30);
                try emitStore(buf, &pos, 32, false); // mov [rdi+32*8], rax
                try emitMovEaxImm(buf, &pos, 2);
                try emitByte(buf, &pos, 0xc3); // ret
            },
            .bcond, .bcond_x => {
                // d:e = condMask (bit i = cond holds for NZCV idx i =
                // N<<3|Z<<2|C<<1|V, ops.zig condMask / opexec condTaken).
                const mask: u16 = @as(u16, o.d) | (@as(u16, o.e) << 8);
                if (mask == 0xffff) {
                    // AL and NV: taken unconditionally (condMask all ones).
                    try emitExitImm(buf, &pos, o.imm, 1);
                } else {
                    // edx = slot33 low32 >> 28 (idx 0..15); CF = mask bit idx.
                    try emitBytes(buf, &pos, &.{ 0x8b, 0x97 }); // mov edx, [rdi+33*8]
                    try emitDisp32(buf, &pos, 33);
                    try emitBytes(buf, &pos, &.{ 0xc1, 0xea, 0x1c }); // shr edx, 28
                    try emitBytes(buf, &pos, &.{0xb9}); // mov ecx, mask (zero-extends)
                    const m32: u32 = mask;
                    try emitBytes(buf, &pos, std.mem.asBytes(&m32));
                    try emitBytes(buf, &pos, &.{ 0x48, 0x0f, 0xa3, 0xd1 }); // bt rcx, rdx
                    const rel_pos = try emitJccRel32(buf, &pos, 0x82); // jb taken (CF=1)
                    try addPatch(&patches, &npatch, rel_pos, o.imm);
                    // Side exit (_x): not taken continues inline. Terminator:
                    // not taken exits 0 with slot 32 = end_pc (opexec .done).
                    if (o.h == .bcond) try emitExitImm(buf, &pos, end_pc, 0);
                }
            },
            .cbz, .cbz_x => {
                // a = reg slot, e = 32 for W (test low32) else 0 (X),
                // d != 0 inverts (CBNZ). Taken iff masked a == 0, xor d.
                if (o.e != 0 and o.e != 32) return error.UnsupportedOp;
                if (o.e == 32) {
                    try emitBytes(buf, &pos, &.{ 0x83, 0xbf }); // cmp dword [rdi+a*8], 0
                } else {
                    try emitBytes(buf, &pos, &.{ 0x48, 0x83, 0xbf }); // cmp qword [rdi+a*8], 0
                }
                try emitDisp32(buf, &pos, o.a);
                try emitByte(buf, &pos, 0);
                const rel_pos = try emitJccRel32(buf, &pos, if (o.d != 0) @as(u8, 0x85) else 0x84); // jne/je taken
                try addPatch(&patches, &npatch, rel_pos, o.imm);
                if (o.h == .cbz) try emitExitImm(buf, &pos, end_pc, 0);
            },
            .tbz, .tbz_x => {
                // a = reg slot, d = bit number (0..63), e = bit value
                // taken on (TBZ 0, TBNZ 1; opexec: bit d of a == e).
                if (o.d >= 64 or o.e > 1) return error.UnsupportedOp;
                try emitLoad(buf, &pos, o.a, false); // rax = [slot a]
                try emitBytes(buf, &pos, &.{ 0x48, 0x0f, 0xba, 0xe0, o.d }); // bt rax, d -> CF=bit
                const rel_pos = try emitJccRel32(buf, &pos, if (o.e != 0) @as(u8, 0x82) else 0x83); // jb/jae taken
                try addPatch(&patches, &npatch, rel_pos, o.imm);
                if (o.h == .tbz) try emitExitImm(buf, &pos, end_pc, 0);
            },
            else => return error.UnsupportedOp,
        }
    }
    try emitBytes(buf, &pos, &.{ 0x31, 0xc0 }); // xor eax, eax (exit 0 fallthrough)
    try emitByte(buf, &pos, 0xc3); // ret
    // Taken-exit stubs for conditional branches (cold, after main ret).
    for (patches[0..npatch]) |p| {
        const rel: i32 = @intCast(@as(i64, @intCast(pos)) - (@as(i64, @intCast(p.rel_pos)) + 4));
        std.mem.writeInt(u32, buf[p.rel_pos..][0..4], @bitCast(rel), .little);
        try emitExitImm(buf, &pos, p.imm, 1);
    }
    return pos;
}
