// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// A window's title bar under the iOS theme (themes/types.ts WindowTitle).
// - Phone (compact): a navigation bar, the title centred in the bar's
//   weight, round glass buttons at its ends: Close at the start (where the
//   window can close), the window's menu at the end (mobile/winmenu.tsx:
//   Home Screen, All Windows, then the page's window items), and for a
//   window with tabs (a Terminal window's strip, win.titleContent) New Tab
//   beside it (TabsLook part "new"). Under the bar the tabs as a segmented
//   control (part "tabs"), shown with two tabs or more (theme.css, by CSS:
//   nothing remounts).
// - Tablet (wider): a window's bar as iPadOS draws windowed apps: the three
//   round window controls at the start (close, minimize, maximize: red,
//   yellow, green), the title centred; a drag moves the window and a double
//   tap maximizes it (onTitleDown).
// Hidden while the on-screen keyboard is up (theme.css :root.kb), where the
// terminal needs the room.
import { TabsLook, type TabsLookValue } from "../../components/Tabs.tsx";
import type { WindowTitleProps } from "../types.ts";
import { wm } from "../../wm.ts";
import { useWindowMenu } from "../mobile/winmenu.tsx";
import { Ellipsis, Grow, Minus, Plus, Shrink, XMark } from "./icons.tsx";

const keepFocus = (e: { preventDefault(): void }) => e.preventDefault();
const NEW_TAB: TabsLookValue = { part: "new", newContent: <Plus size={19} /> };
const SEGMENTS: TabsLookValue = { part: "tabs", closeContent: <XMark size={12} /> };

export function NavBar({ win, focused, compact, fixed, closable, onTitleDown }: WindowTitleProps) {
	const menu = useWindowMenu(win, "ios-window-menu");
	const tabs = win.titleContent;
	if (!compact) {
		return (
			<>
				<header className="ios-winbar" data-backdrop={!focused || undefined} onPointerDown={onTitleDown} onMouseDown={keepFocus} onContextMenu={menu.onContextMenu}>
					<div className="ios-lights">
						<button type="button" className="ios-light" data-kind="close" aria-label="Close" title="Close" disabled={!closable} onClick={() => void wm.close(win.id)}><XMark size={9} /></button>
						<button type="button" className="ios-light" data-kind="min" aria-label="Minimize" title="Minimize" onClick={() => wm.minimize(win.id)}><Minus size={9} /></button>
						<button type="button" className="ios-light" data-kind="max" aria-label={win.maximized ? "Restore" : "Maximize"} title={win.maximized ? "Restore" : "Maximize"}
							disabled={fixed} onClick={() => wm.maximize(win.id)}>{win.maximized ? <Shrink size={9} /> : <Grow size={9} />}</button>
					</div>
					<span className="ios-winbar-title">{win.title}</span>
					<div className="ios-winbar-end">
						{tabs && <TabsLook.Provider value={NEW_TAB}>{tabs}</TabsLook.Provider>}
						<button type="button" className="ios-glass-btn ios-glass-sm" aria-label="Window menu" aria-haspopup="menu" aria-expanded={menu.open} onClick={menu.fromButton}><Ellipsis size={17} /></button>
					</div>
				</header>
				{tabs && <div className="ios-segbar" onMouseDown={keepFocus}><TabsLook.Provider value={SEGMENTS}>{tabs}</TabsLook.Provider></div>}
				{menu.node}
			</>
		);
	}
	return (
		<>
			<header className="ios-navbar" onMouseDown={keepFocus} onContextMenu={menu.onContextMenu}>
				<div className="ios-nav-start">
					{closable && (
						<button type="button" className="ios-glass-btn" aria-label={`Close ${win.title}`} title="Close" onClick={() => void wm.close(win.id)}><XMark size={18} /></button>
					)}
				</div>
				<h1 className="ios-nav-title">{win.title}</h1>
				<div className="ios-nav-end">
					{tabs && <span className="ios-glass-btn ios-nav-new"><TabsLook.Provider value={NEW_TAB}>{tabs}</TabsLook.Provider></span>}
					<button type="button" className="ios-glass-btn" aria-label="Window menu" aria-haspopup="menu" aria-expanded={menu.open} onClick={menu.fromButton}><Ellipsis size={20} /></button>
				</div>
			</header>
			{tabs && <div className="ios-segbar" onMouseDown={keepFocus}><TabsLook.Provider value={SEGMENTS}>{tabs}</TabsLook.Provider></div>}
			{menu.node}
		</>
	);
}
