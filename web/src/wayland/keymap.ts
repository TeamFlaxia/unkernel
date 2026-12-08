// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The keyboard layout Wayland apps type with (wland's keymap). wland sends
// the apps physical keys (KeyboardEvent.code) and an xkb keymap that says
// what each key types; without one they get the core's built-in US keymap.
// - The choice (Settings > Keyboard, Settings.tsx KeyboardLayout; a page
//   preference, `kw.keymap`, applied at once): Auto (unset, the default) or
//   one of wland's built-in layouts (`wland/keymaps` KEYMAP_LAYOUTS, xkb
//   names such as `de`, `fr`, `us(dvorak)`). Auto is the browser's layout
//   where it tells (detectLayout(): navigator.keyboard.getLayoutMap(),
//   Chromium), else US.
// - US (chosen, or what Auto gives) sends no keymap: the apps get the
//   core's own, as before the choice existed.
// - `wland/keymaps` (the layouts' texts, about 19 KB gzipped) is a chunk of
//   its own, imported only when wland loads (wayland.ts, initialKeymap())
//   or the Keyboard section is first shown: a page that never runs a
//   Wayland app and never opens it fetches nothing of it.
// - A change while wland runs goes to its engine (engine.setKeymap: every
//   bound wl_keyboard gets the new keymap at once). A change while wland
//   loads is applied once it runs (wayland.ts).
// One layout for every app; the terminals and the Display window take
// characters or codes their own way and are not affected.
import { useSyncExternalStore } from "react";
import { store } from "../prefs.ts";
import { getCurrent } from "./state.ts";

type Keymaps = typeof import("wland/keymaps");

/** The choice that follows the browser's layout (and the default). */
export const KEYMAP_AUTO = "auto";
/** The layout whose keymap is the core's own (no keymap sent). */
const US = "us";

const read = (): string => store("keymap") || KEYMAP_AUTO;
let choice = read();
let keymaps: Promise<Keymaps> | null = null;
/** What Auto found (null: the browser does not tell, asked again next time). */
let detected: string | null | undefined;
/** The built-in layouts (xkb name → title), once `wland/keymaps` loaded. */
let layouts: Readonly<Record<string, string>> | null = null;
const listeners = new Set<() => void>();
let view: KeymapView | null = null;

export interface KeymapView {
	/** KEYMAP_AUTO or a layout's xkb name. */
	choice: string;
	/** The built-in layouts (xkb name → title), once `wland/keymaps` loaded; null before. */
	layouts: Readonly<Record<string, string>> | null;
	/** What Auto found: a layout's xkb name, null where the browser does not tell; undefined until asked. */
	detected: string | null | undefined;
}

function changed(): void {
	view = null;
	for (const l of listeners) l();
}

/** `wland/keymaps`, imported once. */
function load(): Promise<Keymaps> {
	return (keymaps ??= import("wland/keymaps").then((k) => {
		layouts = k.KEYMAP_LAYOUTS;
		changed();
		return k;
	}, (e: unknown) => {
		keymaps = null;
		throw e;
	}));
}

/**
 * Auto's layout: the browser's, else US. Asked until the browser tells (it
 * may not while the page has no focus); a different answer than the one
 * the running wland has goes to it.
 */
async function detect(k: Keymaps): Promise<string> {
	if (!detected) {
		const was = detected;
		detected = await k.detectLayout().catch(() => null);
		if (detected !== was) {
			changed();
			if (was !== undefined && choice === KEYMAP_AUTO && getCurrent()) void applyKeymap();
		}
	}
	return detected ?? US;
}

/** The keymap text for a choice, or null for the core's own (US). */
async function keymapOf(c: string): Promise<string | null> {
	const k = await load();
	const name = c === KEYMAP_AUTO ? await detect(k) : c;
	if (name === US || !(name in k.KEYMAP_LAYOUTS)) return null;
	return k.layoutKeymap(name);
}

/**
 * The keymap for a new wland (createWland's `keymap`; undefined: the core's
 * US) and the choice it was made for. Never throws: US where the layouts
 * do not load.
 */
export async function initialKeymap(log: (line: string) => void): Promise<{ keymap?: string; choice: string }> {
	const c = choice;
	try {
		const keymap = await keymapOf(c);
		if (keymap) log(`[host] wayland: keyboard layout ${layoutName(c)}`);
		return keymap ? { keymap, choice: c } : { choice: c };
	} catch (e) {
		log(`[host] wayland: the keyboard layouts did not load (${(e as Error)?.message ?? e}); apps get the US layout`);
		return { choice: c };
	}
}

/** The current choice (KEYMAP_AUTO or a layout's xkb name). */
export const keymapChoice = (): string => choice;

/** Send the current choice to the running wland, if any. */
export async function applyKeymap(log?: (line: string) => void): Promise<void> {
	const c = choice;
	let keymap: string | null;
	try {
		keymap = await keymapOf(c);
	} catch (e) {
		log?.(`[host] wayland: the keyboard layouts did not load (${(e as Error)?.message ?? e})`);
		return;
	}
	// A newer choice came meanwhile: its own call sends it.
	if (c !== choice) return;
	getCurrent()?.engine.setKeymap(keymap);
}

/** Settings: choose a layout (KEYMAP_AUTO or an xkb name), kept and applied at once. */
export function setKeymapChoice(c: string): void {
	if (c === choice) return;
	choice = c;
	store("keymap", c === KEYMAP_AUTO ? "" : c);
	changed();
	void applyKeymap();
}

/** Settings: load the layouts' list and ask what Auto finds (the section is shown). */
export function loadKeymapChoices(): void {
	void load().then(detect, () => {});
}

/** A choice's name as Settings and the log say it. */
export function layoutName(c: string): string {
	if (c === KEYMAP_AUTO) return "Auto";
	return layouts?.[c] ?? c;
}

/** The choice, the layouts and what Auto found, re-rendering when they change. */
export function useKeymap(): KeymapView {
	return useSyncExternalStore((l) => {
		listeners.add(l);
		return () => listeners.delete(l);
	}, () => (view ??= { choice, layouts, detected }));
}
