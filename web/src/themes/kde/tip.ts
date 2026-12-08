// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The panel's tooltips, as Plasma's (PlasmaCore.ToolTipArea): a plasmoid
// popup's surface above the item under a mouse, its name over a quieter
// subtext, shown after the mouse has rested DELAY ms; with one shown, the
// next item's shows at once. One element (#kde-tip, in <body>) for the
// panel; an item names its tip with data-tip and data-tip-sub. A press, a
// popup or a menu opening, the pointer leaving the item, or Esc hides it.
import { useEffect, type RefObject } from "react";

const DELAY = 700, GAP = 8, EDGE = 8;

export function usePanelTips(root: RefObject<HTMLElement | null>): void {
	useEffect(() => {
		const host = root.current;
		if (!host) return;
		const tip = document.createElement("div");
		tip.id = "kde-tip";
		tip.setAttribute("aria-hidden", "true");
		tip.append(document.createElement("b"), document.createElement("span"));
		document.body.append(tip);
		let item: HTMLElement | null = null, timer = 0, shown = false;
		const hide = () => { clearTimeout(timer); item = null; shown = false; tip.removeAttribute("data-show"); };
		const show = () => {
			if (!item?.isConnected || document.querySelector('[role="menu"], [data-tb-pop], #kde-kickoff, #dock-stack')) { hide(); return; }
			const [title, sub] = tip.children as unknown as [HTMLElement, HTMLElement];
			title.textContent = item.dataset.tip ?? "";
			sub.textContent = item.dataset.tipSub ?? "";
			sub.hidden = !item.dataset.tipSub;
			tip.style.left = "0px";
			tip.setAttribute("data-show", "");
			const r = item.getBoundingClientRect(), w = tip.offsetWidth, h = tip.offsetHeight;
			const x = Math.min(Math.max(EDGE, r.left + r.width / 2 - w / 2), innerWidth - EDGE - w);
			const y = Math.max(EDGE, (host.getBoundingClientRect().top || r.top) - GAP - h);
			tip.style.left = `${Math.round(x)}px`;
			tip.style.top = `${Math.round(y)}px`;
			shown = true;
		};
		const over = (e: PointerEvent) => {
			if (e.pointerType !== "mouse" || e.buttons) return;
			const el = (e.target as Element | null)?.closest?.<HTMLElement>("[data-tip]") ?? null;
			if (el === item) return;
			clearTimeout(timer);
			if (!el) { hide(); return; }
			item = el;
			if (shown) show();
			else timer = window.setTimeout(show, DELAY);
		};
		const leave = () => hide();
		const key = (e: KeyboardEvent) => { if (e.key === "Escape") hide(); };
		host.addEventListener("pointerover", over);
		host.addEventListener("pointerleave", leave);
		host.addEventListener("pointerdown", hide, true);
		addEventListener("keydown", key, true);
		return () => {
			hide();
			tip.remove();
			host.removeEventListener("pointerover", over);
			host.removeEventListener("pointerleave", leave);
			host.removeEventListener("pointerdown", hide, true);
			removeEventListener("keydown", key, true);
		};
	}, [root]);
}
