// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The window manager's few DOM helpers, for a UI in a browser: measure the
// workspace's element (attachWorkspace()) and follow a pointer press for a
// move or a resize (startMove(), startResize()). They only feed the window
// manager (wm.ts setArea(), setOrigin(), beginMove(), beginResize()), which
// has no DOM of its own; nothing here runs at import, so the module loads
// under plain Node too.
import type { AnyWindowSpec, Drag, Edge, WindowManager } from "./wm.ts";

/** A pointer press to follow: a pointerdown event (the DOM's, or a framework's). */
export interface Press {
	pointerId: number;
	clientX: number;
	clientY: number;
	/** Only the primary button (0) starts a drag. */
	button?: number;
	/** The element that takes the pointer capture. */
	target: EventTarget | null;
}

/**
 * Measure `el` as the workspace: its size now and on every resize
 * (ResizeObserver), and its place on the page at each pointer move.
 * Returns the detach.
 */
export function attachWorkspace(wm: WindowManager<AnyWindowSpec>, el: HTMLElement): () => void {
	wm.setArea(el.clientWidth, el.clientHeight);
	wm.setOrigin(() => { const r = el.getBoundingClientRect(); return { x: r.left, y: r.top }; });
	const ro = typeof ResizeObserver === "function" ? new ResizeObserver(() => wm.setArea(el.clientWidth, el.clientHeight)) : null;
	ro?.observe(el);
	return () => { ro?.disconnect(); wm.setOrigin(null); };
}

/** followDrag()'s options. */
export interface FollowOptions {
	/** Esc cancels the drag (Drag.cancel(): the window goes back). */
	escape?: boolean;
	/** The drag ended: `moved` false for a tap, true for a move or a cancel. */
	done?(moved: boolean): void;
}

/**
 * Follow a press with pointer capture until it is released, feeding `drag`
 * the pointer's places at most once a frame. Mouse, touch and pen alike.
 * The listeners are on the window, not on the pressed element: the capture
 * only keeps the events coming while the pointer is outside the page, and
 * losing it does not end the drag. Returns a cancel: it ends the follow at
 * once (Drag.cancel()), done(true).
 */
export function followDrag(drag: Drag, press: Press, opts: FollowOptions = {}): () => void {
	const el = press.target as Element | null;
	try { el?.setPointerCapture(press.pointerId); } catch { /* the pointer is gone already */ }
	let last = { x: press.clientX, y: press.clientY }, raf = 0, over = false;
	const frame = typeof requestAnimationFrame === "function" ? requestAnimationFrame : (f: () => void) => setTimeout(f, 16) as unknown as number;
	const unframe = typeof cancelAnimationFrame === "function" ? cancelAnimationFrame : (h: number) => clearTimeout(h);
	const onMove = (ev: PointerEvent) => {
		if (ev.pointerId !== press.pointerId) return;
		last = { x: ev.clientX, y: ev.clientY };
		raf ||= frame(() => { raf = 0; drag.move(last); });
	};
	const finish = (cancel: boolean) => {
		if (over) return;
		over = true;
		removeEventListener("pointermove", onMove, true);
		removeEventListener("pointerup", end, true);
		removeEventListener("pointercancel", end, true);
		removeEventListener("keydown", onKey, true);
		try { el?.releasePointerCapture(press.pointerId); } catch { /* not held */ }
		if (raf) { unframe(raf); raf = 0; if (!cancel) drag.move(last); }
		if (cancel) { drag.cancel(); opts.done?.(true); return; }
		const moved = drag.end(); // always: it ends the drag even when nobody waits for done
		opts.done?.(moved);
	};
	const end = (ev: PointerEvent) => { if (ev.pointerId === press.pointerId) finish(false); };
	const onKey = (ev: KeyboardEvent) => {
		if (ev.key !== "Escape") return;
		ev.preventDefault();
		ev.stopImmediatePropagation();
		finish(true);
	};
	addEventListener("pointermove", onMove, true);
	addEventListener("pointerup", end, true);
	addEventListener("pointercancel", end, true);
	if (opts.escape) addEventListener("keydown", onKey, true);
	return () => finish(true);
}

/**
 * Move the window with the pointer (its title bar, or an app's own
 * decorations: xdg_toplevel.move). A tiled or maximized window is restored
 * to its own size under the pointer; it snaps where it is released (wm.ts);
 * Esc puts it back. Returns the cancel, or null when nothing is followed
 * (not the primary button, compact mode, no such window).
 */
export function startMove(wm: WindowManager<AnyWindowSpec>, id: string, press: Press, done?: (moved: boolean) => void): (() => void) | null {
	if ((press.button !== undefined && press.button !== 0) || !press.target) return null;
	const drag = wm.beginMove(id, { x: press.clientX, y: press.clientY });
	return drag ? followDrag(drag, press, { escape: true, done }) : null;
}

/** Resize the window from an edge or corner with the pointer (xdg_toplevel.resize). As startMove(): Esc puts it back. */
export function startResize(wm: WindowManager<AnyWindowSpec>, id: string, edge: Edge, press: Press, done?: (moved: boolean) => void): (() => void) | null {
	if ((press.button !== undefined && press.button !== 0) || !press.target) return null;
	const drag = wm.beginResize(id, edge, { x: press.clientX, y: press.clientY });
	return drag ? followDrag(drag, press, { escape: true, done }) : null;
}
