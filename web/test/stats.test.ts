// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The resource sampler's pure part (src/stats.ts parseSample(), derive())
// under plain Node: the CPU figure from two reads of the guest's /proc/stat,
// and the guest's WASI programs counted into it (the host's wasm engine runs
// them in workers of their own, so the guest's /proc/stat sees kwwasi
// asleep while its program computes).
//
//   node --test web/test/stats.test.ts

import { test } from "node:test";
import assert from "node:assert/strict";

// stats.ts reads window.KW at import (kw.ts); its pure functions need none of it.
(globalThis as { window?: unknown }).window ??= { KW: { config: {} } };
const { derive, parseSample } = await import("../src/stats.ts");

/** A light sample's /proc/stat and uptime: each CPU's busy (user) and idle jiffies. */
const read = (uptime: number, cpus: [busy: number, idle: number][]) => {
	const sum = cpus.reduce((a, [b, i]) => [a[0]! + b, a[1]! + i], [0, 0]);
	const line = (name: string, [b, i]: number[]) => `${name} ${b} 0 0 ${i} 0 0 0 0 0 0`;
	return parseSample(["@stat", line("cpu", sum), ...cpus.map((c, n) => line(`cpu${n}`, c)), "@up", `${uptime} 0`].join("\n"));
};

test("the guest's CPUs: the busy share of their jiffies", () => {
	const d = derive(read(10, [[100, 900], [100, 900]]), read(12, [[200, 1000], [100, 1100]]), 2);
	assert.equal(d.cpu, 0.25);
	assert.deepEqual(d.cpus, [0.5, 0]);
	assert.equal(d.wasi, null);
});

test("a WASI program computing on an idle guest counts as one CPU's worth of time", () => {
	// Two idle CPUs, one program computing all along: half the machine.
	const idle2 = derive(read(10, [[100, 900], [100, 900]]), read(12, [[100, 1100], [100, 1100]]), 2, 1);
	assert.equal(idle2.cpu, 0.5);
	assert.equal(idle2.wasi, 1);
	assert.deepEqual(idle2.cpus, [0, 0], "each guest CPU's own share is left as the guest counts it");
	// One CPU: all of it.
	assert.equal(derive(read(10, [[100, 900]]), read(12, [[100, 1100]]), 2, 1).cpu, 1);
});

test("WASI programs add to the guest's own busy time, and the share stays at most 1", () => {
	const prev = read(10, [[100, 900]]), cur = read(12, [[150, 1050]]);
	assert.equal(derive(prev, cur, 2, 0.5).cpu, 0.75);
	assert.equal(derive(prev, cur, 2, 3).cpu, 1);
	assert.equal(derive(prev, cur, 2, 0).cpu, 0.25);
	assert.equal(derive(prev, cur, 2, 0).wasi, 0);
});

test("no CPU figure without an earlier read, WASI programs or not", () => {
	const d = derive(null, read(12, [[100, 1100]]), 0, 1);
	assert.equal(d.cpu, null);
	assert.equal(d.wasi, null);
});
