#!/usr/bin/env node
// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// Run gl/wasm/test/bench.html in headless Chromium: the per-draw cost of the
// base-vertex emulation (kw_gl.js shifted()) of two builds of the wasm
// renderer, interleaved, printed as JSON; exit 0 when both ran, 1 otherwise,
// 2 when it could not run (no build, no browser, timeout).
//
//   node gl/wasm/test/bench.mjs --a DIR --b DIR [--draws N] [--rounds N]
//        [--browser BIN] [--timeout S]
//
//   --a DIR, --b DIR  the builds to compare (each with virgl.mjs and
//                     virgl.wasm): A is usually the old build, B the new
//   --draws N         draws per run (default 2000)
//   --rounds N        interleaved runs, of which the median (default 9)
//
// A small HTTP server on 127.0.0.1 serves the page (/test/), A (/a/) and B
// (/b/): module scripts and wasm do not load from file:// URLs.
import { spawn } from 'node:child_process';
import { createServer } from 'node:http';
import { readFile } from 'node:fs/promises';
import { existsSync, mkdtempSync } from 'node:fs';
import { dirname, join, normalize, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));
const args = process.argv.slice(2);
const opt = (name, dflt) => {
  const i = args.indexOf(name);
  return i >= 0 ? args[i + 1] : dflt;
};
const aDir = resolve(opt('--a', ''));
const bDir = resolve(opt('--b', ''));
const browser = opt('--browser', process.env.CHROMIUM || 'chromium-headless');
const timeout = Number(opt('--timeout', '300')) * 1000;
const draws = opt('--draws', '2000');
const rounds = opt('--rounds', '9');

for (const dir of [aDir, bDir]) {
  if (!existsSync(join(dir, 'virgl.mjs'))) {
    console.error(`no build in ${dir} (run gl/wasm/build.sh)`);
    process.exit(2);
  }
}

const types = { '.html': 'text/html', '.mjs': 'text/javascript', '.js': 'text/javascript', '.wasm': 'application/wasm' };
let resolveResult;
const result = new Promise((r) => { resolveResult = r; });

const server = createServer(async (req, res) => {
  const url = new URL(req.url, 'http://x');
  if (req.method === 'POST' && url.pathname === '/result') {
    let body = '';
    for await (const chunk of req) body += chunk;
    res.end('ok');
    resolveResult(body);
    return;
  }
  const map = [['/test/', here], ['/a/', aDir], ['/b/', bDir]];
  for (const [prefix, dir] of map) {
    if (!url.pathname.startsWith(prefix)) continue;
    const rel = normalize(decodeURIComponent(url.pathname.slice(prefix.length)) || 'index.html');
    if (rel.startsWith('..')) break;
    try {
      const data = await readFile(join(dir, rel));
      const ext = rel.slice(rel.lastIndexOf('.'));
      res.writeHead(200, { 'content-type': types[ext] || 'application/octet-stream', 'cache-control': 'no-store' });
      res.end(data);
    } catch {
      break;
    }
    return;
  }
  res.writeHead(404);
  res.end();
});
await new Promise((r) => server.listen(0, '127.0.0.1', r));
const url = `http://127.0.0.1:${server.address().port}/test/bench.html?a=/a/virgl.mjs&b=/b/virgl.mjs&draws=${draws}&rounds=${rounds}`;
console.log(`== ${url}\n   A ${aDir}\n   B ${bDir}`);

// A session bus address inherited from the desktop can make headless Chrome
// hang on its first http(s) navigation (the page never commits, with no
// console output); the test browser has no use for it.
const env = { ...process.env };
delete env.DBUS_SESSION_BUS_ADDRESS;
const chrome = spawn(browser, [
  '--no-sandbox', '--headless', '--use-angle=swiftshader', '--enable-unsafe-swiftshader',
  '--no-first-run', '--disable-gpu-sandbox', `--user-data-dir=${mkdtempSync('/tmp/kwgl-bench.')}`,
  url,
], { stdio: ['ignore', 'ignore', 'pipe'], env });
let chromeErr = '';
chrome.stderr.on('data', (d) => { chromeErr += d; });
const exited = new Promise((r) => chrome.on('exit', () => r(null)));
chrome.on('error', (e) => {
  console.error(`cannot run ${browser}: ${e.message}`);
  process.exit(2);
});

const timer = new Promise((r) => setTimeout(() => r(null), timeout));
const body = await Promise.race([result, timer, exited]);
chrome.kill('SIGKILL');
server.close();
if (body === null) {
  console.error(`no result from the page within ${timeout / 1000} s (or the browser exited)`);
  console.error(chromeErr);
  process.exit(2);
}
const res = JSON.parse(body);
console.log(JSON.stringify(res, null, 2));
process.exit(res.ok ? 0 : 1);
