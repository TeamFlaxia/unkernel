// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// What the mobile desktop themes (ios/, android/) share of state, over the
// page's window manager (wm.ts) and launcher (launcher.ts):
// - home: no window is shown (every window minimized; in compact mode the
//   top one is what shows, so all of them). Going home minimizes them all
//   (goHome()), as a phone puts its apps in the background; any window shown
//   again (a launch, a pick in the switcher, a shortcut) leaves home. So home
//   is the window manager's state, not a flag of the theme's, and the page's
//   other themes see the windows as minimized.
// - the switcher (iOS's app switcher, Android's recents) and the system
//   panel pulled from the top (iOS's Control Center, Android's notification
//   shade): one overlay at a time (mobile$ `overlay`), and an applet's panel
//   (components/applets/) opened from that panel (`applet`).
// - where an app was opened from on the home screen (`from`: its icon's box),
//   for the window's zoom out of it (motion.ts).
import { useSyncExternalStore } from "react";
import { createStore } from "../../core/index.ts";
import { setLauncher } from "../../launcher.ts";
import { ui$ } from "../../store.ts";
import { showWindow } from "../../winmenu.tsx";
import { isVisible, wm, wm$, type WmState } from "../../wm.ts";

export type Overlay = "switcher" | "panel" | null;

export interface MobileState {
	overlay: Overlay;
	/** The applet whose panel is open (its id: components/applets/), opened from the system panel. */
	applet: string | null;
	/** The system panel was opened from the keyboard (its first control takes the focus). */
	kb: boolean;
}

export const mobile$ = createStore<MobileState>({ overlay: null, applet: null, kb: false });
export const useMobile = <T,>(pick: (s: MobileState) => T): T => useSyncExternalStore(mobile$.subscribe, () => pick(mobile$.get()));

/** No window is shown: the home screen. */
export const isHome = (s: WmState = wm$.get()): boolean => !s.windows.some((w) => isVisible(w, s));
export const useHome = (): boolean => useSyncExternalStore(wm$.subscribe, () => isHome());

/** The windows from the most recently used to the least (the z-order, top first). */
export const recents = (s: WmState = wm$.get()): string[] => [...s.order].reverse().filter((id) => s.windows.some((w) => w.id === id));

/** The window shown now (the top one that is not minimized), or null at home. */
export const current = (s: WmState = wm$.get()): string | null => {
	for (const id of recents(s)) { const w = s.windows.find((x) => x.id === id); if (w && isVisible(w, s)) return id; }
	return null;
};

/** Every window to the background: the home screen. Also closes the launcher and the overlays. */
export function goHome(): void {
	setOverlay(null);
	if (ui$().get().launcher) setLauncher(false);
	const s = wm$.get();
	for (const w of s.windows) if (!w.minimized) wm.minimize(w.id);
	// Nothing keeps the keyboard: a hidden terminal must not take keys typed at home.
	const a = document.activeElement as HTMLElement | null;
	if (a && a !== document.body && a.closest(".wm-win")) a.blur();
}

/** Show window id (from the switcher, a swipe along the home bar): restored and in front, the others as they are. */
export function switchTo(id: string): void {
	setOverlay(null);
	if (ui$().get().launcher) setLauncher(false);
	showWindow(id);
}

/** The window after (`back`: before) the one shown in the recents, for a swipe along the home bar; null: none. */
export function neighbour(back: boolean): string | null {
	const list = recents(), cur = current();
	if (list.length < 2) return null;
	if (!cur) return list[0] ?? null;
	// Back: the previous app (the one under the current); forward: the least recent, as phones cycle.
	return back ? list[1] ?? null : list[list.length - 1] ?? null;
}

export function setOverlay(o: Overlay, kb = false): void {
	const s = mobile$.get();
	if (s.overlay === o && s.applet === null && s.kb === kb) return;
	mobile$.set({ overlay: o, applet: null, kb });
}
export const toggleOverlay = (o: Exclude<Overlay, null>, kb = false): void => setOverlay(mobile$.get().overlay === o ? null : o, kb);

/** Open applet id's panel in the system panel's place (null: back to none). */
export function openApplet(id: string | null, kb = false): void {
	mobile$.set({ overlay: null, applet: id, kb });
}

/** The box of the icon an app was last opened from (page px) and when, for the window's zoom (motion.ts). */
let from: { rect: DOMRect; t: number } | null = null;
export const markFrom = (el: Element | null): void => { from = el ? { rect: el.getBoundingClientRect(), t: performance.now() } : null; };
/** The icon box an app opened from in the last few seconds (once). */
export function takeFrom(): DOMRect | null {
	const f = from;
	from = null;
	return f && performance.now() - f.t < 4000 ? f.rect : null;
}

/** Close every window that can close (Android's Clear all; a Terminal window asks first while its shell runs), then home. */
export function closeAll(): void {
	for (const w of wm$.get().windows) if (w.closable !== false) void wm.close(w.id);
	goHome();
}
