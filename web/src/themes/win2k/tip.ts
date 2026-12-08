// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The classic tooltips (theme.css #w2k-tip: the Info colours, a black 1 px
// edge): one element in <body>, for the taskbar, the Start menu and the
// desktop's icons. An item names its tip with data-tip (and an optional
// second line, data-tip-sub). It shows once a mouse has rested on the item
// DELAY ms (at once while another tip shows), under the pointer (above the
// item when that would leave the page: the taskbar's), and goes after
// SHOW_MS, on a press, a menu opening, the pointer leaving the item, or Esc.
import { useEffect, type RefObject } from "react";

const DELAY = 500, SHOW_MS = 5000, EDGE = 2;

let tip: HTMLDivElement | null = null;
let users = 0;

export function useTips(root: RefObject<HTMLElement | null>, active = true): void {
	useEffect(() => {
		const host = root.current;
		if (!host || !active) return;
		if (!tip) {
			tip = document.createElement("div");
			tip.id = "w2k-tip";
			tip.setAttribute("aria-hidden", "true");
			tip.append(document.createElement("span"), document.createElement("span"));
			document.body.append(tip);
		}
		users++;
		const el = tip;
		let item: HTMLElement | null = null, timer = 0, life = 0, shown = false, x = 0, y = 0;
		const hide = () => { clearTimeout(timer); clearTimeout(life); item = null; shown = false; el.removeAttribute("data-show"); };
		const show = () => {
			if (!item?.isConnected || document.querySelector('[role="menu"]:not(.w2k-sm-panel), [data-tb-pop]')) { hide(); return; }
			const [a, b] = el.children as unknown as [HTMLElement, HTMLElement];
			a.textContent = item.dataset.tip ?? "";
			b.textContent = item.dataset.tipSub ?? "";
			b.hidden = !item.dataset.tipSub;
			el.style.left = "0px";
			el.style.top = "0px";
			el.setAttribute("data-show", "");
			const w = el.offsetWidth, h = el.offsetHeight, ir = item.getBoundingClientRect();
			let top = y + 20;
			if (top + h > innerHeight - EDGE) top = ir.top - h - 2;
			const left = Math.min(Math.max(EDGE, x), innerWidth - EDGE - w);
			el.style.left = `${Math.round(left)}px`;
			el.style.top = `${Math.round(Math.max(EDGE, top))}px`;
			shown = true;
			clearTimeout(life);
			life = window.setTimeout(() => { if (item) { el.removeAttribute("data-show"); shown = false; } }, SHOW_MS);
		};
		const over = (e: PointerEvent) => {
			if (e.pointerType !== "mouse" || e.buttons) return;
			x = e.clientX; y = e.clientY;
			const t = (e.target as Element | null)?.closest?.<HTMLElement>("[data-tip]") ?? null;
			if (t === item) return;
			clearTimeout(timer);
			if (!t || !host.contains(t)) { hide(); return; }
			item = t;
			if (shown) show();
			else timer = window.setTimeout(show, DELAY);
		};
		const move = (e: PointerEvent) => { if (!shown) { x = e.clientX; y = e.clientY; } };
		const leave = () => hide();
		const key = (e: KeyboardEvent) => { if (e.key === "Escape") hide(); };
		host.addEventListener("pointerover", over);
		host.addEventListener("pointermove", move);
		host.addEventListener("pointerleave", leave);
		host.addEventListener("pointerdown", hide, true);
		addEventListener("keydown", key, true);
		return () => {
			hide();
			host.removeEventListener("pointerover", over);
			host.removeEventListener("pointermove", move);
			host.removeEventListener("pointerleave", leave);
			host.removeEventListener("pointerdown", hide, true);
			removeEventListener("keydown", key, true);
			if (--users === 0) { el.remove(); tip = null; }
		};
	}, [root, active]);
}
