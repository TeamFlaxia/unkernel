// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// Where a desktop keeps its small preferences (the Dock's pins): any
// string key/value store. memoryStorage() keeps them for the page's life
// (and in tests); webStorage() in localStorage, following other tabs'
// changes. A storage that refuses (a private window, blocked site data)
// reads as empty and drops writes.

/** A string key/value store for a desktop's preferences. */
export interface DesktopStorage {
	/** The value, or null when there is none (or the storage refuses). */
	get(key: string): string | null;
	/** Keep the value; a storage that refuses drops it. */
	set(key: string, value: string): void;
	/** Call `listener` when a key changes elsewhere (another tab): its key, or null for all. Returns the unsubscribe. */
	subscribe?(listener: (key: string | null) => void): () => void;
}

/** A storage in memory, from `init`. */
export function memoryStorage(init: Record<string, string> = {}): DesktopStorage {
	const m = new Map(Object.entries(init));
	return { get: (k) => m.get(k) ?? null, set: (k, v) => { m.set(k, v); } };
}

/** webStorage()'s options. */
export interface WebStorageOptions {
	/** Put before every key ("kw." keeps the page's keys as kw.pins). Default none. */
	prefix?: string;
	/** Default globalThis.localStorage. */
	storage?: Storage;
}

/**
 * A storage in localStorage (or `storage`), following other tabs' changes
 * through the storage event. Without one (Node, a sandbox) it is empty and
 * drops writes.
 */
export function webStorage(opts: WebStorageOptions = {}): DesktopStorage {
	const prefix = opts.prefix ?? "";
	const store = (): Storage | null => {
		try { return opts.storage ?? (globalThis as { localStorage?: Storage }).localStorage ?? null; } catch { return null; }
	};
	return {
		get(k) {
			try { return store()?.getItem(prefix + k) ?? null; } catch { return null; }
		},
		set(k, v) {
			try { store()?.setItem(prefix + k, v); } catch { /* refused: kept for this load only, by the caller */ }
		},
		subscribe(listener) {
			if (typeof addEventListener !== "function") return () => {};
			const on = (e: Event) => {
				const key = (e as StorageEvent).key;
				if (key === null) listener(null);
				else if (key.startsWith(prefix)) listener(key.slice(prefix.length));
			};
			addEventListener("storage", on);
			return () => removeEventListener("storage", on);
		},
	};
}
