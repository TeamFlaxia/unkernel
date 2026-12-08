// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The mobile themes' system gestures, on pointer events (touch, a pen and a
// mouse alike: the pointer is captured, so a drag goes on outside the
// element), each with a tap or click that does the same:
// - the home bar (attachHomeBar: iOS's home indicator, Android's gesture
//   handle): a swipe up goes home, a swipe up that rests (or goes past half
//   the page) opens the switcher, a swipe along it goes to the previous app
//   (right) or the next (left); a tap goes home, a double tap opens the
//   switcher (as a double press of a home button did). While a swipe up
//   lasts, `follow` gets how far the pointer is from where it started.
// - a pull down (attachPullDown: the status bar): a drag down follows the
//   pointer (`follow`, the distance) and opens what it pulls once released
//   past PULL_OPEN px or flung; a tap on the element's buttons is theirs (a
//   pull swallows the click that ends it).
// Each returns its cleanup.

/** A tap: released within this time (ms) and distance (px). */
const TAP_MS = 350, SLOP = 8;
/** A second tap within this time (ms) is a double tap. */
const DOUBLE_MS = 300;
/** A swipe up goes home past this distance (px); one that rests this long (ms) past REST_PX opens the switcher. */
const HOME_PX = 36, REST_PX = 64, REST_MS = 240;
/** A swipe along the bar switches apps past this distance (px). */
const SIDE_PX = 48;
/** A pull opens past this distance (px), or flung faster than this (px/ms). */
export const PULL_OPEN = 64;
const FLING = 0.5;

export type BarEnd = "home" | "switcher" | "back" | "forward" | "cancel";

export interface BarHandlers {
	tap(): void;
	doubleTap(): void;
	/** A swipe up in progress: dx, dy (negative: up) from the start; null when it ended. */
	follow?(d: { dx: number; dy: number } | null): void;
	/** How the swipe ended. */
	end(how: BarEnd): void;
}

export function attachHomeBar(el: HTMLElement, h: BarHandlers): () => void {
	let p: { id: number; x: number; y: number; t: number; axis: "v" | "h" | null; dx: number; dy: number; done: boolean; still: number } | null = null;
	let rest: ReturnType<typeof setTimeout> | undefined, single: ReturnType<typeof setTimeout> | undefined;
	let lastTap = 0;
	const finish = (how: BarEnd) => {
		if (!p || p.done) return;
		p.done = true;
		clearTimeout(rest);
		h.follow?.(null);
		h.end(how);
	};
	const down = (e: PointerEvent) => {
		if (e.button !== 0 || p) return;
		e.preventDefault();
		try { el.setPointerCapture(e.pointerId); } catch {}
		p = { id: e.pointerId, x: e.clientX, y: e.clientY, t: performance.now(), axis: null, dx: 0, dy: 0, done: false, still: performance.now() };
	};
	const move = (e: PointerEvent) => {
		if (!p || e.pointerId !== p.id || p.done) return;
		const dx = e.clientX - p.x, dy = e.clientY - p.y;
		if (Math.hypot(dx - p.dx, dy - p.dy) > 3) p.still = performance.now();
		p.dx = dx; p.dy = dy;
		if (!p.axis && Math.hypot(dx, dy) > SLOP) p.axis = Math.abs(dy) >= Math.abs(dx) ? "v" : "h";
		if (p.axis !== "v") return;
		h.follow?.({ dx, dy: Math.min(0, dy) });
		// Resting past REST_PX: the switcher, without waiting for the release.
		clearTimeout(rest);
		if (-dy > REST_PX) rest = setTimeout(() => { if (p && !p.done && -p.dy > REST_PX) finish("switcher"); }, REST_MS);
	};
	const vertical = (q: NonNullable<typeof p>) => {
		const dt = performance.now() - q.t;
		const fast = -q.dy / Math.max(1, dt) > FLING;
		const rested = performance.now() - q.still > REST_MS * 0.6;
		finish(-q.dy > innerHeight * 0.45 || (rested && -q.dy > REST_PX && !fast) ? "switcher" : -q.dy > HOME_PX || fast ? "home" : "cancel");
	};
	const up = (e: PointerEvent) => {
		if (!p || e.pointerId !== p.id) return;
		const q = p, dt = performance.now() - q.t;
		clearTimeout(rest);
		if (!q.done) {
			if (!q.axis) {
				if (dt < TAP_MS) {
					const now = performance.now();
					if (now - lastTap < DOUBLE_MS) { clearTimeout(single); lastTap = 0; h.doubleTap(); }
					else { lastTap = now; single = setTimeout(() => h.tap(), DOUBLE_MS); }
				}
				q.done = true;
			} else if (q.axis === "h") {
				q.done = true;
				if (Math.abs(q.dx) > SIDE_PX) h.end(q.dx > 0 ? "back" : "forward");
			} else vertical(q);
		}
		p = null;
	};
	// The browser took the pointer (iOS does for its own gestures near the screen's edge, or a long press):
	// a swipe up that had gone far enough still counts, as it would on release.
	const cancel = (e: PointerEvent) => {
		if (!p || e.pointerId !== p.id) return;
		if (p.axis === "v") vertical(p);
		else finish("cancel");
		p = null;
	};
	el.addEventListener("pointerdown", down);
	el.addEventListener("pointermove", move);
	el.addEventListener("pointerup", up);
	el.addEventListener("pointercancel", cancel);
	return () => {
		clearTimeout(rest);
		clearTimeout(single);
		el.removeEventListener("pointerdown", down);
		el.removeEventListener("pointermove", move);
		el.removeEventListener("pointerup", up);
		el.removeEventListener("pointercancel", cancel);
	};
}

export interface PullHandlers {
	/** Whether a pull may start at this pointer (where it went down). */
	may?(e: PointerEvent): boolean;
	/** The pull's distance down (px), or null once released. */
	follow(dy: number | null, e: PointerEvent): void;
	/** Released: open it (past PULL_OPEN or flung) or not. */
	end(open: boolean, e: PointerEvent): void;
	/** Pull up (negative) rather than down: for closing a panel. */
	up?: boolean;
}

export function attachPullDown(el: HTMLElement, h: PullHandlers): () => void {
	let p: { id: number; x: number; y: number; t: number; pulling: boolean } | null = null;
	const sign = h.up ? -1 : 1;
	const down = (e: PointerEvent) => {
		if (e.button !== 0 || p || (h.may && !h.may(e))) return;
		p = { id: e.pointerId, x: e.clientX, y: e.clientY, t: performance.now(), pulling: false };
	};
	const move = (e: PointerEvent) => {
		if (!p || e.pointerId !== p.id) return;
		const dy = (e.clientY - p.y) * sign, dx = e.clientX - p.x;
		if (!p.pulling) {
			if (dy > SLOP && dy > Math.abs(dx)) {
				p.pulling = true;
				try { el.setPointerCapture(e.pointerId); } catch {}
			} else if (Math.hypot(dx, dy) > SLOP * 2) { p = null; return; }
			else return;
		}
		e.preventDefault();
		h.follow(Math.max(0, dy), e);
	};
	const up = (e: PointerEvent) => {
		if (!p || e.pointerId !== p.id) return;
		const q = p;
		p = null;
		if (!q.pulling) return;
		// The click this release makes (on a button under it) is the pull's, not the button's.
		const eat = (ev: Event) => { ev.stopPropagation(); ev.preventDefault(); };
		addEventListener("click", eat, { capture: true, once: true });
		setTimeout(() => removeEventListener("click", eat, true), 0);
		const dy = (e.clientY - q.y) * sign, dt = performance.now() - q.t;
		h.follow(null, e);
		h.end(dy > PULL_OPEN || dy / Math.max(1, dt) > FLING, e);
	};
	const cancel = (e: PointerEvent) => {
		if (!p || e.pointerId !== p.id) return;
		const q = p;
		p = null;
		if (q.pulling) { h.follow(null, e); h.end(false, e); }
	};
	el.addEventListener("pointerdown", down);
	el.addEventListener("pointermove", move);
	el.addEventListener("pointerup", up);
	el.addEventListener("pointercancel", cancel);
	return () => {
		el.removeEventListener("pointerdown", down);
		el.removeEventListener("pointermove", move);
		el.removeEventListener("pointerup", up);
		el.removeEventListener("pointercancel", cancel);
	};
}
