// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The GNOME theme's own state: whether the Activities overview is open and
// how far it is drawn. The overview has two views, as GNOME Shell's: the
// window picker and the app grid. The app grid is the page's
// launcher (store.ts ui.launcher, launcher.ts setLauncher(): its shortcuts,
// its refusal while the system does not run, the focus it gives back), so
// the overview shows while either this store's `open` or the launcher is
// set, the app grid while the launcher is.
import { useSyncExternalStore } from "react";
import { createStore } from "../../core/index.ts";
import { setLauncher } from "../../launcher.ts";
import { ui$, useStore } from "../../store.ts";

export interface GnomeState {
	/** The window picker was opened (Activities, the Super key, Show Apps); the launcher shows the app grid either way. */
	open: boolean;
}

export const gnome$ = createStore<GnomeState>({ open: false });
export const useGnome = <T,>(pick: (s: GnomeState) => T): T => useSyncExternalStore(gnome$.subscribe, () => pick(gnome$.get()));

/** What the overview shows: nothing, the windows, or the app grid. */
export type OverviewView = "closed" | "windows" | "apps";
export function useOverview(): OverviewView {
	const open = useGnome((s) => s.open);
	const apps = useStore((s) => s.launcher);
	return apps ? "apps" : open ? "windows" : "closed";
}
export const overviewView = (): OverviewView => (ui$().get().launcher ? "apps" : gnome$.get().open ? "windows" : "closed");

/**
 * The overview's own drawing: "open" while it shows, "leaving" while the
 * windows go back to their places, then "closed" (Overview.tsx sets it; the
 * dash follows it).
 */
export type Phase = "closed" | "open" | "leaving";
export const phase$ = createStore<{ phase: Phase }>({ phase: "closed" });
export const usePhase = (): Phase => useSyncExternalStore(phase$.subscribe, () => phase$.get().phase);

/**
 * When the app grid (the launcher) last closed to go back to the window
 * picker (its Esc, a press on the grid's empty space, the dash's Show Apps):
 * any other close (an app launched) closes the whole overview, as GNOME's
 * does. Overview.tsx reads it.
 */
let backAt = -Infinity;
export const markBack = (): void => { backAt = performance.now(); };
export const wentBack = (): boolean => performance.now() - backAt < 500;

export function openOverview(): void { gnome$.set({ open: true }); }
/** Close the overview, both views. */
export function closeOverview(): void {
	gnome$.set({ open: false });
	setLauncher(false);
}
export function toggleOverview(): void {
	if (overviewView() === "closed") openOverview();
	else closeOverview();
}
/** The app grid (the launcher: it says why when the system does not run), the window picker under it. */
export function showApps(): void {
	gnome$.set({ open: true });
	setLauncher(true);
}
/** Back from the app grid to the window picker. */
export function showWindows(): void {
	gnome$.set({ open: true });
	markBack();
	setLauncher(false);
}
