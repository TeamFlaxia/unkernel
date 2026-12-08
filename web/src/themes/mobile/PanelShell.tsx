// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The frame of the mobile themes' system panel (StatusBar.tsx Panel): over
// the whole page (portaled into <body>, under the menus and the toast), its
// content on a blurred, dimmed copy of what is under it. It closes as the
// page's popovers do (ControlCenter.tsx BarPopover): Esc wherever the focus
// is, a tap on its empty space, picking an item (pick() closes it, then runs
// the item); and by a swipe up on it. While it is being pulled down it
// follows the pull (--m-pull, 0 to 1, for the stylesheet). The arrow keys,
// Tab, Home and End move between its buttons; a press on a button keeps the
// focus where it was (the terminal). data-tb-pop: the page's keyboard
// routing (focus.ts) counts it as one of the bars' popovers.
import { useEffect, useRef, type CSSProperties, type KeyboardEvent, type ReactNode } from "react";
import { createPortal } from "react-dom";
import type { MenuItem } from "../../components/Menu.tsx";
import { attachPullDown } from "./gestures.ts";
import type { PanelProps } from "./StatusBar.tsx";

export function PanelShell({ id, label, pull, kb, onClose, className = "", children }: Omit<PanelProps, "onApplet" | "inside"> & {
	id: string; label: string; className?: string; children: (pick: (it: Pick<MenuItem, "run">) => void) => ReactNode;
}) {
	const box = useRef<HTMLDivElement>(null);
	const close = useRef(onClose);
	close.current = onClose;
	const buttons = () => [...(box.current?.querySelectorAll<HTMLElement>("button:not(:disabled), [role=switch]") ?? [])];
	useEffect(() => { if (kb) buttons()[0]?.focus({ preventScroll: true }); }, [kb]);
	useEffect(() => {
		const key = (e: globalThis.KeyboardEvent) => {
			if (e.key !== "Escape" || e.ctrlKey || e.altKey || e.metaKey || e.shiftKey) return;
			e.preventDefault();
			e.stopImmediatePropagation();
			close.current("key");
		};
		addEventListener("keydown", key, true);
		return () => removeEventListener("keydown", key, true);
	}, []);
	// A swipe up on it closes it; while it is pulled down nothing else.
	useEffect(() => {
		const el = box.current;
		if (!el || pull != null) return;
		return attachPullDown(el, {
			up: true,
			may: (e) => !(e.target as Element).closest("input, [role=slider], .m-scroll"),
			follow: (dy) => { el.style.setProperty("--m-lift", dy == null ? "0px" : `${-dy}px`); },
			end: (o) => { el.style.removeProperty("--m-lift"); if (o) close.current("away"); },
		});
	}, [pull == null]);
	const onKey = (e: KeyboardEvent<HTMLDivElement>) => {
		const list = buttons(), i = list.indexOf(document.activeElement as HTMLElement);
		const go = (n: number) => list[(n + list.length) % list.length]?.focus({ preventScroll: false });
		switch (e.key) {
			case "ArrowDown": case "ArrowRight": go(i + 1); break;
			case "ArrowUp": case "ArrowLeft": go(i < 0 ? -1 : i - 1); break;
			case "Tab": go(e.shiftKey ? (i < 0 ? -1 : i - 1) : i + 1); break;
			case "Home": go(0); break;
			case "End": go(-1); break;
			default: return;
		}
		e.preventDefault();
		e.stopPropagation();
	};
	const pick = (it: Pick<MenuItem, "run">) => { close.current("pick"); it.run(); };
	const p = pull == null ? 1 : Math.min(1, pull / Math.max(1, innerHeight * 0.35));
	return createPortal(
		<div ref={box} id={id} role="dialog" aria-label={label} data-tb-pop="" data-pulling={pull != null || undefined}
			className={`m-panel ${className}`} style={{ "--m-pull": p } as CSSProperties}
			onKeyDown={onKey} onContextMenu={(e) => e.preventDefault()}
			onMouseDown={(e) => { if ((e.target as Element).closest("button")) e.preventDefault(); }}
			onClick={(e) => { if (e.target === e.currentTarget || (e.target as Element).hasAttribute("data-m-empty")) close.current("away"); }}>
			{children(pick)}
		</div>,
		document.body,
	);
}
