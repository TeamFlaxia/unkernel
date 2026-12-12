// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// Snapshot memory: restoreSnapshotMemory() into a fresh instance's memory
// (without a kernel), newSnapshotMemory(), and the byte encoding.
import test from "node:test";
import assert from "node:assert/strict";
import { decodeSnapshot, encodeSnapshot, newSnapshotMemory, restoreSnapshotMemory, type KernelSnapshot } from "../js/core/snapshot.ts";

const CHUNK = 65536;

test("restoreSnapshotMemory: a zero chunk of the snapshot clears a data segment the instance applied", () => {
	// Instantiation applied data segments below _end; the snapshot left those pages free.
	const dst = new Uint8Array(4 * CHUNK);
	dst.fill(0xaa, 0, 2 * CHUNK);
	const src = new Uint8Array(4 * CHUNK);
	restoreSnapshotMemory(dst, src, 2 * CHUNK);
	assert.ok(dst.every((b) => b === 0), "the applied data segments are cleared");
});

test("restoreSnapshotMemory: a destination map from an earlier restore skips its empty chunks and still clears its data", () => {
	const dst = new Uint8Array(3 * CHUNK);
	const first = new Uint8Array(3 * CHUNK);
	first.fill(7, 0, CHUNK);
	restoreSnapshotMemory(dst, first, 0);
	assert.equal(dst[0], 7, "the chunk the snapshot used is copied");
	const empty = new Uint8Array(3 * CHUNK);
	restoreSnapshotMemory(dst, empty, 0);
	assert.ok(dst.every((b) => b === 0), "the chunk an earlier restore filled is cleared, the others left alone");
});

test("restoreSnapshotMemory: chunks above dstUsedEnd are known zero, and a new memory is left untouched", () => {
	const src = new Uint8Array(2 * CHUNK);
	src[CHUNK] = 1;
	const dst = newSnapshotMemory(2 * CHUNK);
	restoreSnapshotMemory(dst, src, 0);
	assert.equal(dst[CHUNK], 1, "the snapshot's chunk is copied");
	assert.equal(dst[0], 0, "the zeroed destination keeps its first chunk untouched");
});

test("newSnapshotMemory: zeroed, of the size asked for", () => {
	const m = newSnapshotMemory(CHUNK + 1);
	assert.equal(m.byteLength, CHUNK + 1);
	assert.ok(m.every((b) => b === 0));
});

test("encode/decode: the snapshot's memory crosses unchanged, and restores into a fresh machine's", () => {
	const memory = new Uint8Array(4 * CHUNK);
	memory.fill(0x5a, CHUNK, CHUNK + 64);
	memory.fill(0x33, 3 * CHUNK + 100, 3 * CHUNK + 200);
	const snap: KernelSnapshot = {
		version: 1, fingerprint: "test-fingerprint", memory64: false, memory, monotonicMs: 12345, consoleSize: (24 << 16) | 80,
		input: new Uint8Array([1, 2, 3]), disks: [], devices: {},
	};
	const decoded = decodeSnapshot(encodeSnapshot(snap));
	assert.equal(decoded.memory.byteLength, memory.byteLength);
	assert.deepEqual(decoded.memory, memory, "the decoded memory is the encoded one");
	const dst = new Uint8Array(4 * CHUNK);
	restoreSnapshotMemory(dst, decoded.memory, 0);
	assert.deepEqual(dst, memory, "and restores into a fresh instance's memory");
});
