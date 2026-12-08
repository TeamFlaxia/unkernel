// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// What is kept in the Dock: an ordered list of apps and groups.
//
// - Stored as JSON in a DesktopStorage (storage.ts) under `key` (default
//   "pins"): an array of strings, an app's id or `group:<id>` for a group,
//   in one order (app ids hold no colon). Without it (a fresh profile, or a
//   storage that refuses) the pins are `defaults`. A change elsewhere (the
//   storage's subscribe(): another tab) is followed.
// - A default added after profiles stored their own list (`later`) is added
//   to the end of a stored list once, and remembered under `addedKey`
//   (default "pins-added"), so that removing it again sticks.
// - Entries that cannot be shown now (resolve() gives nothing: an app the
//   registry no longer has, a hidden one, a group with nothing to show) are
//   kept in the stored list, so one that comes back is shown again, but they
//   are not shown: list() has only what resolve() gives, and move() orders
//   among those. refresh() resolves them again (a desktop does it when its
//   apps change).
import type { App, AppDef, Group } from "./apps.ts";
import type { DesktopStorage } from "./storage.ts";
import { createStore, type ReadonlyStore } from "./store.ts";

/** What a pin stands for: an app or a group, by id. */
export type PinTarget = { app: string; group?: undefined } | { group: string; app?: undefined };

/** A shown pin: its stored key (unique among the pins: a tile's identity) and what it stands for. */
export interface Pin<A extends AppDef<any> = AppDef> {
	key: string;
	/** The app it stands for (an app pin). */
	app?: App<A>;
	/** The group it stands for (a group pin). */
	group?: Group<A>;
}

/** A stored group entry's prefix. */
const GROUP = "group:";

/** The stored key of a target: the app's id, or group:<id>. */
export const pinKey = (t: PinTarget): string => (t.group !== undefined ? `${GROUP}${t.group}` : t.app);

/** The target a stored key names. */
export const pinTarget = (key: string): PinTarget => (key.startsWith(GROUP) ? { group: key.slice(GROUP.length) } : { app: key });

/** createPins()'s options. */
export interface PinsOptions<A extends AppDef<any> = AppDef> {
	/** Where the list is kept. */
	storage: DesktopStorage;
	/** The pins shown for a stored key, or undefined when it cannot be shown now. */
	resolve(key: string): Pin<A> | undefined;
	/** A fresh profile's pins (stored keys). Default none. */
	defaults?: readonly string[];
	/** Defaults a stored list predates: each is added to it once. Default none. */
	later?: readonly string[];
	/** Default "pins". */
	key?: string;
	/** Default "pins-added". */
	addedKey?: string;
}

/** The pins' state (state$). */
export interface PinsState<A extends AppDef<any> = AppDef> {
	/** The stored list, entries that cannot be shown included. */
	ids: readonly string[];
	/** The pins shown, in order. */
	pins: readonly Pin<A>[];
}

/** A desktop's Dock pins (see the top of this file). */
export interface Pins<A extends AppDef<any> = AppDef> {
	readonly state$: ReadonlyStore<PinsState<A>>;
	/** The shown pins, in order. */
	list(): readonly Pin<A>[];
	/** The target's index among the shown pins, or -1. */
	index(t: PinTarget): number;
	has(t: PinTarget): boolean;
	/** Keep it in the Dock: at the end, or at index `at` among the shown pins. Nothing when it cannot be shown or is pinned. */
	pin(t: PinTarget, at?: number): void;
	/** Take it out of the Dock. */
	unpin(t: PinTarget): void;
	/** Move a pin to index `to` among the shown pins (clamped). */
	move(t: PinTarget, to: number): void;
	/** Resolve the stored entries again (what can be shown changed). */
	refresh(): void;
	/** Stop following the storage. */
	dispose(): void;
}

/** Dock pins kept in `options.storage`. */
export function createPins<A extends AppDef<any> = AppDef>(options: PinsOptions<A>): Pins<A> {
	const { storage, resolve } = options;
	const KEY = options.key ?? "pins", ADDED = options.addedKey ?? "pins-added";
	const defaults = options.defaults ?? [], later = options.later ?? [];

	function parse(raw: string | null): string[] {
		if (raw === null) return [...defaults];
		try {
			const v: unknown = JSON.parse(raw);
			if (Array.isArray(v)) return [...new Set(v.filter((x): x is string => typeof x === "string" && x.length > 0))];
		} catch { /* not ours: the defaults */ }
		return [...defaults];
	}
	const derive = (ids: readonly string[]): PinsState<A> => ({ ids, pins: ids.flatMap((id) => resolve(id) ?? []) });

	/** The stored list with the `later` defaults it has not had yet (saved when it changes). */
	function withLater(): string[] {
		const raw = storage.get(KEY), ids = parse(raw);
		let added: string[] = [];
		try { const v: unknown = JSON.parse(storage.get(ADDED) ?? "[]"); if (Array.isArray(v)) added = v.filter((x): x is string => typeof x === "string"); } catch { /* none */ }
		const fresh = later.filter((x) => !added.includes(x));
		if (!fresh.length) return ids;
		storage.set(ADDED, JSON.stringify([...added, ...fresh]));
		if (raw === null) return ids;
		const next = [...ids, ...fresh.filter((x) => !ids.includes(x))];
		if (next.length !== ids.length) storage.set(KEY, JSON.stringify(next));
		return next;
	}

	const $ = createStore<PinsState<A>>(derive(withLater()));
	const save = (ids: string[]) => { $.set(derive(ids)); storage.set(KEY, JSON.stringify(ids)); };
	const unsubscribe = storage.subscribe?.((k) => { if (k === KEY || k === null) $.set(derive(parse(storage.get(KEY)))); }) ?? (() => {});

	const shownKeys = () => $.get().pins.map((p) => p.key);
	const index = (t: PinTarget) => shownKeys().indexOf(pinKey(t));
	/** The shown pins in their new order, then the stored entries that are not shown (kept for one that comes back). */
	const merge = (shown: string[]) => [...shown, ...$.get().ids.filter((x) => !shown.includes(x) && !resolve(x))];

	return {
		state$: $, index,
		list: () => $.get().pins,
		has: (t) => index(t) >= 0,
		pin(t, at) {
			const key = pinKey(t);
			if (!resolve(key) || index(t) >= 0) return;
			const shown = shownKeys();
			shown.splice(at === undefined ? shown.length : Math.max(0, Math.min(at, shown.length)), 0, key);
			save(merge(shown));
		},
		unpin(t) {
			const { ids } = $.get(), key = pinKey(t);
			if (ids.includes(key)) save(ids.filter((x) => x !== key));
		},
		move(t, to) {
			const shown = shownKeys(), key = pinKey(t);
			const from = shown.indexOf(key);
			if (from < 0) return;
			const n = Math.max(0, Math.min(to, shown.length - 1));
			if (n === from) return;
			shown.splice(from, 1);
			shown.splice(n, 0, key);
			save(merge(shown));
		},
		refresh: () => $.set(derive($.get().ids)),
		dispose: unsubscribe,
	};
}
