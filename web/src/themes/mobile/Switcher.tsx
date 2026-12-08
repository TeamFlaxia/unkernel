// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The mobile themes' app switcher (iOS's) and recents (Android's), while
// mobile$ `overlay` is "switcher" (state.ts): every window as a card, live
// (the windows' own elements, #win-<id>, scaled into place by an inline
// transform, as the GNOME theme's overview does; the stylesheets show the
// hidden ones while .m-switcher is in the page), in a row from the least
// recently used (left) to the most (right), the one that was shown centred.
// - Sideways: a drag (the row scrolls, snapping to a card) or the arrow keys.
// - A tap on a card (or Enter) shows its window (state.ts switchTo()), the
//   card growing back into place.
// - A card swiped up (or its close button, or Delete) closes its window
//   (wm.ts close(): a Terminal window asks first while its shell runs); one
//   that cannot close (the console) springs back.
// - A tap on the empty space, or the home bar, goes home; Esc goes back to
//   the window that was shown.
// - `clearAll`: Android's Clear all, under the cards (.m-sw-actions), closing
//   every window that can close.
// Over the home screen and under the windows, a dimmed blur of the wallpaper
// (.m-sw-backdrop); over the windows, the cards' labels and their hit areas
// (.m-switcher). Unmounting (a pick, a switch of theme) takes every
// transform away again (motion.ts clearMotion()).
import { useCallback, useEffect, useLayoutEffect, useRef, useState, type CSSProperties, type PointerEvent as ReactPointerEvent, type ReactNode } from "react";
import { createPortal } from "react-dom";
import { MetaIcon } from "../../components/icons.tsx";
import { reducedMotion } from "../../hooks.ts";
import { useWm, wm, wm$ } from "../../wm.ts";
import { clearMotion } from "./motion.ts";
import { current, goHome, mobile$, recents, setOverlay, switchTo, useMobile } from "./state.ts";

export interface SwitcherProps {
	variant: "ios" | "android";
	/** A card's height as a share of the page's (its width follows its window's shape). */
	scale: number;
	/** The distance between two cards' centres as a share of a card's width (under 1: they overlap, iOS's deck). */
	step: number;
	/** A card's corner radius, px on screen. */
	radius: number;
	/** The row's own controls (Android's Clear all), or none. */
	clearAll?: ReactNode;
	/** What the row says without windows. */
	empty: string;
	/** The close button's face. */
	closeFace: ReactNode;
}

const EASE = "cubic-bezier(.2,.8,.2,1)";
const MS = 300;
const winEl = (id: string) => document.getElementById(`win-${id}`);

export function Switcher(props: SwitcherProps) {
	const open = useMobile((s) => s.overlay === "switcher");
	return open ? <SwitcherView {...props} /> : null;
}

function SwitcherView({ variant, scale, step, radius, clearAll, empty, closeFace }: SwitcherProps) {
	const windows = useWm((s) => s.windows);
	const order = useWm((s) => s.order);
	// Least recent first: the row's left end.
	const ids = recents().reverse();
	void windows; void order;
	const strip = useRef<HTMLDivElement>(null);
	const root = useRef<HTMLDivElement>(null);
	const [vw, setVw] = useState(innerWidth);
	const [vh, setVh] = useState(innerHeight);
	const from = useRef<string | null>(current());
	const [sel, setSel] = useState<string | null>(from.current ?? ids[ids.length - 1] ?? null);
	const leaving = useRef(false);
	/** Per window: an extra lift while it is swiped up (px), and whether it flies away. */
	const lift = useRef(new Map<string, number>());

	// Sizes: a card's height is a share of the page's; the row's step from a phone-shaped card.
	const cardH = Math.round(vh * scale);
	const cardW = Math.round(cardH * (vw / Math.max(1, vh)));
	const slot = Math.round(cardW * step);
	const pad = Math.max(0, Math.round((vw - slot) / 2));

	useEffect(() => {
		const r = () => { setVw(innerWidth); setVh(innerHeight); };
		addEventListener("resize", r);
		return () => removeEventListener("resize", r);
	}, []);

	/** Where card i's box is on the page now (its slot under the scroll). */
	const boxOf = useCallback((i: number) => {
		const sl = strip.current?.scrollLeft ?? 0;
		const cx = pad + i * slot + slot / 2 - sl;
		const top = Math.round((vh - cardH) / 2) - (variant === "android" ? 16 : 0);
		return { left: cx - cardW / 2, top, w: cardW, h: cardH };
	}, [pad, slot, vh, cardH, cardW, variant]);

	/** Every window's transform for the row as it is now (`anim`: eased). */
	const layout = useCallback((anim = false) => {
		const ws = document.getElementById("workspace")?.getBoundingClientRect();
		if (!ws) return;
		ids.forEach((id, i) => {
			const el = winEl(id);
			if (!el) return;
			const b = boxOf(i);
			const w = el.offsetWidth, h = el.offsetHeight;
			if (!w || !h) return;
			const k = Math.min(b.w / w, b.h / h);
			const x = b.left + (b.w - w * k) / 2 - ws.left - el.offsetLeft;
			const y = b.top + (b.h - h * k) / 2 - ws.top - el.offsetTop + (lift.current.get(id) ?? 0);
			el.style.transformOrigin = "0 0";
			el.style.overflow = "hidden";
			el.style.borderRadius = `${Math.round(radius / k)}px`;
			el.style.transition = anim && !reducedMotion() ? `transform ${MS}ms ${EASE}, border-radius ${MS}ms ${EASE}, opacity ${MS}ms` : "none";
			el.style.transform = `translate(${x}px, ${y}px) scale(${k})`;
			el.style.opacity = String(Math.max(0, 1 + (lift.current.get(id) ?? 0) / (cardH * 1.4)));
		});
	}, [ids.join(","), boxOf, radius, cardH]);

	// Into place: the row scrolled to the shown window, the cards easing out of the windows.
	useLayoutEffect(() => {
		const i = Math.max(0, sel ? ids.indexOf(sel) : ids.length - 1);
		if (strip.current) strip.current.scrollLeft = i * slot;
		layout(true);
		root.current?.focus({ preventScroll: true });
		// eslint-disable-next-line react-hooks/exhaustive-deps
	}, []);
	// Again on any change of the windows or the sizes.
	useLayoutEffect(() => { if (!leaving.current) layout(false); }, [layout]);

	// Gone: every window as it was.
	useEffect(() => () => {
		for (const w of wm$.get().windows) { const el = winEl(w.id); if (el) clearMotion(el); }
	}, []);

	const scrollTo = (i: number) => strip.current?.scrollTo({ left: i * slot, behavior: reducedMotion() ? "auto" : "smooth" });

	/** Show window id, its card growing into its place first. */
	const pick = (id: string) => {
		if (leaving.current) return;
		leaving.current = true;
		const el = winEl(id);
		if (!el || reducedMotion()) { switchTo(id); return; }
		for (const other of ids) if (other !== id) { const o = winEl(other); if (o) { o.style.transition = `opacity ${MS / 2}ms`; o.style.opacity = "0"; } }
		el.style.transition = `transform ${MS}ms ${EASE}, border-radius ${MS}ms ${EASE}`;
		el.style.transform = "none";
		el.style.borderRadius = "0px";
		el.style.zIndex = "1000";
		setTimeout(() => { el.style.removeProperty("z-index"); switchTo(id); }, MS);
	};
	/** Away to the home screen (`back`: to the window that was shown, if any). */
	const leave = (back: boolean) => {
		if (leaving.current) return;
		const to = back ? from.current : null;
		if (to && wm.get(to)) { pick(to); return; }
		leaving.current = true;
		for (const id of ids) { const el = winEl(id); if (el) { el.style.transition = `opacity ${MS / 2}ms`; el.style.opacity = "0"; } }
		setTimeout(() => { setOverlay(null); goHome(); }, reducedMotion() ? 0 : MS / 2);
	};
	/** Close window id: it flies up; one that may not close springs back. */
	const close = (id: string) => {
		const w = wm.get(id);
		if (!w) return;
		if (w.closable === false) { bounce(id); return; }
		lift.current.set(id, -vh);
		layout(true);
		setTimeout(() => {
			void wm.close(id);
			lift.current.delete(id);
			const el = winEl(id);
			// Asked and kept (a running shell): back into its place.
			if (el && wm.get(id)) { el.style.opacity = "1"; layout(true); }
			if (!wm$.get().windows.length) leave(false);
		}, reducedMotion() ? 0 : MS);
	};
	const bounce = (id: string) => {
		lift.current.set(id, -40);
		layout(true);
		setTimeout(() => { lift.current.delete(id); layout(true); }, 160);
	};

	// A card's own gesture: a vertical swipe lifts it (sideways is the row's scroll); a tap picks it.
	const drag = useRef<{ id: string; x: number; y: number; t: number; axis: "v" | "h" | null } | null>(null);
	const onDown = (id: string) => (e: ReactPointerEvent) => {
		if (e.button !== 0) return;
		drag.current = { id, x: e.clientX, y: e.clientY, t: performance.now(), axis: null };
	};
	const onMove = (e: ReactPointerEvent) => {
		const d = drag.current;
		if (!d) return;
		const dx = e.clientX - d.x, dy = e.clientY - d.y;
		if (!d.axis && Math.hypot(dx, dy) > 8) {
			d.axis = Math.abs(dy) > Math.abs(dx) ? "v" : "h";
			if (d.axis === "v") try { (e.currentTarget as Element).setPointerCapture(e.pointerId); } catch {}
		}
		if (d.axis !== "v") return;
		lift.current.set(d.id, dy < 0 ? dy : dy * 0.2);
		layout(false);
	};
	const onUp = (e: ReactPointerEvent) => {
		const d = drag.current;
		drag.current = null;
		if (!d) return;
		const dy = e.clientY - d.y, dt = performance.now() - d.t;
		if (!d.axis) { if (Math.hypot(e.clientX - d.x, dy) < 10) pick(d.id); return; }
		if (d.axis !== "v") return;
		if (-dy > cardH * 0.3 || -dy / Math.max(1, dt) > 0.6) close(d.id);
		else { lift.current.delete(d.id); layout(true); }
	};
	const onCancel = () => { const d = drag.current; drag.current = null; if (d) { lift.current.delete(d.id); layout(true); } };

	const onKey = (e: React.KeyboardEvent) => {
		const i = sel ? ids.indexOf(sel) : -1;
		const go = (n: number) => { const j = Math.max(0, Math.min(ids.length - 1, n)); setSel(ids[j] ?? null); scrollTo(j); };
		switch (e.key) {
			case "ArrowLeft": go(i - 1); break;
			case "ArrowRight": go(i + 1); break;
			case "Home": go(0); break;
			case "End": go(ids.length - 1); break;
			case "Enter": case " ": if (sel) pick(sel); break;
			case "Delete": case "Backspace": if (sel) close(sel); break;
			case "Escape": leave(true); break;
			default: return;
		}
		e.preventDefault();
		e.stopPropagation();
	};
	// Esc wherever the focus is.
	useEffect(() => {
		const key = (e: KeyboardEvent) => { if (e.key === "Escape" && !root.current?.contains(e.target as Node)) { e.preventDefault(); e.stopImmediatePropagation(); leave(true); } };
		addEventListener("keydown", key, true);
		return () => removeEventListener("keydown", key, true);
	});

	const onScroll = () => {
		layout(false);
		const i = Math.round((strip.current?.scrollLeft ?? 0) / Math.max(1, slot));
		const id = ids[Math.max(0, Math.min(ids.length - 1, i))] ?? null;
		if (id !== sel) setSel(id);
	};

	return (
		<>
			{createPortal(<div className="m-sw-backdrop" aria-hidden="true" data-variant={variant} />, document.getElementById("app") ?? document.body)}
			<div ref={root} className="m-switcher" data-variant={variant} data-tb-pop="" role="dialog" aria-label={variant === "ios" ? "App Switcher" : "Recent apps"} tabIndex={-1} onKeyDown={onKey}
				style={{ "--m-card-w": `${cardW}px`, "--m-card-h": `${cardH}px`, "--m-slot": `${slot}px`, "--m-pad": `${pad}px` } as CSSProperties}
				onClick={(e) => { if (e.target === e.currentTarget || (e.target as Element).matches(".m-sw-strip, .m-sw-slot")) leave(false); }}>
				{!ids.length && <p className="m-sw-empty">{empty}</p>}
				{clearAll && ids.length > 0 && <div className="m-sw-actions" style={{ "--m-under": `${boxOf(0).top + cardH}px` } as CSSProperties}>{clearAll}</div>}
				<div ref={strip} className="m-sw-strip" onScroll={onScroll} role="listbox" aria-label="Windows" aria-orientation="horizontal">
					{ids.map((id, i) => {
						const w = wm.get(id);
						if (!w) return null;
						const b = boxOf(i);
						const top = b.top;
						return (
							<div key={id} className="m-sw-slot" role="option" aria-selected={id === sel} data-sel={id === sel || undefined} data-win={id}
								style={{ "--m-top": `${top}px` } as CSSProperties}>
								<div className="m-sw-label">
									<span className="m-sw-icon"><MetaIcon meta={w.meta} size={variant === "ios" ? 18 : 20} /></span>
									<span className="m-sw-name">{w.title}</span>
									{w.closable !== false && (
										<button type="button" className="m-sw-close" aria-label={`Close ${w.title}`} onClick={() => close(id)}>{closeFace}</button>
									)}
								</div>
								<button type="button" className="m-sw-hit" aria-label={`Show ${w.title}`}
									onPointerDown={onDown(id)} onPointerMove={onMove} onPointerUp={onUp} onPointerCancel={onCancel}
									onKeyDown={(e) => { if (e.key === "Enter" || e.key === " ") { e.preventDefault(); e.stopPropagation(); pick(id); } }}
									onClick={(e) => { if (e.detail === 0) pick(id); }} />
							</div>
						);
					})}
				</div>
			</div>
		</>
	);
}

/** The switcher's open state, for the home bar. */
export const switcherOpen = (): boolean => mobile$.get().overlay === "switcher";
