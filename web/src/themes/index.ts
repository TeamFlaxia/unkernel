// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The desktop themes (types.ts tells what one is): the list, the one shown,
// and switching. The choice is the preference kw.desktop-theme (Settings,
// Desktop), or ?desktop=<id> for one load; :root's data-desktop names the
// theme shown (index.html sets it before the first paint). A theme's
// module (its parts and its stylesheet) is fetched when first chosen; the
// page's own theme has none. main.tsx awaits initTheme() before the first
// render, so the saved theme is the first one drawn; a theme that fails to
// load leaves the one shown (at start: the page's own). A profile without
// a choice gets DEFAULT_THEME.
import { useSyncExternalStore } from "react";
import { store } from "../prefs.ts";
import type { ThemeInfo, ThemeModule, ThemeParts } from "./types.ts";

export type { ThemeInfo, ThemeModule, ThemeParts, WindowTitleProps } from "./types.ts";

/** The page's own theme: no module, every part the page's. */
export const OWN_THEME = "unkernel";
/**
 * The theme of a profile that chose none, by the device (index.html's script
 * decides the same, for the first paint): iOS on an iPhone or iPad (an iPad
 * says Macintosh, with touch points), Android on an Android device, else KDE.
 */
export const DEFAULT_THEME = ((): string => {
	const ua = navigator.userAgent;
	if (/iPhone|iPad|iPod/.test(ua) || (/Macintosh/.test(ua) && navigator.maxTouchPoints > 1)) return "ios";
	return /Android/.test(ua) ? "android" : "kde";
})();

export const THEMES: ThemeInfo[] = [
	{ id: OWN_THEME, name: "unkernel", load: async () => ({ theme: {} }) },
	{ id: "gnome", name: "GNOME", load: () => import("./gnome/index.tsx") },
	{ id: "kde", name: "KDE Plasma", load: () => import("./kde/index.tsx") },
	{ id: "ios", name: "iOS", load: () => import("./ios/index.tsx") },
	{ id: "android", name: "Android", load: () => import("./android/index.tsx") },
	{ id: "win2k", name: "Windows 2000", load: () => import("./win2k/index.tsx") },
];

const known = (id: string | null | undefined): string => (THEMES.some((t) => t.id === id) ? id! : DEFAULT_THEME);

interface Shown { id: string; parts: Partial<ThemeParts>; scheme?: "light" | "dark" }
let shown: Shown = { id: OWN_THEME, parts: {} };
const listeners = new Set<() => void>();
const subscribe = (fn: () => void) => { listeners.add(fn); return () => { listeners.delete(fn); }; };

/** The theme shown: its id, the parts it replaces, and its one colour scheme if it has only one. */
export const shownTheme = (): Shown => shown;
/** The theme shown; the component re-renders when it changes. */
export const useTheme = (): Shown => useSyncExternalStore(subscribe, shownTheme);

let wanted = OWN_THEME;
async function show(id: string): Promise<boolean> {
	wanted = id;
	let mod: ThemeModule;
	try {
		mod = (await THEMES.find((t) => t.id === id)!.load()).theme;
	} catch (e) {
		console.error(`desktop theme ${id} failed to load`, e);
		return false;
	}
	if (wanted !== id) return false; // another one was chosen meanwhile
	shown = { id, parts: mod.parts ?? {}, scheme: mod.scheme };
	document.documentElement.dataset.desktop = id;
	for (const fn of [...listeners]) fn();
	return true;
}

/** The theme this load starts with: ?desktop=, else the preference. Resolves once it is shown (or failed to load). */
export async function initTheme(): Promise<boolean> {
	const asked = new URLSearchParams(location.search).get("desktop");
	const ok = await show(known(asked ?? store("desktop-theme")));
	// The default did not load: the page's own, which needs no fetch.
	return ok || show(OWN_THEME);
}

/** Switch to theme `id` and keep the choice. Resolves false if it did not load (the theme shown stays). */
export async function setTheme(id: string): Promise<boolean> {
	id = known(id);
	const ok = await show(id);
	if (ok) store("desktop-theme", id);
	return ok;
}
