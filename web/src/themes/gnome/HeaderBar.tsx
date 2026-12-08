// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// A window's title bar under the GNOME theme (themes/types.ts WindowTitle):
// a libadwaita header bar. The title centred and bold; the window
// controls at the right end as libadwaita's (round 24 px buttons over a
// 34 px target): minimize and maximize where the page's window manager has
// them (a minimized window comes back from the overview), close as GNOME's
// default. Unfocused (backdrop) the bar takes the window's colour and its
// content dims, as GTK's :backdrop. A right click on the bar opens the
// window menu (winmenu.tsx windowItems(), as the page's top bar menu has
// it); a drag moves the window and a double click maximizes it
// (onTitleDown, Window.tsx). Compact mode: a slim bar, the title (or the
// app's tab strip, titleContent, in its place) and close.
//
// A window with a tab strip (titleContent: the Terminal windows') is drawn
// as Ptyxis, GNOME's terminal (ptyxis-window.ui): the strip's + as the
// New Terminal button at the start of the bar (TabsLook part "new"), the
// active tab's title, the Main Menu button at the end (here the window's
// menu), and under the bar an AdwTabBar (part "tabs"; theme.css), shown
// only with more than one tab, as Ptyxis shows it (by CSS, so nothing
// remounts); its free space moves the window too, as a GTK window handle.
import { useState, type MouseEvent as ReactMouseEvent, type ReactNode } from "react";
import { Menu, type MenuClose } from "../../components/Menu.tsx";
import { TabsLook, type TabsLookValue } from "../../components/Tabs.tsx";
import type { WindowTitleProps } from "../types.ts";
import { windowItems } from "../../winmenu.tsx";
import { wm } from "../../wm.ts";
import { Sym, type SymName } from "./icons.tsx";

const keepFocus = (e: ReactMouseEvent) => e.preventDefault();

function Control({ label, icon, onClick }: { label: string; icon: SymName; onClick: () => void }) {
	return (
		<button type="button" title={label} aria-label={label} onClick={onClick} className="gn-wc-btn">
			<span className="gn-wc-face"><Sym name={icon} /></span>
		</button>
	);
}

const NEW_TAB: TabsLookValue = { part: "new", newContent: <Sym name="tab-new" /> };
const TAB_BAR: TabsLookValue = { part: "tabs", closeContent: <Sym name="window-close" /> };

export function HeaderBar({ win, focused, compact, fixed, closable, onTitleDown }: WindowTitleProps) {
	const [menu, setMenu] = useState<{ at: DOMRect; point: boolean } | null>(null);
	const onMenu = (e: ReactMouseEvent) => {
		if ((e.target as Element).closest("button, [role='tab']")) return;
		e.preventDefault();
		setMenu({ at: new DOMRect(e.clientX, e.clientY, 0, 0), point: true });
	};
	// Ptyxis's layout for a window with tabs (not in the compact bar, which has room for the strip only).
	const tabs = compact ? undefined : win.titleContent;
	const title: ReactNode = compact && win.titleContent
		? <div className="gn-hb-content">{win.titleContent}</div>
		: <span className="gn-hb-title">{win.title}</span>;
	const items = menu ? windowItems(win.id) : null;
	return (
		<>
		<header className={compact ? "gn-headerbar gn-hb-compact" : "gn-headerbar"} data-backdrop={!focused || undefined} data-tabs={tabs ? "" : undefined}
			onPointerDown={compact ? undefined : onTitleDown} onMouseDown={keepFocus} onContextMenu={onMenu}>
			<div className="gn-hb-start">
				{tabs && <TabsLook.Provider value={NEW_TAB}>{tabs}</TabsLook.Provider>}
			</div>
			{title}
			<div className="gn-hb-end">
				{tabs && (
					<button type="button" title="Main Menu" aria-label="Main Menu" aria-haspopup="menu" className="gn-hb-btn"
						onClick={(e) => { const r = e.currentTarget.getBoundingClientRect(); setMenu({ at: new DOMRect(r.left, r.bottom + 4, 0, 0), point: true }); }}>
						<Sym name="open-menu" />
					</button>
				)}
				{!compact && <Control label="Minimize" icon="window-minimize" onClick={() => wm.minimize(win.id)} />}
				{!compact && !fixed && (
					<Control label={win.maximized ? "Restore" : "Maximize"} icon={win.maximized ? "window-restore" : "window-maximize"} onClick={() => wm.maximize(win.id)} />
				)}
				{closable && <Control label="Close" icon="window-close" onClick={() => wm.close(win.id)} />}
			</div>
		</header>
		{tabs && (
			<div className="gn-tabbar" data-backdrop={!focused || undefined} onPointerDown={onTitleDown} onMouseDown={keepFocus} onContextMenu={onMenu}>
				<TabsLook.Provider value={TAB_BAR}>{tabs}</TabsLook.Provider>
			</div>
		)}
		{/* Outside the bar: React would bubble the menu's presses to the bar's move handler. */}
		{menu && items && <Menu id="gn-window-menu" label={win.title} items={items} anchor={menu.at} point={menu.point} onClose={(_how: MenuClose) => setMenu(null)} />}
		</>
	);
}
