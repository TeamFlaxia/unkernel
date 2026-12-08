// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
import test from "node:test";
import assert from "node:assert/strict";
import { desktopApp, desktopGroups, groupOf } from "../src/apps/desktop-apps.ts";
import type { DesktopEntry } from "../src/apps/desktop-file.ts";

const entry = (id: string, categories: string[], extra: Partial<DesktopEntry> = {}): DesktopEntry => ({
	id,
	path: `/usr/share/applications/${id}.desktop`,
	name: id,
	exec: id,
	argv: [id],
	terminal: false,
	categories,
	...extra,
});

test("desktop apps: the folder comes from the first known Category", () => {
	assert.equal(groupOf(entry("a", ["Network", "WebBrowser"])), "net");
	assert.equal(groupOf(entry("b", ["Development", "Utility"])), "dev");
	assert.equal(groupOf(entry("c", ["Game"])), "game");
	assert.equal(groupOf(entry("d", ["SomethingElse", "Graphics"])), "graphics");
	assert.equal(groupOf(entry("e", [])), "other");
});

test("desktop apps: an entry is a terminal app with its desktop entry", () => {
	const e = entry("firefox-esr", ["Network"], { terminal: false, startupWMClass: "firefox-esr", name: "Firefox ESR" });
	const a = desktopApp(e);
	assert.equal(a.id, "firefox-esr");
	assert.equal(a.title, "Firefox ESR");
	assert.equal(a.group, "net");
	assert.equal(a.kind, "terminal");
	assert.equal(a.desktop, e);
	assert.deepEqual(a.waylandIds, ["firefox-esr"]);
	assert.equal(a.terminal, undefined);
	assert.equal(desktopApp(entry("opencode", ["Development"], { terminal: true })).terminal, "tab");
});

test("desktop apps: groups in the launcher's order, empty ones dropped", () => {
	const groups = desktopGroups([
		entry("o", []),
		entry("g", ["Game"]),
		entry("n", ["Network"]),
		entry("n2", ["WebBrowser"]),
	]);
	assert.deepEqual(groups.map((g) => [g.id, g.apps.map((a) => a.id)]), [
		["net", ["n", "n2"]],
		["game", ["g"]],
		["other", ["o"]],
	]);
});
