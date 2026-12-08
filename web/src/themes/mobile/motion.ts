// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The mobile themes' window motion, on the windows' own elements (#win-<id>,
// components/Window.tsx), as phones move their apps:
// - followBar(): while the home bar is swiped up, the app shown shrinks
//   under the pointer, rounding its corners; releaseBar() then lets the
//   switcher take it (its cards, Switcher.tsx), sends it home, or puts it
//   back;
// - goHomeAnimated(): home (state.ts goHome()), the app shrinking into its
//   icon on the home screen (or towards the bottom when it has none there);
// - useOpenZoom(): a window shown from home grows out of the icon it was
//   opened from (state.ts markFrom()), else in from slightly smaller.
// Transforms and opacity only, on inline styles that are removed when the
// motion ends (and when the theme goes); with prefers-reduced-motion
// nothing moves. A window that was measured under a transform measures
// again (wmfx.ts FX_END: a terminal's cell size).
import { useEffect } from "react";
import { reducedMotion } from "../../hooks.ts";
import { isVisible, wm$ } from "../../wm.ts";
import { FX_END } from "../../wmfx.ts";
import { current, goHome, isHome, takeFrom } from "./state.ts";

const EASE = "cubic-bezier(.2,.8,.2,1)";
const winEl = (id: string | null) => (id ? document.getElementById(`win-${id}`) : null);

/** The inline styles motion sets on a window, and their removal. */
const PROPS = ["transform", "transform-origin", "transition", "opacity", "border-radius", "overflow", "visibility"];
export function clearMotion(el: HTMLElement): void {
	for (const p of PROPS) el.style.removeProperty(p);
	el.dispatchEvent(new CustomEvent(FX_END, { bubbles: true }));
}

/** The window followed by a swipe on the home bar, while it lasts. */
let followed: HTMLElement | null = null;

/** The swipe's place (dx, dy from where it started; dy negative up): the shown app shrinks with it. */
export function followBar(d: { dx: number; dy: number } | null): void {
	if (!d || reducedMotion() || !wm$.get().compact) return;
	const el = followed ?? winEl(current());
	if (!el) return;
	followed = el;
	const r = el.offsetWidth, h = el.offsetHeight;
	const p = Math.min(1, -d.dy / Math.max(1, innerHeight * 0.6));
	const k = 1 - p * 0.5;
	// Its bottom centre follows the pointer (damped), from the top left corner (origin 0 0, as the switcher's cards).
	const left = el.offsetLeft, top = el.offsetTop;
	const cx = left + r / 2 + d.dx * 0.6, bottom = top + h + d.dy * 0.7;
	el.style.transformOrigin = "0 0";
	el.style.transition = "none";
	el.style.borderRadius = `${Math.round(12 + p * 30)}px`;
	el.style.overflow = "hidden";
	el.style.transform = `translate(${cx - (r * k) / 2 - left}px, ${bottom - h * k - top}px) scale(${k})`;
}

/** The swipe ended: `to` the switcher (it takes the window where it is), home, or back to its place. */
export function releaseBar(to: "switcher" | "home" | "cancel"): void {
	const el = followed;
	followed = null;
	if (!el) { if (to === "home") goHomeAnimated(); return; }
	if (to === "switcher") return;
	if (to === "home") { goHomeAnimated(el); return; }
	el.style.transition = `transform 260ms ${EASE}, border-radius 260ms ${EASE}`;
	el.style.transform = "";
	el.style.borderRadius = "";
	setTimeout(() => clearMotion(el), 280);
}

/** Home, the app shown shrinking into its icon (`el`: the window, if a swipe already moved it). */
export function goHomeAnimated(el?: HTMLElement | null): void {
	const id = current();
	el ??= winEl(id);
	const meta = id ? wm$.get().windows.find((w) => w.id === id)?.meta : undefined;
	// Outside compact mode the page's own effects (wmfx.ts) minimize the windows.
	if (!el || reducedMotion() || !wm$.get().compact) { goHome(); if (el && wm$.get().compact) clearMotion(el); return; }
	// Hidden by goHome() at once (the window manager's state); drawn while it flies.
	el.style.visibility = "visible";
	const start = el.style.transform || "none";
	goHome();
	requestAnimationFrame(() => {
		const x = el.offsetLeft, y = el.offsetTop, w = el.offsetWidth, h = el.offsetHeight;
		const icon = meta && document.querySelector(`[data-m-home] [data-app="${CSS.escape(meta.id)}"] .m-icon`)?.getBoundingClientRect();
		const ws = el.offsetParent?.getBoundingClientRect() ?? new DOMRect();
		const target = icon && icon.width ? icon : new DOMRect(ws.left + w / 2 - 30, innerHeight - 140, 60, 60);
		const k = target.width / w;
		const to = `translate(${target.left - ws.left - x}px, ${target.top - ws.top - y + (target.height - h * k) / 2}px) scale(${k})`;
		el.style.transformOrigin = "0 0";
		el.style.overflow = "hidden";
		const a = el.animate([
			{ transform: start, opacity: 1, borderRadius: el.style.borderRadius || "12px" },
			{ transform: to, opacity: 0, borderRadius: `${Math.round(14 / k)}px` },
		], { duration: 320, easing: EASE, fill: "forwards" });
		const done = () => { a.cancel(); clearMotion(el); };
		a.onfinish = done;
		setTimeout(done, 600);
	});
}

/**
 * A window shown from home grows out of the icon it was opened from (else
 * in from 92 %). Mounted by a theme's part; it follows the window manager
 * while mounted.
 */
export function useOpenZoom(): void {
	useEffect(() => {
		let home = isHome();
		return wm$.subscribe(() => {
			const s = wm$.get(), was = home;
			home = isHome(s);
			if (!was || home || reducedMotion() || !s.compact) return;
			const id = current(s);
			const el = winEl(id);
			const w = id ? s.windows.find((x) => x.id === id) : undefined;
			if (!el || !w || !isVisible(w, s)) return;
			const from = takeFrom();
			requestAnimationFrame(() => {
				const r = el.getBoundingClientRect();
				if (!r.width) return;
				const frames: Keyframe[] = from && from.width
					? [{ transform: `translate(${from.left - r.left}px, ${from.top - r.top}px) scale(${from.width / r.width}, ${from.height / r.height})`, opacity: 0.4, borderRadius: `${Math.round(14 * r.width / from.width)}px` },
						{ transform: "none", opacity: 1, borderRadius: "0px" }]
					: [{ transform: "scale(.92)", opacity: 0 }, { transform: "none", opacity: 1 }];
				el.style.transformOrigin = "0 0";
				el.style.overflow = "hidden";
				const a = el.animate(frames, { duration: from ? 380 : 240, easing: EASE });
				const done = () => clearMotion(el);
				a.onfinish = done;
				a.oncancel = done;
			});
		});
	}, []);
}
