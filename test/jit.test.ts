// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The JIT host's capabilities (js/core/jit.ts), without a kernel.
//
//   node --test test/jit.test.ts
import test from "node:test";
import assert from "node:assert/strict";
import { JitHost } from "../js/core/jit.ts";

const CAP_SHARED = 8;

function capsOf(memory: WebAssembly.Memory): number {
	const jit = new JitHost({ memory: () => memory, memory64: () => false });
	jit.attach({ __indirect_function_table: new WebAssembly.Table({ element: "anyfunc", initial: 1 }) });
	return jit.caps();
}

test("caps: a shared memory is shared also where the page hides SharedArrayBuffer (not cross-origin isolated)", () => {
	const g = globalThis as { SharedArrayBuffer?: SharedArrayBufferConstructor };
	const sab = g.SharedArrayBuffer;
	const shared = new WebAssembly.Memory({ initial: 1, maximum: 1, shared: true });
	const plain = new WebAssembly.Memory({ initial: 1, maximum: 1 });
	assert.equal(capsOf(shared) & CAP_SHARED, CAP_SHARED);
	assert.equal(capsOf(plain) & CAP_SHARED, 0);
	delete g.SharedArrayBuffer;
	try {
		assert.equal(capsOf(shared) & CAP_SHARED, CAP_SHARED, "JIT modules must import the memory as shared");
		assert.equal(capsOf(plain) & CAP_SHARED, 0);
	} finally {
		g.SharedArrayBuffer = sab;
	}
});

test("nudges: detached at once, except in SpiderMonkey (Firefox), whose collection would keep a detached one", () => {
	const g = globalThis as { ArrayBuffer: unknown };
	const RealArrayBuffer = ArrayBuffer;
	const nav = Object.getOwnPropertyDescriptor(globalThis, "navigator");
	const made: number[] = [];
	let detached = 0;
	// Record the prompts instead of allocating them.
	g.ArrayBuffer = class {
		constructor(n: number) {
			made.push(n);
		}
		transfer(): void {
			detached++;
		}
	};
	// Not attached: every compile prompts (retainedNudge 0) and then fails.
	const prompt = (): void => {
		const jit = new JitHost({ memory: () => new WebAssembly.Memory({ initial: 1 }), memory64: () => false, retainedNudge: 0 });
		jit.compile(0, 0, 1);
		jit.compile(0, 0, 1);
		assert.equal(jit.stats.gcNudges, 2);
	};
	try {
		prompt();
		assert.deepEqual([made.length, detached], [2, 2], "detached here");
		Object.defineProperty(globalThis, "navigator", {
			value: { userAgent: "Mozilla/5.0 (X11; Linux x86_64; rv:164.0) Gecko/20100101 Firefox/164.0" },
			configurable: true,
		});
		prompt();
		assert.deepEqual([made.length, detached], [4, 2], "not detached in Firefox");
		assert.deepEqual(made, Array(4).fill(64 * 2 ** 20));
	} finally {
		g.ArrayBuffer = RealArrayBuffer;
		if (nav) Object.defineProperty(globalThis, "navigator", nav);
		else delete (globalThis as { navigator?: unknown }).navigator;
	}
});

/** The prompt sizes of `count` compiles, the engine collecting nothing. */
function nudgeSizes(firefox: boolean, count: number): number[] {
	const g = globalThis as { ArrayBuffer: unknown };
	const RealArrayBuffer = ArrayBuffer;
	const nav = Object.getOwnPropertyDescriptor(globalThis, "navigator");
	const made: number[] = [];
	g.ArrayBuffer = class {
		constructor(n: number) {
			made.push(n);
		}
		transfer(): void {}
	};
	try {
		if (firefox) {
			Object.defineProperty(globalThis, "navigator", {
				value: { userAgent: "Mozilla/5.0 (X11; Linux x86_64; rv:164.0) Gecko/20100101 Firefox/164.0" },
				configurable: true,
			});
		}
		// Not attached: every compile prompts (retainedNudge 0) and then fails.
		const jit = new JitHost({
			memory: () => new WebAssembly.Memory({ initial: 1 }), memory64: () => false, retainedNudge: 0, nudgePatienceMs: 0,
		});
		for (let i = 0; i < count; i++) jit.compile(0, 0, 1);
		return made;
	} finally {
		g.ArrayBuffer = RealArrayBuffer;
		if (nav) Object.defineProperty(globalThis, "navigator", nav);
		else delete (globalThis as { navigator?: unknown }).navigator;
	}
}

test("nudges: the prompt size doubles while the engine collects nothing", () => {
	assert.deepEqual(nudgeSizes(false, 3), [64 << 20, 128 << 20, 256 << 20]);
});

test("nudges: SpiderMonkey prompt growth is capped at 512 MiB", () => {
	const mib = 1 << 20;
	assert.deepEqual(nudgeSizes(true, 7), [64 * mib, 128 * mib, 256 * mib, 512 * mib, 512 * mib, 512 * mib, 512 * mib]);
});

test("nudges: an observed collection resets the prompt size to its start", () => {
	const g = globalThis as { ArrayBuffer: unknown };
	const RealArrayBuffer = ArrayBuffer;
	const made: number[] = [];
	g.ArrayBuffer = class {
		constructor(n: number) {
			made.push(n);
		}
		transfer(): void {}
	};
	try {
		const jit = new JitHost({
			memory: () => new WebAssembly.Memory({ initial: 1 }), memory64: () => false, retainedNudge: 0, nudgePatienceMs: 0,
		});
		jit.compile(0, 0, 1);
		jit.compile(0, 0, 1);
		assert.deepEqual(made, [64 << 20, 128 << 20]);
		jit.stats.collected += 1;
		jit.compile(0, 0, 1);
		assert.equal(made.at(-1), 64 << 20);
	} finally {
		g.ArrayBuffer = RealArrayBuffer;
	}
});

test("nudges: detached prompts still reach 4 GiB", () => {
	const sizes = nudgeSizes(false, 9);
	assert.equal(sizes.at(-1), 2 ** 32);
	for (const s of sizes) {
		assert.equal(s % (64 << 20), 0);
		assert.equal(Math.log2(s / (64 << 20)) % 1, 0);
	}
});
test("compile: a refusal while the engine has not collected is busy (-2), not a failure", () => {
	const jit = new JitHost({ memory: () => new WebAssembly.Memory({ initial: 1 }), memory64: () => false, retainedLimit: 0 });
	assert.equal(jit.compile(0, 0, 1), -2, "kwemu keeps the block and retries it");
	assert.equal(jit.stats.failed, 0);
	assert.equal(jit.stats.refused, 1);
});

