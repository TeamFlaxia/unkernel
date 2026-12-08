// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The desktop core (src/core/) under plain Node, no DOM: the window
// manager (placement, cascade, focus and z-order, minimize, maximize, the
// close veto, compact mode, snapping, pointer drags, callbacks), commands
// and the keyboard dispatch, the app registry, and Dock pins.
//
//   node --test web/test/desktop.test.ts

import { describe, test } from "node:test";
import assert from "node:assert/strict";
import {
	DEFAULT_H, DEFAULT_W, MIN_W, comboLabel, createDesktop, createWindowManager, defineApp, defineGroup, createStore, matchCombo, memoryStorage, select, tileRect,
	type Command, type KeyInput, type ShortcutsOptions, type WindowSpec,
} from "../src/core/index.ts";
import type { KernelHandle } from "../../js/core/instance.ts";

type Spec = WindowSpec<string>;
const AREA = { w: 1600, h: 1000 };
const spec = (id: string, more: Partial<Spec> = {}): Spec => ({ id, meta: { id: "app", title: `App ${id}` }, content: `content of ${id}`, ...more });
function wmWithArea() {
	const wm = createWindowManager<Spec>();
	wm.setArea(AREA.w, AREA.h);
	return wm;
}

describe("window manager", () => {
	test("a window opened before the workspace has a size is placed once it has one, centered", () => {
		const wm = createWindowManager<Spec>();
		wm.open(spec("a"));
		assert.equal(wm.get("a")!.placed, false);
		wm.setArea(AREA.w, AREA.h);
		const a = wm.get("a")!;
		assert.equal(a.placed, true);
		assert.deepEqual({ x: a.x, y: a.y, w: a.w, h: a.h }, { x: (AREA.w - DEFAULT_W) / 2, y: (AREA.h - DEFAULT_H) / 2, w: DEFAULT_W, h: DEFAULT_H });
		assert.equal(a.title, "App a");
		assert.equal(a.appId, "app");
		assert.equal(a.frame, "normal");
		assert.equal(a.content, "content of a");
	});

	test("new windows cascade from the top one, wrap when they would not fit, and keep a position their spec gives", () => {
		const wm = wmWithArea();
		wm.open(spec("a"));
		wm.open(spec("b"));
		const a = wm.get("a")!, b = wm.get("b")!;
		assert.deepEqual([b.x, b.y], [a.x + 30, a.y + 30]);
		wm.open(spec("c", { x: 5, y: 7 }));
		assert.deepEqual([wm.get("c")!.x, wm.get("c")!.y], [5, 7]);
		// From c, at 5,7, cascading fits; from a window at the far corner it wraps.
		wm.open(spec("d", { x: AREA.w - 300, y: AREA.h - 200, w: 300, h: 200 }));
		wm.open(spec("e", { w: 300, h: 200 }));
		const k = 5 % 6; // the windows open, e among them
		assert.deepEqual([wm.get("e")!.x, wm.get("e")!.y], [24 + k * 30, 16 + k * 30]);
	});

	test("focus raises without reordering the windows; focus: false opens at the bottom", () => {
		const wm = wmWithArea();
		wm.open(spec("a"));
		wm.open(spec("b"));
		assert.equal(wm.focused(), "b");
		wm.focus("a");
		const s = wm.state$.get();
		assert.equal(s.focused, "a");
		assert.deepEqual(s.order, ["b", "a"]);
		assert.deepEqual(s.windows.map((w) => w.id), ["a", "b"]);
		wm.open(spec("c"), { focus: false });
		assert.equal(wm.focused(), "a");
		assert.deepEqual(wm.state$.get().order, ["c", "b", "a"]);
	});

	test("opening an open id updates its spec, keeps its geometry, and focuses it", () => {
		const wm = wmWithArea();
		wm.open(spec("a"));
		const { x, y } = wm.get("a")!;
		wm.open(spec("b"));
		wm.open(spec("a", { title: "Renamed", x: 1, y: 1 }));
		const a = wm.get("a")!;
		assert.equal(a.title, "Renamed");
		assert.deepEqual([a.x, a.y], [x, y]);
		assert.equal(wm.focused(), "a");
	});

	test("minimize hides it and passes the focus on; focus restores it", () => {
		const wm = wmWithArea();
		const log: string[] = [];
		wm.open(spec("a", { onFocus: () => log.push("a focus"), onBlur: () => log.push("a blur"), onVisible: (v) => log.push(`a ${v ? "shown" : "hidden"}`) }));
		wm.open(spec("b", { onFocus: () => log.push("b focus") }));
		log.length = 0;
		wm.focus("a");
		wm.minimize("a");
		assert.equal(wm.isVisible("a"), false);
		assert.equal(wm.focused(), "b");
		assert.deepEqual(log, ["a focus", "a hidden", "a blur", "b focus"]);
		wm.focus("a");
		assert.equal(wm.get("a")!.minimized, false);
		assert.equal(wm.focused(), "a");
	});

	test("maximize fills the workspace and restore goes back to the own geometry; a fixed-size window is not maximized", () => {
		const wm = wmWithArea();
		wm.open(spec("a"));
		const own = { ...wm.get("a")! };
		wm.maximize("a");
		assert.equal(wm.showsMaximized(), true);
		assert.deepEqual(wm.drawnGeom(wm.get("a")!), { x: 0, y: 0, ...AREA });
		wm.maximize("a");
		assert.equal(wm.showsMaximized(), false);
		assert.deepEqual(wm.drawnGeom(wm.get("a")!), { x: own.x, y: own.y, w: own.w, h: own.h });
		wm.open(spec("fixed", { resizable: false }));
		wm.maximize("fixed", true);
		assert.equal(wm.get("fixed")!.maximized, false);
	});

	test("close asks onClose(), which may keep the window; closable: false refuses; remove() does not ask", () => {
		const wm = wmWithArea();
		let allow = false;
		wm.open(spec("a"));
		wm.open(spec("b", { onClose: () => allow }));
		wm.open(spec("pinned", { closable: false }));
		assert.equal(wm.close("b"), false);
		assert.ok(wm.get("b"));
		allow = true;
		assert.equal(wm.close("b"), true);
		assert.equal(wm.get("b"), undefined);
		assert.equal(wm.close("pinned"), false);
		wm.remove("pinned");
		assert.equal(wm.get("pinned"), undefined);
		assert.equal(wm.focused(), "a");
		assert.equal(wm.close("nothing"), false);
	});

	test("compact mode draws every window maximized, shows only the top one, and keeps the geometry", () => {
		const wm = wmWithArea();
		wm.open(spec("a"));
		wm.open(spec("b"));
		const own = { ...wm.get("a")! };
		wm.setCompact(true);
		assert.equal(wm.isVisible("a"), false);
		assert.equal(wm.isVisible("b"), true);
		assert.deepEqual(wm.drawnGeom(wm.get("a")!), { x: 0, y: 0, ...AREA });
		assert.equal(wm.showsMaximized(), false);
		wm.snap("b", "left");
		assert.equal(wm.get("b")!.snap, null);
		assert.equal(wm.beginMove("b", { x: 10, y: 10 }), null);
		wm.minimize("b");
		assert.equal(wm.focused(), "a");
		assert.equal(wm.isVisible("a"), true);
		wm.setCompact(false);
		assert.deepEqual([wm.get("a")!.x, wm.get("a")!.y, wm.get("a")!.w], [own.x, own.y, own.w]);
	});

	test("a window opened in compact mode is placed when compact mode ends", () => {
		const wm = wmWithArea();
		wm.setCompact(true);
		wm.open(spec("a"));
		assert.equal(wm.get("a")!.placed, false);
		wm.setCompact(false);
		assert.equal(wm.get("a")!.placed, true);
	});

	test("snapping draws a tile, keeps the own geometry, and the arrows move between tiles", () => {
		const wm = wmWithArea();
		wm.open(spec("a"));
		const own = { ...wm.get("a")! };
		wm.snap("a", "left");
		const a = wm.get("a")!;
		assert.equal(a.snap, "left");
		assert.deepEqual(wm.drawnGeom(a), tileRect("left", AREA));
		assert.deepEqual([a.x, a.y, a.w, a.h], [own.x, own.y, own.w, own.h]);
		wm.snapKey("up");
		assert.equal(wm.get("a")!.snap, "tl");
		wm.snapKey("right");
		assert.equal(wm.get("a")!.snap, "tr");
		wm.snapKey("down");
		assert.equal(wm.get("a")!.snap, "right");
		wm.snapKey("left");
		assert.equal(wm.get("a")!.snap, null);
		wm.snapKey("up");
		assert.equal(wm.get("a")!.maximized, true);
		wm.snapKey("down");
		assert.equal(wm.get("a")!.maximized, false);
		wm.snap("a", "br");
		wm.maximize("a", false);
		assert.equal(wm.get("a")!.snap, null);
	});

	test("a frameless app's own size for its tile is drawn against the tile's outer corner", () => {
		const wm = wmWithArea();
		wm.open(spec("a", { frame: "none" }));
		wm.snap("a", "br");
		const r = tileRect("br", AREA);
		wm.fitTile("a", { w: r.w - 7, h: r.h - 5 });
		assert.deepEqual(wm.drawnGeom(wm.get("a")!), { x: r.x + 7, y: r.y + 5, w: r.w - 7, h: r.h - 5 });
	});

	test("move keeps the title bar in; resize keeps the minimum size and leaves a tile from its geometry", () => {
		const wm = wmWithArea();
		wm.open(spec("a"));
		wm.move("a", -10_000, -50);
		assert.deepEqual([wm.get("a")!.x, wm.get("a")!.y], [72 - DEFAULT_W, 0]);
		wm.resize("a", { w: 10, h: 10 });
		assert.equal(wm.get("a")!.w, MIN_W);
		wm.snap("a", "left");
		wm.resize("a", { w: 500 });
		const r = tileRect("left", AREA), a = wm.get("a")!;
		assert.equal(a.snap, null);
		assert.deepEqual([a.x, a.y, a.w, a.h], [r.x, r.y, 500, r.h]);
	});

	test("a shrinking workspace clamps the windows into it", () => {
		const wm = wmWithArea();
		wm.open(spec("a", { x: 1000, y: 600 }));
		wm.setArea(800, 500);
		const a = wm.get("a")!;
		assert.deepEqual([a.x, a.y, a.w, a.h], [800 - DEFAULT_W, 500 - DEFAULT_H, DEFAULT_W, DEFAULT_H]);
	});

	test("reportSize calls onResize only when the size changes", () => {
		const wm = wmWithArea();
		const sizes: string[] = [];
		wm.open(spec("a", { onResize: ({ w, h }) => sizes.push(`${w}x${h}`) }));
		wm.reportSize("a", 100.2, 50);
		wm.reportSize("a", 100, 50.4);
		wm.reportSize("a", 120, 50);
		assert.deepEqual(sizes, ["100x50", "120x50"]);
	});

	test("a drag by the title bar moves it, previews the zone and snaps where it ends; cancel puts it back", () => {
		const wm = wmWithArea();
		wm.open(spec("a"));
		const a0 = { ...wm.get("a")! };
		const press = { x: a0.x + 100, y: a0.y + 10 };
		const drag = wm.beginMove("a", press)!;
		drag.move({ x: press.x + 2, y: press.y }); // under the threshold: no drag yet (a click on a title bar)
		assert.equal(wm.get("a")!.x, a0.x);
		assert.equal(wm.drag$.get().drag, null);
		drag.move({ x: press.x + 50, y: press.y + 20 });
		assert.deepEqual(wm.drag$.get().drag, { id: "a", kind: "move", cursor: "grabbing" });
		assert.deepEqual([wm.get("a")!.x, wm.get("a")!.y], [a0.x + 50, a0.y + 20]);
		assert.equal(wm.snapPreview$.get().preview, null);
		drag.move({ x: 2, y: 500 }); // at the left edge
		assert.equal(wm.snapPreview$.get().preview?.zone, "left");
		assert.deepEqual(wm.snapPreview$.get().preview?.rect, tileRect("left", AREA));
		assert.equal(drag.end(), true);
		assert.equal(wm.snapPreview$.get().preview, null);
		assert.equal(wm.drag$.get().drag, null);
		const a = wm.get("a")!;
		assert.equal(a.snap, "left");
		assert.deepEqual([a.x, a.y], [a0.x, a0.y]);

		// Dragging the tiled window out restores its own size under the pointer; Esc (cancel) puts it back in its tile.
		const r = tileRect("left", AREA);
		const d2 = wm.beginMove("a", { x: r.x + r.w / 2, y: r.y + 10 })!;
		d2.move({ x: r.x + r.w / 2 + 200, y: r.y + 300 });
		assert.equal(wm.get("a")!.snap, null);
		d2.cancel();
		assert.equal(wm.get("a")!.snap, "left");
		assert.equal(wm.drag$.get().drag, null);
	});

	test("a press that does not move is a tap", () => {
		const wm = wmWithArea();
		wm.open(spec("a"));
		const drag = wm.beginMove("a", { x: 900, y: 300 })!;
		drag.move({ x: 901, y: 301 });
		assert.equal(drag.end(), false);
	});

	test("a resize drag from an edge keeps the minimum size; a maximized or fixed-size window has none", () => {
		const wm = wmWithArea();
		wm.open(spec("a"));
		const a0 = { ...wm.get("a")! };
		const drag = wm.beginResize("a", "e", { x: a0.x + a0.w, y: a0.y + 100 })!;
		drag.move({ x: a0.x + a0.w + 40, y: a0.y + 100 });
		assert.equal(wm.drag$.get().drag?.cursor, "ew-resize");
		assert.equal(wm.get("a")!.w, a0.w + 40);
		drag.move({ x: a0.x - 2000, y: a0.y + 100 });
		assert.equal(wm.get("a")!.w, MIN_W);
		drag.end();
		wm.maximize("a", true);
		assert.equal(wm.beginResize("a", "e", { x: 0, y: 0 }), null);
		wm.open(spec("fixed", { resizable: false }));
		assert.equal(wm.beginResize("fixed", "se", { x: 0, y: 0 }), null);
	});

	test("compact mode keeps geometry while the workspace shrinks, and fits it when it ends", () => {
		const wm = wmWithArea();
		wm.open(spec("a", { x: 400, y: 100, w: 600, h: 400 }));
		wm.setCompact(true);
		wm.setArea(500, 800);
		assert.deepEqual([wm.get("a")!.x, wm.get("a")!.w], [400, 600]);
		wm.setArea(AREA.w, AREA.h);
		wm.setCompact(false);
		assert.deepEqual([wm.get("a")!.x, wm.get("a")!.w], [400, 600]);
		wm.setCompact(true);
		wm.setArea(500, 800);
		wm.setCompact(false); // still narrow: fitted now
		assert.deepEqual([wm.get("a")!.x, wm.get("a")!.w], [0, 500]);
	});

	test("focusNext() cycles the z-order, minimized windows too; minimizeAll() shows the desktop", () => {
		const wm = wmWithArea();
		wm.open(spec("a"));
		wm.open(spec("b"));
		wm.open(spec("c"));
		wm.minimize("a");
		assert.equal(wm.focusNext(), "b");
		assert.equal(wm.focusNext(), "c");
		assert.equal(wm.focusNext(true), "a");
		assert.equal(wm.get("a")!.minimized, false);
		assert.deepEqual(wm.minimizeAll(), ["b", "c", "a"]);
		assert.ok(wm.list().every((w) => w.minimized));
		assert.equal(createWindowManager().focusNext(), null);
	});

	test("options: the snap gap, the title bar kept in", () => {
		const wm = createWindowManager<Spec>({ snapGap: 0, keep: 20, titleHeight: 24 });
		wm.setArea(AREA.w, AREA.h);
		wm.open(spec("a", { w: 400, h: 300 }));
		wm.snap("a", "left");
		assert.deepEqual(wm.drawnGeom(wm.get("a")!), { x: 0, y: 0, w: AREA.w / 2, h: AREA.h });
		wm.snap("a", null);
		wm.move("a", 5000, 5000);
		assert.deepEqual([wm.get("a")!.x, wm.get("a")!.y], [AREA.w - 20, AREA.h - 24]);
	});

	test("two window managers are independent", () => {
		const one = wmWithArea(), two = wmWithArea();
		one.open(spec("a"));
		assert.equal(two.get("a"), undefined);
		two.open(spec("a", { title: "other" }));
		assert.equal(one.get("a")!.title, "App a");
	});

	test("window callbacks run before other listeners see the change", () => {
		const wm = wmWithArea();
		const log: string[] = [];
		wm.state$.subscribe(() => log.push(`listener focused=${wm.focused()}`));
		wm.open(spec("a", { onFocus: () => log.push("a focus") }));
		assert.deepEqual(log, ["a focus", "listener focused=a"]);
	});
});

const key = (k: string, more: Partial<KeyInput> = {}): KeyInput => ({
	key: k, code: /^[a-z]$/i.test(k) ? `Key${k.toUpperCase()}` : /^[0-9]$/.test(k) ? `Digit${k}` : k,
	ctrlKey: false, metaKey: false, altKey: false, shiftKey: false, ...more,
});
const ctrlA = key("a", { ctrlKey: true });

describe("commands and shortcuts", () => {
	/** GNU screen's keys, as the page sets them up: Ctrl-A, or ⌘J on Apple devices, and the arrows for the window commands. */
	const screenKeys = (apple: boolean, isTextField: (t: unknown) => boolean): ShortcutsOptions => apple
		? { apple, prefix: "Meta+J", prefixAgain: "disarm", passWhileArmed: (e) => e.metaKey || (e.ctrlKey && e.code === "KeyA") }
		: { apple, prefix: "Ctrl+KeyA", canArm: (e) => !e.repeat && !isTextField(e.target) };
	const ARROWS = { "snap-left": { keys: ["←"] }, "snap-right": { keys: ["→"] }, "snap-up": { keys: ["↑"] }, "snap-down": { keys: ["↓"] } };

	function setup(apple = false) {
		const ran: string[] = [], unbound: string[] = [], unavailable: string[] = [];
		const d = createDesktop<string>({
			shortcuts: { ...screenKeys(apple, (t) => t === "field with text"), onUnbound: (k) => unbound.push(k) },
			windowCommands: ARROWS,
			onUnavailable: (reason, who) => unavailable.push(`${who.command?.id}: ${reason}`),
		});
		const cmd = (id: string, more: Partial<Command> = {}): Command => ({ id, label: id, run: () => { ran.push(id); }, ...more });
		d.commands.register([
			cmd("new-tab", { keys: ["n", "c"], group: "term" }),
			cmd("launcher", { keys: ["o"], combos: apple ? ["Meta+KeyK", "Ctrl+Shift+KeyO"] : ["Ctrl+Shift+KeyO"], group: "app" }),
			cmd("other", { keys: ["c"] }),
			cmd("secret", { keys: ["q"], hidden: true }),
			cmd("display", { keys: ["d"], unavailable: () => "No program has the display open" }),
		]);
		return { d, ran, unbound, unavailable };
	}

	test("the registry: ids are unique, keys are looked up, unregister removes", () => {
		const { d } = setup();
		assert.throws(() => d.commands.register({ id: "new-tab", label: "again", run() {} }), /already registered/);
		assert.equal(d.commands.keyFor("new-tab"), "n");
		assert.equal(d.commands.byKey("c")!.id, "new-tab");
		assert.equal(d.commands.byCombo(key("O", { code: "KeyO", ctrlKey: true, shiftKey: true }))!.id, "launcher");
		const off = d.commands.register({ id: "extra", label: "extra", keys: ["e"], run() {} });
		assert.ok(d.commands.get("extra"));
		off();
		assert.equal(d.commands.get("extra"), undefined);
	});

	test("bindings: registration order, a key taken once, aliases marked, hidden left out", () => {
		const { d } = setup();
		const b = d.commands.bindings().map((x) => `${x.key}:${x.command.id}${x.alias ? "*" : ""}`);
		assert.deepEqual(b, ["←:snap-left", "→:snap-right", "↑:snap-up", "↓:snap-down", "n:new-tab", "c:new-tab*", "o:launcher", "d:display"]);
	});

	test("no keys are built in: no prefix, window commands without keys", () => {
		const d = createDesktop({ shortcuts: { apple: false } });
		assert.equal(d.shortcuts.prefix, null);
		assert.equal(d.shortcuts.handleKey(ctrlA), null);
		assert.equal(d.shortcuts.armed$.get().armed, false);
		assert.ok(d.commands.get("snap-left"));
		assert.equal(d.commands.keyFor("snap-left"), undefined);
		assert.deepEqual(d.commands.bindings(), []);
		assert.equal(createDesktop({ windowCommands: false }).commands.get("snap-left"), undefined);
	});

	test("bind() gives a command other keys and combos", () => {
		const { d, ran } = setup();
		const before = d.commands.get("launcher")!;
		d.commands.bind("launcher", { keys: ["l"], combos: ["Alt+F1"] });
		const after = d.commands.get("launcher")!;
		assert.notEqual(after, before);
		assert.deepEqual([after.keys, after.combos, after.group], [["l"], ["Alt+F1"], "app"]);
		assert.equal(d.shortcuts.handleKey(key("F1", { code: "F1", altKey: true })), "consumed");
		assert.equal(d.shortcuts.handleKey(key("O", { code: "KeyO", ctrlKey: true, shiftKey: true })), null);
		assert.equal(d.shortcuts.runKey("l"), true);
		assert.deepEqual(ran, ["launcher", "launcher"]);
		d.commands.bind("launcher", { combos: [] });
		assert.deepEqual(d.commands.get("launcher")!.keys, ["l"]);
		assert.deepEqual(d.shortcuts.directKeys(d.commands.get("launcher")!), []);
		assert.throws(() => d.commands.bind("nothing", { keys: ["x"] }), /no command/);
	});

	test("combos: exact modifiers; a letter by the character typed, by its place on a non-Latin layout", () => {
		assert.equal(matchCombo("Meta+J", key("j", { metaKey: true, code: "KeyC" })), true); // Dvorak: J is on KeyC
		assert.equal(matchCombo("Meta+J", key("о", { metaKey: true, code: "KeyJ" })), true); // Cyrillic: the J key's place
		assert.equal(matchCombo("Meta+J", key("j", { metaKey: true, shiftKey: true })), false);
		assert.equal(matchCombo("Ctrl+KeyA", key("q", { ctrlKey: true, code: "KeyA" })), true); // by place: AZERTY's Q
		assert.equal(matchCombo("Ctrl+Shift+1", key("!", { ctrlKey: true, shiftKey: true, code: "Digit1" })), true);
		assert.equal(comboLabel("Ctrl+Shift+KeyO", false), "Ctrl-Shift-O");
		assert.equal(comboLabel("Meta+KeyK", true), "⌘K");
		assert.equal(comboLabel("Alt+ArrowLeft", false), "Alt-←");
		assert.throws(() => matchCombo("Hyper+A", ctrlA), /unknown modifier/);
	});

	test("an unavailable command is not run, and says why", () => {
		const { d, ran, unavailable } = setup();
		assert.equal(d.commands.run("display"), false);
		assert.deepEqual(ran, []);
		assert.deepEqual(unavailable, ["display: No program has the display open"]);
		assert.equal(d.commands.run("nothing"), false);
	});

	test("Ctrl-A arms the prefix and the next key runs its command", () => {
		const { d, ran, unbound } = setup();
		assert.equal(d.shortcuts.prefix, "Ctrl-A");
		assert.equal(d.shortcuts.handleKey(ctrlA), "consumed");
		assert.equal(d.shortcuts.armed$.get().armed, true);
		assert.equal(d.shortcuts.handleKey(key("Shift")), "passed"); // a modifier alone keeps it armed
		assert.equal(d.shortcuts.handleKey(key("c")), "consumed");
		assert.equal(d.shortcuts.armed$.get().armed, false);
		assert.deepEqual(ran, ["new-tab"]);
		d.shortcuts.handleKey(ctrlA);
		assert.equal(d.shortcuts.handleKey(key("z")), "consumed");
		d.shortcuts.handleKey(ctrlA);
		assert.equal(d.shortcuts.handleKey(key("Escape")), "consumed");
		assert.deepEqual(unbound, ["z"]);
	});

	test("Ctrl-A twice passes one on; in a text field it is select all; a held one arms nothing", () => {
		const { d } = setup();
		d.shortcuts.handleKey(ctrlA);
		assert.equal(d.shortcuts.handleKey(ctrlA), "passed");
		assert.equal(d.shortcuts.armed$.get().armed, false);
		assert.equal(d.shortcuts.handleKey({ ...ctrlA, target: "field with text" }), null);
		assert.equal(d.shortcuts.handleKey({ ...ctrlA, repeat: true }), null);
		assert.equal(d.shortcuts.armed$.get().armed, false);
	});

	test("combos run without the prefix; the prefix and an arrow snaps the focused window", () => {
		const { d, ran } = setup();
		assert.equal(d.shortcuts.handleKey(key("O", { code: "KeyO", ctrlKey: true, shiftKey: true })), "consumed");
		assert.deepEqual(ran, ["launcher"]);
		assert.equal(d.shortcuts.handleKey(key("x")), null);
		d.wm.setArea(AREA.w, AREA.h);
		d.wm.open(spec("a"));
		d.shortcuts.handleKey(ctrlA);
		d.shortcuts.handleKey(key("ArrowLeft"));
		assert.equal(d.wm.get("a")!.snap, "left");
		assert.equal(d.shortcuts.runKey("↑"), true);
		assert.equal(d.wm.get("a")!.snap, "tl");
		assert.equal(d.shortcuts.runKey("%"), false);
	});

	test("⌘J as the prefix (again disarms), ⌘ combos, and ⌘ keys that go on while armed", () => {
		const { d, ran } = setup(true);
		const cmdJ = key("j", { metaKey: true });
		assert.equal(d.shortcuts.prefix, "⌘J");
		assert.equal(d.shortcuts.handleKey(ctrlA), null);
		assert.equal(d.shortcuts.handleKey(cmdJ), "consumed");
		assert.equal(d.shortcuts.armed$.get().armed, true);
		assert.equal(d.shortcuts.handleKey(cmdJ), "consumed");
		assert.equal(d.shortcuts.armed$.get().armed, false);
		assert.equal(d.shortcuts.handleKey(key("k", { metaKey: true })), "consumed");
		assert.deepEqual(ran, ["launcher"]);
		// Armed, ⌘A is no command key: it disarms and does what it does otherwise.
		d.shortcuts.handleKey(cmdJ);
		assert.equal(d.shortcuts.handleKey(key("a", { metaKey: true })), null);
		assert.equal(d.shortcuts.armed$.get().armed, false);
		assert.deepEqual(d.shortcuts.directKeys(d.commands.get("launcher")!), ["⌘K", "Ctrl-Shift-O"]);
	});

	test("ignore() leaves keys alone", () => {
		let modal = true;
		const d = createDesktop({ shortcuts: { prefix: "Ctrl+KeyA", ignore: () => modal } });
		assert.equal(d.shortcuts.handleKey(ctrlA), "passed");
		assert.equal(d.shortcuts.armed$.get().armed, false);
		modal = false;
		assert.equal(d.shortcuts.handleKey(ctrlA), "consumed");
	});
});

/** A kernel handle with just what the desktop reads. */
function fakeVm(devices: Partial<Record<"display" | "sound" | "vsock" | "shm" | "bluetooth", object>> = {}, cpus = 1) {
	let exit!: (r: { code: number; reason: string; kind: string }) => void;
	const exited = new Promise((r) => { exit = r; });
	const vm = { exited, display: undefined, sound: undefined, gl: undefined, vk: undefined, serial: undefined, camera: undefined, bluetooth: undefined, usb: undefined, vsock: undefined, shm: undefined, stats: () => ({ cpus }), ...devices } as unknown as KernelHandle;
	return { vm, exit: (code = 0) => exit({ code, reason: "halt", kind: "halt" }) };
}

describe("apps", () => {
	const hello = defineApp({ id: "hello", title: "Hello", desc: "Says hello", launch: ({ desktop }) => { desktop.wm.open({ id: "hello", meta: { id: "hello", title: "Hello" }, content: "hi" }); } });
	const game = defineApp({ id: "game", title: "Game", kind: "terminal", needs: { display: true }, script: "./run.sh" });

	test("defineGroup gives each app its group and keeps getters", () => {
		let n = 0;
		const g = defineGroup({ id: "tools", title: "Tools" }, [{ id: "counter", title: "Counter", get desc() { return `run ${++n}`; } }]);
		assert.equal(g.apps[0]!.group, "tools");
		assert.equal(g.apps[0]!.desc, "run 1");
		assert.equal(g.apps[0]!.desc, "run 2");
	});

	test("the registry: ids unique across groups; launch() runs the app or its kind's runner; needs ask the machine", async () => {
		const d = createDesktop<string>({ apps: [defineGroup({ id: "system", title: "System", inline: true }, [hello])] });
		assert.throws(() => d.apps.add(defineGroup({ id: "more", title: "More" }, [hello])), /already registered/);
		d.apps.add(defineGroup({ id: "games", title: "Games" }, [game]));
		assert.deepEqual(d.apps.list().map((a) => `${a.group}/${a.id}`), ["system/hello", "games/game"]);
		assert.equal(await d.apps.launch("hello"), true);
		assert.equal(d.wm.get("hello")!.content, "hi");

		const reasons: string[] = [];
		const d2 = createDesktop<string>({ apps: d.apps.groups(), onUnavailable: (r, who) => reasons.push(`${who.app?.id}: ${r}`) });
		const scripts: string[] = [];
		d2.apps.setRunner("terminal", ({ app }) => { scripts.push((app as typeof game & { group: string }).script); });
		assert.equal(await d2.apps.launch("game"), false);
		assert.deepEqual(reasons, ["game: The machine is not running"]);
		const noDisplay = fakeVm();
		d2.setMachine(noDisplay.vm);
		assert.equal(d2.apps.unavailable("game"), "This machine has no display");
		const m = fakeVm({ display: { mode: null } });
		d2.setMachine(m.vm);
		assert.equal(d2.has("display"), true);
		assert.equal(d2.has("wayland"), false);
		assert.equal(await d2.apps.launch("game"), true);
		assert.deepEqual(scripts, ["./run.sh"]);
		m.exit();
		await new Promise((r) => setTimeout(r, 0));
		assert.equal(d2.machine$.get().running, false);
		assert.equal(d2.machine$.get().exit?.code, 0);
		assert.equal(d2.has("display"), false);
		await assert.rejects(d2.apps.launch("nothing"), /no app/);
	});

	test("needs: bluetooth from the kernel's devices, cpus as a count", () => {
		const k8s = defineApp({ id: "k8s", title: "Kubernetes", needs: { cpus: 2 } });
		const bt = defineApp({ id: "bt", title: "Bluetooth", needs: { bluetooth: true } });
		const d = createDesktop<string>({ apps: [defineGroup({ id: "g", title: "G" }, [k8s, bt])] });
		d.setMachine(fakeVm({}, 1).vm);
		assert.equal(d.apps.unavailable("k8s"), "This machine has 1 CPU; the app needs 2");
		assert.equal(d.apps.unavailable("bt"), "This machine has no bluetooth");
		d.setMachine(fakeVm({ bluetooth: {} }, 2).vm);
		assert.equal(d.apps.unavailable("k8s"), null);
		assert.equal(d.apps.unavailable("bt"), null);
	});

	test("missing(): the desktop's own reasons first, with or without a machine", () => {
		const bt = defineApp({ id: "bt", title: "Bluetooth", needs: { bluetooth: true, display: true } });
		const seen: string[] = [];
		const d = createDesktop<string>({
			apps: [defineGroup({ id: "g", title: "G" }, [bt])],
			missing: (feature, _count, vm) => {
				seen.push(`${feature}:${vm ? "vm" : "none"}`);
				return feature === "bluetooth" ? (vm ? undefined : null) : undefined;
			},
		});
		// No machine: bluetooth is fine by the desktop's say, display falls back to "not running".
		assert.equal(d.apps.unavailable("bt"), "The machine is not running");
		d.setMachine(fakeVm({ display: {} }).vm);
		assert.equal(d.apps.unavailable("bt"), "This machine has no bluetooth");
		assert.deepEqual(seen, ["bluetooth:none", "display:none", "bluetooth:vm"]);
	});
});

describe("pins", () => {
	const apps = [
		defineGroup({ id: "system", title: "System", inline: true }, [{ id: "terminal", title: "Terminal" }, { id: "settings", title: "Settings" }, { id: "docs", title: "Docs" }]),
		defineGroup({ id: "games", title: "Games" }, [{ id: "doom", title: "Doom" }, { id: "wip", title: "WIP", hidden: true }]),
	];
	const opts = { defaults: ["terminal", "settings"], later: ["docs"] };
	const shown = (d: ReturnType<typeof createDesktop>) => d.pins.list().map((p) => p.key);

	test("a fresh profile has the defaults; pin, unpin and move are stored", () => {
		const storage = memoryStorage();
		const d = createDesktop({ storage, apps, pins: opts });
		assert.deepEqual(shown(d), ["terminal", "settings"]);
		d.pins.pin({ group: "games" }, 0);
		d.pins.pin({ app: "doom" });
		d.pins.pin({ app: "doom" }); // already pinned
		assert.deepEqual(shown(d), ["group:games", "terminal", "settings", "doom"]);
		d.pins.move({ app: "doom" }, 1);
		d.pins.unpin({ app: "terminal" });
		assert.deepEqual(shown(d), ["group:games", "doom", "settings"]);
		assert.deepEqual(JSON.parse(storage.get("pins")!), ["group:games", "doom", "settings"]);
		assert.equal(d.pins.index({ app: "settings" }), 2);
		assert.equal(d.pins.has({ app: "terminal" }), false);
		// A second desktop on the same storage reads them.
		assert.deepEqual(shown(createDesktop({ storage, apps, pins: opts })), ["group:games", "doom", "settings"]);
	});

	test("entries that cannot be shown are kept, not shown; hidden apps and inline groups are not pinned", () => {
		const storage = memoryStorage({ pins: JSON.stringify(["gone", "wip", "settings", "group:system"]), "pins-added": "[\"docs\"]" });
		const d = createDesktop({ storage, apps, pins: opts });
		assert.deepEqual(shown(d), ["settings"]);
		d.pins.pin({ app: "wip" });
		d.pins.pin({ group: "system" });
		d.pins.pin({ app: "terminal" }, 0);
		assert.deepEqual(shown(d), ["terminal", "settings"]);
		assert.deepEqual(JSON.parse(storage.get("pins")!), ["terminal", "settings", "gone", "wip", "group:system"]);
	});

	test("a later default is added to a stored list once, and its removal sticks", () => {
		const storage = memoryStorage({ pins: JSON.stringify(["terminal"]) });
		const d = createDesktop({ storage, apps, pins: opts });
		assert.deepEqual(shown(d), ["terminal", "docs"]);
		d.pins.unpin({ app: "docs" });
		assert.deepEqual(shown(createDesktop({ storage, apps, pins: opts })), ["terminal"]);
	});

	test("pins follow the apps registered later, and changes in the storage elsewhere", () => {
		let notify: ((key: string | null) => void) | null = null;
		const mem = memoryStorage({ pins: JSON.stringify(["doom", "terminal"]), "pins-added": "[\"docs\"]" });
		const storage = { ...mem, subscribe: (l: (key: string | null) => void) => { notify = l; return () => { notify = null; }; } };
		const d = createDesktop({ storage, pins: opts });
		assert.deepEqual(shown(d), []);
		d.apps.add(apps);
		assert.deepEqual(shown(d), ["doom", "terminal"]);
		mem.set("pins", JSON.stringify(["settings"]));
		notify!("pins");
		assert.deepEqual(shown(d), ["settings"]);
		d.dispose();
		assert.equal(notify, null);
	});
});

describe("store helpers and the desktop's windows", () => {
	test("select() wakes its listeners only when its part changes", () => {
		const s = createStore({ a: 1, b: 1 });
		const a = select(s, (v) => v.a);
		let n = 0;
		const off = a.subscribe(() => n++);
		s.set({ b: 2 });
		assert.equal(n, 0);
		s.set({ a: 2 });
		assert.deepEqual([n, a.get()], [1, 2]);
		off();
		s.set({ a: 3 });
		assert.deepEqual([n, a.get()], [1, 3]); // read without listeners: up to date
		const titles = select(s, (v) => [v.a], (x, y) => x[0] === y[0]);
		const first = titles.get();
		s.set({ b: 9 });
		assert.equal(titles.get(), first);
	});

	test("windowsOf() lists an app's windows in the z-order; a machine of a UI's own", async () => {
		const d = createDesktop<string>();
		d.wm.setArea(AREA.w, AREA.h);
		d.wm.open({ id: "n1", meta: { id: "notepad", title: "Notepad" }, content: "" });
		d.wm.open({ id: "calc", meta: { id: "calc", title: "Calculator" }, content: "" });
		d.wm.open({ id: "n2", meta: { id: "notepad", title: "Notepad" }, content: "" });
		d.wm.focus("n1");
		assert.deepEqual(d.windowsOf("notepad").map((w) => w.id), ["n2", "n1"]);
		let exit!: (r: { code: number; reason: string }) => void;
		d.setMachine({ exited: new Promise((r) => { exit = r; }), display: {} });
		assert.equal(d.has("display"), true);
		assert.equal(d.has("sound"), false);
		exit({ code: 1, reason: "panic" });
		await new Promise((r) => setTimeout(r, 0));
		assert.deepEqual(d.machine$.get().exit, { code: 1, reason: "panic" });
	});
});
