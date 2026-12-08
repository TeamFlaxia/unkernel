// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// What is kept in the Dock (components/Dock.tsx: a tile each, in this
// order, after the launcher's): an ordered list of the launcher's apps and
// groups (apps/index.ts APPS, GROUPS: a group's tile opens its apps, the
// Dock's stack, DockStack.tsx), changed from the Dock's tile menus (Keep in
// Dock, Remove from Dock, Move Left, Move Right) and the launcher's
// (components/Launcher.tsx: its apps' and its folders' menus).
//
// The pins are the page's desktop's (wm.ts desktop.pins: core/pins.ts,
// whose top has the rules: the stored list, the defaults and the later
// defaults, the entries kept but not shown), kept in localStorage `kw.pins`
// and `kw.pins-added` (prefs.ts). They resolve against the desktop's app
// registry, which holds the page's apps and groups themselves (apps/index.ts
// registers them), so this module hands out the page's types: callers deal
// in targets ({ app } or { group }, the objects) and the shown pins (Pin: a
// target and its stored key), not in the stored strings or ids.
import { useSyncExternalStore } from "react";
import type { Pin as CorePin, PinTarget as CoreTarget } from "./core/index.ts";
import "./apps/index.ts"; // registers the apps the pins resolve against
import type { App, Group } from "./apps/types.ts";
import { desktop } from "./wm.ts";

const core = desktop.pins;

/** An app may be kept in the Dock: any app the launcher lists (not a hidden one). */
export const canPin = (a: App | undefined): a is App => !!a && !a.hidden;
/** A group may be kept in the Dock: a launcher folder (not inline) with an app it lists. */
export const canPinGroup = (g: Group | undefined): g is Group => !!g && !g.inline && g.apps.some((a) => !a.hidden);
/** A group's apps as its folder and its Dock stack list them (not the hidden ones). */
export const groupApps = (g: Group): App[] => g.apps.filter((a) => !a.hidden);

/** What a pin stands for: an app or a launcher group. */
export type PinTarget = { app: App; group?: undefined } | { group: Group; app?: undefined };
/** A shown pin: its target and its stored key (unique among the pins: a React key, a tile's identity). */
export type Pin = PinTarget & { key: string };

/** The core's target: by id. */
const target = (t: PinTarget): CoreTarget => (t.group ? { group: t.group.id } : { app: t.app.id });
/** The shown pins. The registry holds the page's own objects (apps/index.ts), so a shown pin is the page's. */
export const pinned = (): readonly Pin[] => core.list() as readonly CorePin[] as unknown as readonly Pin[];

/** The shown pins, in order (the component re-renders when they change). */
export function usePins(): readonly Pin[] {
	return useSyncExternalStore(core.state$.subscribe, pinned);
}
/** The target's index among the shown pins, or -1. */
export const pinIndex = (t: PinTarget): number => core.index(target(t));
export const isPinned = (t: PinTarget): boolean => core.has(target(t));
/** Keep the app or group in the Dock: at the end, or at index `at` among the shown pins. */
export const pin = (t: PinTarget, at?: number): void => core.pin(target(t), at);
/** Take the app or group out of the Dock. */
export const unpin = (t: PinTarget): void => core.unpin(target(t));
/** Move a pin to index `to` among the shown pins (clamped). */
export const move = (t: PinTarget, to: number): void => core.move(target(t), to);
