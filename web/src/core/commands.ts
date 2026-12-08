// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// Commands and their keyboard shortcuts. Whatever offers an action
// registers a command (a stable id, a label, what it runs, and its keys);
// the registry knows none of them in advance and the dispatch only looks
// them up, so a desktop's terminals, display or apps plug in without this
// module importing them.
//
// Keys (createShortcuts()): none are built in; a desktop names its own.
// - a command's combos: a modifier set and a key, run without the prefix
//   ("Ctrl+Shift+KeyO", "Meta+KeyK", "Alt+F4"; see Combo);
// - the prefix (ShortcutsOptions.prefix, a combo: none by default), then a
//   command's key: the prefix arms, and the next key runs the command that
//   has it in its `keys` (KeyboardEvent.key names, but the arrows are ←, →,
//   ↑ and ↓). The prefix pressed again while armed passes on (prefixAgain
//   "pass": GNU screen's send-prefix) or only disarms ("disarm"); canArm()
//   and passWhileArmed() fit the rest to a desktop (a text field where the
//   prefix is select all, keys that go on while armed).
// Key-ups are never handled: a program that saw a modifier go down must see
// it come up.
import { createStore, type ReadonlyStore } from "./store.ts";

/** An action that can be run by its id, from a key, a menu or a button. */
export interface Command {
	/** Stable and unique in its registry: the chrome finds its key by it. */
	id: string;
	/** What it does, in a sentence (a shortcuts list). */
	label: string;
	/** What it acts on, for a UI to group or tint it (the page's: "term", "window", "app", "machine"). */
	group?: string;
	/** Its word on a key cap (a shortcuts HUD). Default the id. */
	brief?: string;
	/** Its keys after the prefix; the first is the one the chrome shows. */
	keys?: readonly string[];
	/** Key combos that run it without the prefix (Combo: "Ctrl+Shift+KeyO", "Meta+KeyK"), in the order the chrome shows them. */
	combos?: readonly Combo[];
	/** Left out of bindings(); its keys still run it. */
	hidden?: boolean;
	/** Why it cannot run now, or null: then run() is not called and the registry's onUnavailable() is. */
	unavailable?(): string | null;
	run(): void | Promise<void>;
}

/**
 * A key combo: modifiers (Ctrl, Shift, Alt, Meta), each with a "+", then a
 * key. A key of one character matches the character typed (letters in
 * either case; on a layout without Latin letters, the key in that place:
 * "Meta+J" is ⌘J on Dvorak too); a longer one is a KeyboardEvent.code
 * ("KeyA", "Digit1", "Slash", "ArrowLeft", "F4"), matched by place. The
 * modifiers must be exactly those named.
 */
export type Combo = string;

/** A key bound after the prefix: its command, and whether it is not the command's first key. */
export interface Binding {
	key: string;
	command: Command;
	alias: boolean;
}

/** createCommands()'s options. */
export interface CommandsOptions {
	/** A command could not run: tell the user (a toast). */
	onUnavailable?(command: Command, reason: string): void;
	/** A command's run() threw or rejected. Default: rethrown (a rejection is left unhandled). */
	onError?(command: Command, error: unknown): void;
}

/** The commands of a desktop. */
export interface CommandRegistry {
	/** The commands, in the order they were registered. */
	readonly state$: ReadonlyStore<{ commands: readonly Command[] }>;
	/** Add commands; an id already registered throws. Returns the unregister. */
	register(commands: Command | readonly Command[]): () => void;
	get(id: string): Command | undefined;
	list(): readonly Command[];
	/** Run it: false when there is none with this id, or it is unavailable. */
	run(id: string): boolean;
	/**
	 * Give a registered command other keys or combos (a user's own
	 * bindings): the fields given replace its own, an empty list unbinds.
	 * The registry then holds a copy of the command with them.
	 */
	bind(id: string, keys: { keys?: readonly string[]; combos?: readonly Combo[] }): void;
	/** Its first key after the prefix, as the chrome shows it. */
	keyFor(id: string): string | undefined;
	/** The command a key after the prefix runs (the first registered that has it). */
	byKey(key: string): Command | undefined;
	/** The command a keydown runs as one of its combos (the first registered that has it). */
	byCombo(e: KeyInput): Command | undefined;
	/** Every key bound after the prefix, in registration order (a key an earlier command took is left out), hidden commands left out. */
	bindings(): Binding[];
}

/** A registry of commands. */
export function createCommands(options: CommandsOptions = {}): CommandRegistry {
	const $ = createStore<{ commands: readonly Command[] }>({ commands: [] });
	const list = () => $.get().commands;
	const get = (id: string) => list().find((c) => c.id === id);
	function register(cs: Command | readonly Command[]): () => void {
		const add = Array.isArray(cs) ? (cs as readonly Command[]) : [cs as Command];
		const ids = new Set<string>();
		for (const c of add) {
			if (get(c.id) || ids.has(c.id)) throw new Error(`a command with id "${c.id}" is already registered`);
			ids.add(c.id);
		}
		$.set({ commands: [...list(), ...add] });
		return () => $.set({ commands: list().filter((c) => !add.includes(c)) });
	}
	function run(id: string): boolean {
		const c = get(id);
		if (!c) return false;
		const reason = c.unavailable?.() ?? null;
		if (reason !== null) { options.onUnavailable?.(c, reason); return false; }
		const fail = options.onError;
		try {
			const r = c.run();
			if (fail && r && typeof (r as Promise<void>).then === "function") (r as Promise<void>).catch((e: unknown) => fail(c, e));
		} catch (e) {
			if (!fail) throw e;
			fail(c, e);
		}
		return true;
	}
	function bindings(): Binding[] {
		const out: Binding[] = [], taken = new Set<string>();
		for (const c of list()) {
			(c.keys ?? []).forEach((key, i) => {
				if (taken.has(key)) return;
				taken.add(key);
				if (!c.hidden) out.push({ key, command: c, alias: i > 0 });
			});
		}
		return out;
	}
	function bind(id: string, keys: { keys?: readonly string[]; combos?: readonly Combo[] }): void {
		const c = get(id);
		if (!c) throw new Error(`no command "${id}"`);
		const next = Object.defineProperties({}, Object.getOwnPropertyDescriptors(c)) as Command;
		if (keys.keys) next.keys = keys.keys;
		if (keys.combos) next.combos = keys.combos;
		$.set({ commands: list().map((x) => (x === c ? next : x)) });
	}
	return {
		state$: $, register, get, list, run, bindings, bind,
		keyFor: (id) => get(id)?.keys?.[0],
		byKey: (key) => list().find((c) => c.keys?.includes(key)),
		byCombo: (e) => list().find((c) => c.combos?.some((k) => matchCombo(k, e))),
	};
}

/** The fields of a keydown the dispatch reads (a KeyboardEvent is one). */
export interface KeyInput {
	key: string;
	code: string;
	ctrlKey: boolean;
	metaKey: boolean;
	altKey: boolean;
	shiftKey: boolean;
	repeat?: boolean;
	target?: unknown;
}

/**
 * What handleKey() did with a key: "consumed" (it was a shortcut: the
 * caller stops it, preventDefault() and stopImmediatePropagation()),
 * "passed" (the dispatch dealt with it and lets it go on, as the second
 * Ctrl-A of a send-prefix), or null (not a shortcut).
 */
export type KeyResult = "consumed" | "passed" | null;

/** createShortcuts()'s options. */
export interface ShortcutsOptions {
	/** The prefix: a combo ("Ctrl+KeyA" as GNU screen, "Meta+J"). None by default: only combos run commands (and runKey()). */
	prefix?: Combo;
	/** The prefix pressed while armed: "pass" (default: it disarms and goes on, screen's send-prefix) or "disarm" (it only disarms). */
	prefixAgain?: "pass" | "disarm";
	/** Whether this prefix keydown arms (default yes); else it is no shortcut (a text field where it is select all, a key repeat). */
	canArm?(e: KeyInput): boolean;
	/** A key that, while armed, disarms and is handled as without the prefix (a ⌘ key on a Mac whose prefix is ⌘J). */
	passWhileArmed?(e: KeyInput): boolean;
	/** Leave this key alone entirely, "passed" (a modal dialog takes its keys itself). */
	ignore?(e: KeyInput): boolean;
	/** A key after the prefix that runs nothing (not Esc): tell the user. */
	onUnbound?(key: string): void;
	/** Name Meta ⌘ in labels (Apple devices). Default: from navigator (isApple()). */
	apple?: boolean;
}

/** The keyboard's dispatch to a command registry. */
export interface Shortcuts {
	/** The prefix as the chrome names it ("Ctrl-A", "⌘J"), or null without one. */
	readonly prefix: string | null;
	/** The prefix is armed: the next key is a command's. */
	readonly armed$: ReadonlyStore<{ armed: boolean }>;
	/** Arm the prefix, or disarm it (a key bar's prefix key). */
	arm(on: boolean): void;
	/** Dispatch one keydown. */
	handleKey(e: KeyInput): KeyResult;
	/** Disarm the prefix and run what `key` does after it (← for ArrowLeft); false when nothing is bound to it. A click on a shortcuts HUD's key comes here too. */
	runKey(key: string): boolean;
	/** The command's combos as the chrome shows them (⌘K, Ctrl-Shift-O). */
	directKeys(command: Command): string[];
	/** A combo as the chrome shows it. */
	label(combo: Combo): string;
	/**
	 * Listen for keydowns on `target` (default the global window), in the
	 * capture phase; `fallback` gets the keys that are no shortcut. Returns
	 * the uninstall. Needs a DOM.
	 */
	install(opts?: { target?: EventTarget; fallback?(e: KeyboardEvent): void }): () => void;
}

/** The arrow keys as commands name them (KeyboardEvent.key to its arrow). */
const ARROW_KEYS: Record<string, string> = { ArrowLeft: "←", ArrowRight: "→", ArrowUp: "↑", ArrowDown: "↓" };
const MODIFIERS = ["Control", "Shift", "Alt", "Meta"];

/** A key code as the chrome shows it: KeyO is O, Digit0 is 0, Slash is /, ArrowLeft is ←. */
export const codeLabel = (code: string): string =>
	code === "Slash" ? "/" : ARROW_KEYS[code] ?? code.replace(/^(Key|Digit)/, "");

/** Whether this browser is on an Apple device (macOS, iOS, iPadOS); false without a navigator. */
export function isApple(): boolean {
	if (typeof navigator === "undefined") return false;
	const n = navigator as Navigator & { userAgentData?: { platform?: string } };
	return /mac|iphone|ipad|ipod|ios/i.test(n.userAgentData?.platform || n.platform || n.userAgent || "");
}

interface ParsedCombo { ctrl: boolean; shift: boolean; alt: boolean; meta: boolean; key: string }
const parsed = new Map<Combo, ParsedCombo>();
function parseCombo(combo: Combo): ParsedCombo {
	let p = parsed.get(combo);
	if (p) return p;
	const parts = combo.split("+");
	// "Ctrl++" is Ctrl and the plus key.
	const key = combo.endsWith("++") ? "+" : parts.pop()!;
	if (combo.endsWith("++")) parts.splice(-2);
	const mods = new Set(parts.map((m) => m.toLowerCase()));
	for (const m of mods) if (!["ctrl", "shift", "alt", "meta"].includes(m)) throw new Error(`unknown modifier "${m}" in combo "${combo}"`);
	if (!key) throw new Error(`no key in combo "${combo}"`);
	p = { ctrl: mods.has("ctrl"), shift: mods.has("shift"), alt: mods.has("alt"), meta: mods.has("meta"), key };
	parsed.set(combo, p);
	return p;
}

/** Whether a keydown is this combo (see Combo). */
export function matchCombo(combo: Combo, e: KeyInput): boolean {
	const p = parseCombo(combo);
	if (e.ctrlKey !== p.ctrl || e.shiftKey !== p.shift || e.altKey !== p.alt || e.metaKey !== p.meta) return false;
	if (p.key.length > 1) return e.code === p.key;
	if (/^[a-z]$/i.test(p.key)) return /^[a-z]$/i.test(e.key) ? e.key.toLowerCase() === p.key.toLowerCase() : e.code === `Key${p.key.toUpperCase()}`;
	if (/^[0-9]$/.test(p.key)) return e.code === `Digit${p.key}`;
	return e.key === p.key;
}

/** A combo as the chrome shows it: Ctrl-Shift-O; with `apple`, Meta is ⌘ (⌘K). */
export function comboLabel(combo: Combo, apple = isApple()): string {
	const p = parseCombo(combo);
	const key = p.key.length > 1 ? codeLabel(p.key) : p.key.toUpperCase();
	return `${p.ctrl ? "Ctrl-" : ""}${p.alt ? "Alt-" : ""}${p.shift ? "Shift-" : ""}${p.meta ? (apple ? "⌘" : "Meta-") : ""}${key}`;
}

/** The keyboard's dispatch for `commands` (see the top of this file). */
export function createShortcuts(commands: CommandRegistry, options: ShortcutsOptions = {}): Shortcuts {
	const apple = options.apple ?? isApple();
	const armed$ = createStore({ armed: false });
	const arm = (on: boolean) => { if (armed$.get().armed !== on) armed$.set({ armed: on }); };
	const prefix = options.prefix;
	const isPrefix = (e: KeyInput) => prefix !== undefined && matchCombo(prefix, e);

	function runKey(key: string): boolean {
		arm(false);
		const c = commands.byKey(key);
		if (!c) return false;
		commands.run(c.id);
		return true;
	}

	function handleKey(e: KeyInput): KeyResult {
		if (options.ignore?.(e)) return "passed";
		if (armed$.get().armed) {
			if (MODIFIERS.includes(e.key)) return "passed";
			if (isPrefix(e)) {
				if (options.prefixAgain === "disarm") { // it never goes on: a held one's repeats do nothing
					if (!e.repeat) arm(false);
					return "consumed";
				}
				arm(false);
				return "passed"; // send-prefix: this one goes on
			}
			arm(false);
			if (!options.passWhileArmed?.(e)) {
				if (!runKey(ARROW_KEYS[e.key] ?? e.key) && e.key !== "Escape") options.onUnbound?.(e.key);
				return "consumed";
			}
		}
		const c = commands.byCombo(e);
		if (c) {
			if (!e.repeat) commands.run(c.id);
			return "consumed";
		}
		if (isPrefix(e) && (options.canArm?.(e) ?? true)) {
			if (!e.repeat) arm(true);
			return "consumed";
		}
		return null;
	}

	function install(opts: { target?: EventTarget; fallback?(e: KeyboardEvent): void } = {}): () => void {
		const target = opts.target ?? globalThis as unknown as EventTarget;
		const onKeyDown = (ev: Event) => {
			const e = ev as KeyboardEvent;
			const r = handleKey(e);
			if (r === "consumed") { e.preventDefault(); e.stopImmediatePropagation(); }
			else if (r === null) opts.fallback?.(e);
		};
		target.addEventListener("keydown", onKeyDown, true);
		return () => target.removeEventListener("keydown", onKeyDown, true);
	}

	const label = (combo: Combo) => comboLabel(combo, apple);
	return {
		prefix: prefix === undefined ? null : label(prefix),
		armed$, arm, handleKey, runKey, install, label,
		directKeys: (c) => (c.combos ?? []).map(label),
	};
}
