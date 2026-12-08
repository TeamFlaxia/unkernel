// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// A window's menu in the mobile themes' title bars (iOS's nav bar, Android's
// top app bar): the page's window items (winmenu.tsx windowItems(): a
// Terminal window's New Tab, New Window, Close Tab; Minimize, Close Window),
// with Home first, drawn by the page's Menu under the bar's menu button (or
// at the pointer, for a right click on the bar).
import { useState, type MouseEvent as ReactMouseEvent } from "react";
import { Menu } from "../../components/Menu.tsx";
import type { WmWindow } from "../../wm.ts";
import { windowItems } from "../../winmenu.tsx";
import { goHomeAnimated } from "./motion.ts";
import { setOverlay } from "./state.ts";

export function useWindowMenu(win: WmWindow, id: string) {
	const [at, setAt] = useState<{ r: DOMRect; point: boolean } | null>(null);
	const items = at ? windowItems(win.id, {
		first: [
			{ label: "Home Screen", run: () => goHomeAnimated() },
			{ label: "All Windows", run: () => setOverlay("switcher") },
		],
	}) : null;
	const fromButton = (e: ReactMouseEvent<HTMLElement>) => {
		const r = e.currentTarget.getBoundingClientRect();
		setAt((a) => (a ? null : { r: new DOMRect(r.right, r.bottom + 6, 0, 0), point: false }));
	};
	const onContextMenu = (e: ReactMouseEvent<HTMLElement>) => {
		if ((e.target as Element).closest("button, [role=tab]")) return;
		e.preventDefault();
		setAt({ r: new DOMRect(e.clientX, e.clientY, 0, 0), point: true });
	};
	const node = at && items && (
		<Menu id={id} label={win.title} header={win.title} items={items} anchor={at.point ? at.r : new DOMRect(at.r.left - 1, at.r.top, 1, 0)} point onClose={() => setAt(null)} />
	);
	return { open: !!at, fromButton, onContextMenu, node };
}
