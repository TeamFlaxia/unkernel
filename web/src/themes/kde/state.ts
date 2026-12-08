// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The panel's open popup (Tray.tsx, Clock.tsx): one at a time, as Plasma
// has it. `view`: an applet's id (applets/), "cc" (the Control Center),
// "tray" (the tray's hidden items), "clock" (the calendar); `kb`: opened
// from the keyboard (its first button takes the focus, Esc goes back to
// its control).
import { useSyncExternalStore } from "react";

export interface Pop { view: string; kb: boolean }

let pop: Pop | null = null;
const listeners = new Set<() => void>();
const subscribe = (fn: () => void) => { listeners.add(fn); return () => { listeners.delete(fn); }; };

export const usePop = (): Pop | null => useSyncExternalStore(subscribe, () => pop);
export const popNow = (): Pop | null => pop;

export function setPop(p: Pop | null): void {
	if (p === pop) return;
	pop = p;
	for (const fn of [...listeners]) fn();
}

/** A click on a popup's control: its popup opens, or closes when it is the one open. */
export function togglePop(view: string, kb: boolean): void {
	setPop(pop?.view === view ? null : { view, kb });
}
