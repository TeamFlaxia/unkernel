// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// A/B two builds of kwemu with separate, interleaved runs. The same binary
// swings 10-20% between processes (a64/performance.md, Measuring), so the
// medians of reps inside one process do not resolve a few percent: this runs
// each prefix once per round, in separate processes, alternating the order,
// and reports the median of the rounds per side.
//
//   node test/jit-ab.mjs A_PREFIX B_PREFIX [--rounds N] [--reps N] [--only names]
//
// Build the prefixes first, e.g.:
//   zig build -Dkwemu-jit=true --prefix zig-out-a
//   zig build -Dkwemu-jit=true --prefix zig-out-b
import { spawnSync } from "node:child_process";

const argv = process.argv.slice(2);
const opt = (name, def) => {
	const i = argv.indexOf(name);
	return i >= 0 ? argv[i + 1] : def;
};
const prefixes = argv.filter((a, i) => !a.startsWith("--") && !["--rounds", "--reps", "--only"].includes(argv[i - 1] ?? ""));
if (prefixes.length !== 2) {
	console.error("usage: node test/jit-ab.mjs A_PREFIX B_PREFIX [--rounds N] [--reps N] [--only names]");
	process.exit(2);
}
const rounds = Number(opt("--rounds", "5"));
const reps = opt("--reps", "3");
const only = opt("--only", "");
const [a, b] = prefixes;

/** One run of a prefix: case -> MIPS. */
function run(prefix) {
	const args = ["test/kwemu-bench.mjs", prefix, "--wasm-only", "--jit", "--reps", reps, "--median"];
	if (only) args.push("--only", only);
	const p = spawnSync(process.execPath, args, { encoding: "utf8" });
	if (p.status !== 0) {
		process.stderr.write(p.stderr || "");
		throw new Error(`${prefix}: kwemu-bench exited ${p.status}`);
	}
	const out = new Map();
	for (const line of p.stdout.split("\n")) {
		const m = /^\| ([^|]+?) \| [\d.]+ \| ([\d.]+) \|/.exec(line);
		if (m && m[1] !== "benchmark") out.set(m[1].trim(), Number(m[2]));
	}
	return out;
}

const median = (xs) => {
	const s = [...xs].sort((x, y) => x - y);
	return s.length % 2 ? s[(s.length - 1) / 2] : (s[s.length / 2 - 1] + s[s.length / 2]) / 2;
};

const samples = { a: new Map(), b: new Map() };
for (let round = 0; round < rounds; round++) {
	// Alternate the order, so a drift of the host's load hits both sides alike.
	const order = round % 2 ? [["b", b], ["a", a]] : [["a", a], ["b", b]];
	for (const [side, prefix] of order) {
		for (const [name, mips] of run(prefix)) {
			if (!samples[side].has(name)) samples[side].set(name, []);
			samples[side].get(name).push(mips);
		}
	}
}

const cases = [...samples.a.keys()].filter((name) => samples.b.has(name));
const fmt = (x) => x.toFixed(1);
console.log(`| benchmark | A MIPS | B MIPS | B vs A |`);
console.log(`| --- | ---: | ---: | ---: |`);
for (const name of cases) {
	const ma = median(samples.a.get(name)), mb = median(samples.b.get(name));
	console.log(`| ${name} | ${fmt(ma)} | ${fmt(mb)} | ${(((mb - ma) / ma) * 100).toFixed(1)}% |`);
}
console.log(`${rounds} interleaved rounds of ${reps} reps each, medians per side.`);
