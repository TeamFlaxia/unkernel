// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// kwemu benchmarks (A64): runs each benchmark guest on the native and wasm64
// harness and prints a guest-MIPS table. Each mode runs kw_run (the
// decoded-op tier); --ref adds the same harness with the reference
// interpreter (kw_debug_run_ref) as a column, the "before" of the tier.
// usage: node test/kwemu-bench.mjs [zig-out prefix] [--reps N] [--median] [--only name,name]
//        [--wasm-only|--native-only] [--ref] [--jit] [--stats]
// --jit adds one column per JIT host (wasm64+jit, wasm64+jit/nosimd,
// wasm64+jit/v2, wasm64+jit/v2thr, wasm32+jit/mem32); a missing harness module
// skips its columns. mem32 lowers the JIT harness with wasm-opt ($WASM_OPT or
// vendor/toolchain/binaryen/bin/wasm-opt), as a64-test.mjs does.
// (sieve+fib = test/guest/a64/bench.c; mem/fib/fp/sha/interp = test/guest/kbench.c)
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { existsSync } from "node:fs";
import { spawnSync } from "node:child_process";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createJitHost } from "./kwemu-jit-host.mjs";

const argv = process.argv.slice(2);
const prefix = resolve(argv.find((a, i) => !a.startsWith("--") && !(argv[i - 1] ?? "").match(/^--(reps|only)$/)) ?? "zig-out");
const opt = (name, def) => {
  const i = argv.indexOf(name);
  return i >= 0 ? argv[i + 1] : def;
};
const reps = Number(opt("--reps", "3"));
// --median: report the median of the reps instead of the best
const median = argv.includes("--median");
const only = opt("--only", "")?.split(",").filter(Boolean);
const withRef = argv.includes("--ref");
// --jit: adds the JIT-family columns (one per host option set below); wasm64 alone is the decoded tier
const withJit = argv.includes("--jit");
// --stats: print the harness's counters (from a -Dkwemu-stats build) per run
const showStats = argv.includes("--stats");
const guestDir = join(prefix, "guest", "a64");
const dec = new TextDecoder();
// The harness modules: the plain one (decoded tier), the wasm64 JIT harness and
// the wasm32 JIT harness (mem32). A missing or unbuildable module skips its columns.
const compileModule = async (name) => {
  try { return await WebAssembly.compile(await readFile(join(prefix, "bin", name))); }
  catch { return null; }
};
const baseModule = await compileModule("kwemu-harness.wasm");
if (!baseModule) throw new Error(`missing ${join(prefix, "bin", "kwemu-harness.wasm")} (run zig build)`);
const jitPath = join(prefix, "bin", "kwemu-harness-jit.wasm");
const jitModule = withJit ? await compileModule("kwemu-harness-jit.wasm") : null;

/** The JIT harness lowered to memory32/table32 with Binaryen, as the kernel is (a64-test.mjs). */
async function lowerMem32() {
  const wasmOpt = process.env.WASM_OPT ?? fileURLToPath(new URL("../vendor/toolchain/binaryen/bin/wasm-opt", import.meta.url));
  if (!existsSync(wasmOpt)) {
    console.error(`skip wasm32+jit/mem32: ${wasmOpt} not found (set WASM_OPT)`);
    return null;
  }
  const dir = await mkdtemp(join(tmpdir(), "kwemu-jit32-"));
  try {
    const out = join(dir, "kwemu-harness-jit32.wasm");
    const p = spawnSync(wasmOpt, ["-g", "--enable-memory64", "--enable-bulk-memory", "--enable-sign-ext",
      "--enable-nontrapping-float-to-int", "--enable-mutable-globals", "--enable-threads", "--memory64-lowering",
      "--table64-lowering", jitPath, "-o", out], { encoding: "utf8" });
    if (p.status !== 0) {
      console.error(`skip wasm32+jit/mem32: wasm-opt failed: ${p.stderr.trim()}`);
      return null;
    }
    return await WebAssembly.compile(await readFile(out));
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
}
const jit32Module = withJit && jitModule ? await lowerMem32() : null;

async function runWasm(elf, args, { module = baseModule, jitOpts = null, ref = false } = {}) {
  let out = "", err = "", mem;
  // A module built with -Dkwemu-jit imports the host even when no JIT is wanted:
  // instantiate it with a host that never compiles (as a64-test.mjs does).
  const jit = jitOpts ? createJitHost(jitOpts) : WebAssembly.Module.imports(module).some((i) => i.module === "unkernel") ? createJitHost({ available: false }) : null;
  const imports = {
    env: {
      host_write: (fd, ptr, len) => {
        const s = dec.decode(new Uint8Array(mem.buffer, Number(ptr), Number(len)));
        if (fd === 2) err += s; else out += s;
      },
      host_now_ns: () => Number(process.hrtime.bigint()),
    },
  };
  if (jit) imports.unkernel = jit.imports;
  const inst = await WebAssembly.instantiate(module, imports);
  const ex = inst.exports;
  jit?.attach(ex);
  mem = ex.memory;
  const image = await readFile(elf);
  const argBytes = new TextEncoder().encode(args.join("\0") + "\0");
  const total = image.length + argBytes.length;
  const ptr = Number(ex.kwh_buf(BigInt(total)));
  new Uint8Array(mem.buffer, ptr, total).set(image);
  new Uint8Array(mem.buffer, ptr + image.length, argBytes.length).set(argBytes);
  const status = ex.kwh_run(BigInt(image.length), BigInt(argBytes.length), ref ? 5 : 1);
  if (jit?.stats.errors.length) {
    err += jit.stats.errors.map((e) => `jit host: ${e}\n`).join("");
    return { status: -1, out, err };
  }
  if (showStats) console.error(err);
  if (jit?.stats.compiles) err += `\njit: ${jit.stats.compiles} compiled, ${(jit.stats.bytes / 1024).toFixed(0)} KiB, ${(Number(jit.stats.compileNs) / 1e6).toFixed(0)} ms`;
  return { status, out, err };
}

function runNative(elf, args, ref) {
  const p = spawnSync(join(prefix, "bin", "kwemu-harness"), ["--stats", ...(ref ? ["--ref"] : []), elf, ...args.slice(1)], { encoding: "utf8" });
  return { status: p.status, out: p.stdout, err: p.stderr };
}

const cases = [
  { name: "sieve+fib", guest: "bench", args: ["2000000", "3", "27"] },
  { name: "mem", guest: "kbench", args: ["mem"] },
  { name: "fib", guest: "kbench", args: ["fib"] },
  { name: "fp", guest: "kbench", args: ["fp"] },
  { name: "sha", guest: "kbench", args: ["sha"] },
  { name: "interp", guest: "kbench", args: ["interp"] },
].filter((c) => !only?.length || only.includes(c.name));

const modes = [];
const wantNative = !argv.includes("--wasm-only");
const wantWasm = !argv.includes("--native-only");
if (wantNative) {
  if (withRef) modes.push(["native ref", (elf, args) => runNative(elf, args, true)]);
  modes.push(["native", (elf, args) => runNative(elf, args, false)]);
}
if (wantWasm) {
  if (withRef) modes.push(["wasm64 ref", (elf, args) => runWasm(elf, args, { ref: true })]);
  modes.push(["wasm64", (elf, args) => runWasm(elf, args)]);
  if (withJit) {
    // The JIT hosts of test/a64-test.mjs, one column per option set. The options
    // are the caps the KWEMU_JIT_* variables select (SIMD=0, V2=1, CHAIN=1);
    // mem32 is the wasm32 module's caps bit 1.
    const jitModes = [
      ["wasm64+jit", { eager: true }],
      ["wasm64+jit/nosimd", { eager: true, simd: false }],
      ["wasm64+jit/v2", { eager: true, v2: true, chain: true }],
      ["wasm64+jit/v2thr", { v2: true, chain: true }],
    ];
    if (jitModule) for (const [name, opts] of jitModes) modes.push([name, (elf, args) => runWasm(elf, args, { module: jitModule, jitOpts: opts })]);
    else console.error(`skip ${jitModes.map(([n]) => n).join(", ")}: no ${jitPath}`);
    // mem32 is the wasm64 JIT harness lowered with wasm-opt (lowerMem32 above).
    if (jit32Module) modes.push(["wasm32+jit/mem32", (elf, args) => runWasm(elf, args, { module: jit32Module, jitOpts: { eager: true, mem32: true } })]);
  }
}

console.log(`| benchmark | Minsns | ${modes.map(([m]) => `${m} MIPS`).join(" | ")} | checksum |`);
console.log(`| --- | ---: | ${modes.map(() => "---:").join(" | ")} | --- |`);
let failed = 0;
for (const c of cases) {
  const elf = join(guestDir, `${c.guest}.elf`);
  const cols = [];
  let insns = "", sum = "";
  for (const [, run] of modes) {
    let best = 0;
    const all = [];
    for (let i = 0; i < reps; i++) {
      const r = await run(elf, [c.guest, ...c.args]);
      const m = /instret=(\d+) .*MIPS=([\d.]+)/.exec(r.err);
      if (r.status !== 0 || !m) {
        failed++;
        console.error(`FAIL ${c.name}: status ${r.status}\n${r.out}\n${r.err}`);
        break;
      }
      insns = (Number(m[1]) / 1e6).toFixed(1);
      const s = r.out.trim().split("\n").pop();
      if (sum && sum !== s) { failed++; console.error(`checksum mismatch ${c.name}: ${sum} vs ${s}`); }
      sum = s;
      best = Math.max(best, Number(m[2]));
      all.push(Number(m[2]));
    }
    all.sort((a, b) => a - b);
    cols.push((median && all.length ? all[(all.length - 1) >> 1] : best).toFixed(1));
  }
  console.log(`| ${c.name} | ${insns} | ${cols.join(" | ")} | ${sum} |`);
}
if (failed) process.exit(1);
