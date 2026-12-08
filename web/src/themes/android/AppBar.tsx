// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// A window's title bar under the Android theme (themes/types.ts
// WindowTitle).
// - Phone (compact): a Material 3 small top app bar (64 dp): Back (to the
//   home screen, as Back leaves an app's first screen), the title, and the
//   actions: for a window with tabs (a Terminal window's strip,
//   win.titleContent) New tab (TabsLook part "new"), then the overflow menu
//   (mobile/winmenu.tsx: Home screen, All windows, then the page's window
//   items, with Close window). Under the bar the tabs as Material primary
//   tabs (part "tabs"), shown with two tabs or more (theme.css, by CSS).
// - Tablet (wider): the caption bar of Android's desktop windowing: the
//   app's icon and name at the start (its press opens the window's menu),
//   minimize, maximize and close at the end; a drag moves the window and a
//   double tap maximizes it (onTitleDown).
// Hidden while the on-screen keyboard is up (theme.css :root.kb).
import { MetaIcon } from "../../components/icons.tsx";
import { TabsLook, type TabsLookValue } from "../../components/Tabs.tsx";
import type { WindowTitleProps } from "../types.ts";
import { wm } from "../../wm.ts";
import { goHomeAnimated } from "../mobile/motion.ts";
import { useWindowMenu } from "../mobile/winmenu.tsx";
import { Sym } from "./icons.tsx";

const keepFocus = (e: { preventDefault(): void }) => e.preventDefault();
const NEW_TAB: TabsLookValue = { part: "new", newContent: <Sym name="add" /> };
const TABS: TabsLookValue = { part: "tabs", closeContent: <Sym name="close" size={18} /> };

export function AppBar({ win, focused, compact, fixed, closable, onTitleDown }: WindowTitleProps) {
	const menu = useWindowMenu(win, "md-window-menu");
	const tabs = win.titleContent;
	if (!compact) {
		return (
			<>
				<header className="md-caption" data-backdrop={!focused || undefined} onPointerDown={onTitleDown} onMouseDown={keepFocus} onContextMenu={menu.onContextMenu}>
					<button type="button" className="md-caption-app" aria-label={`${win.title}: window menu`} aria-haspopup="menu" aria-expanded={menu.open} onClick={menu.fromButton}>
						<span className="md-caption-icon"><MetaIcon meta={win.meta} size={16} /></span>
						<span className="md-caption-title">{win.title}</span>
						<Sym name="expand_more" size={18} />
					</button>
					<div className="md-caption-end">
						{tabs && <TabsLook.Provider value={NEW_TAB}>{tabs}</TabsLook.Provider>}
						<button type="button" className="md-caption-btn" aria-label="Minimize" title="Minimize" onClick={() => wm.minimize(win.id)}><Sym name="minimize" size={20} /></button>
						{!fixed && (
							<button type="button" className="md-caption-btn" aria-label={win.maximized ? "Restore" : "Maximize"} title={win.maximized ? "Restore" : "Maximize"}
								onClick={() => wm.maximize(win.id)}><Sym name={win.maximized ? "filter_none" : "open_in_full"} size={18} /></button>
						)}
						{closable && <button type="button" className="md-caption-btn" aria-label="Close" title="Close" onClick={() => void wm.close(win.id)}><Sym name="close" size={20} /></button>}
					</div>
				</header>
				{tabs && <div className="md-tabs" onMouseDown={keepFocus}><TabsLook.Provider value={TABS}>{tabs}</TabsLook.Provider></div>}
				{menu.node}
			</>
		);
	}
	return (
		<>
			<header className="md-appbar" onMouseDown={keepFocus} onContextMenu={menu.onContextMenu}>
				<button type="button" className="md-icon-btn" aria-label="Back to the home screen" title="Home" onClick={() => goHomeAnimated()}><Sym name="arrow_back" /></button>
				<h1 className="md-appbar-title">{win.title}</h1>
				{tabs && <span className="md-appbar-new"><TabsLook.Provider value={NEW_TAB}>{tabs}</TabsLook.Provider></span>}
				{closable && !tabs && <button type="button" className="md-icon-btn" aria-label={`Close ${win.title}`} title="Close" onClick={() => void wm.close(win.id)}><Sym name="close" /></button>}
				<button type="button" className="md-icon-btn" aria-label="More options" aria-haspopup="menu" aria-expanded={menu.open} onClick={menu.fromButton}><Sym name="more_vert" /></button>
			</header>
			{tabs && <div className="md-tabs" onMouseDown={keepFocus}><TabsLook.Provider value={TABS}>{tabs}</TabsLook.Provider></div>}
			{menu.node}
		</>
	);
}
