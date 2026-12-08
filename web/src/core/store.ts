// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The desktop's small external stores: a value read with get(), replaced
// field by field with set(), and watched with subscribe(). Listeners run
// synchronously, in the order they subscribed, after each set(). Any UI
// binds one in a few lines (React: useSyncExternalStore(s.subscribe, s.get)).

/** A listener: called after each change; read the new value with get(). */
export type Listener = () => void;

/** A store a desktop exposes: read it, and watch it. */
export interface ReadonlyStore<T> {
	/** The current value. The same reference until the next change. */
	get(): T;
	/** Call `listener` after each change; returns the unsubscribe. */
	subscribe(listener: Listener): () => void;
}

/** A store its owner writes. */
export interface Store<T extends object> extends ReadonlyStore<T> {
	/** Replace the fields `patch` gives (or returns, from the current value), then notify. */
	set(patch: Partial<T> | ((value: T) => Partial<T>)): void;
}

/**
 * A store holding `init`. Each set() makes a new object with the changed
 * fields, so a selector that returns a field gets the same reference until
 * that field changes.
 */
export function createStore<T extends object>(init: T): Store<T> {
	let value = init;
	const listeners = new Set<Listener>();
	return {
		get: () => value,
		set(patch) {
			value = { ...value, ...(typeof patch === "function" ? patch(value) : patch) };
			for (const l of listeners) l();
		},
		subscribe(listener) {
			listeners.add(listener);
			return () => { listeners.delete(listener); };
		},
	};
}

/**
 * A part of a store, as a store of its own: its listeners run only when
 * `select`'s result changes (by `equals`, default Object.is), so a UI that
 * draws a part (a taskbar: the windows' titles, not their geometry) is not
 * woken by every other change. Follows `store` only while it has listeners.
 */
export function select<T, U>(store: ReadonlyStore<T>, select: (value: T) => U, equals: (a: U, b: U) => boolean = Object.is): ReadonlyStore<U> {
	let value = select(store.get()), from = store.get();
	const listeners = new Set<Listener>();
	let off: (() => void) | null = null;
	const read = (): U => {
		const v = store.get();
		if (v !== from) {
			from = v;
			const next = select(v);
			if (!equals(value, next)) value = next;
		}
		return value;
	};
	return {
		get: read,
		subscribe(listener) {
			if (!off) {
				read();
				off = store.subscribe(() => {
					const before = value;
					if (read() !== before) for (const l of [...listeners]) l();
				});
			}
			listeners.add(listener);
			return () => {
				listeners.delete(listener);
				if (!listeners.size && off) { off(); off = null; }
			};
		},
	};
}
