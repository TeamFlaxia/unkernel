// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// A window's caption in the classic manner (theme.css draws the frame
// around it: the raised 3D edges, 4 px, square corners, no shadow): 18 px,
// the active caption's gradient (inactive: the grey one), the app's 16 px
// icon at its left as the system menu's button (a click opens the window's
// menu under it, winmenu.tsx windowItems(); a double click closes the
// window), the title in bold, then the caption buttons, 16 x 14 with their
// bevels: Minimize and Maximize (Restore while maximized) side by side,
// Close 2 px after them; Maximize greyed for a window of a fixed size, Close
// for one that cannot close (the console's). A right click on the caption opens the window's
// menu at the pointer; a double click maximizes or restores (Window.tsx).
// Compact mode keeps the page's strip (Window.tsx).
//
// A window with a tab strip (titleContent: the Terminal windows') has the
// strip under its caption as a property sheet's tabs (Tabs.tsx, restyled by
// theme.css: raised tabs, the selected one taller and joined to the page),
// with a small New button after them; the caption's title is the active
// tab's, then " - " and the app's name. The strip's free space moves the
// window, as the caption does.
import { useState, type MouseEvent as ReactMouseEvent } from "react";
import { Menu } from "../../components/Menu.tsx";
import { TabsLook, type TabsLookValue } from "../../components/Tabs.tsx";
import { WindowTitle } from "../../components/Window.tsx";
import { windowItems } from "../../winmenu.tsx";
import { wm, type WmWindow } from "../../wm.ts";
import type { WindowTitleProps } from "../types.ts";
import { AppIcon } from "./icons.tsx";

/** A press on the chrome keeps the keyboard focus where it is (the terminal), as Window.tsx's own. */
const keepFocus = (e: ReactMouseEvent<HTMLElement>) => e.preventDefault();

type Kind = "min" | "max" | "restore" | "close";

/** A caption button (its glyph: theme.css, by data-kind). */
function CapButton({ kind, label, disabled, onClick }: { kind: Kind; label: string; disabled?: boolean; onClick: () => void }) {
	return <button type="button" className="w2k-capbtn" data-kind={kind} aria-label={label} title={disabled ? undefined : label} disabled={disabled} onMouseDown={keepFocus} onClick={onClick} />;
}

/** The window's menu: its own items, at a point or under the icon. */
function useWindowMenu(win: WmWindow) {
	const [at, setAt] = useState<DOMRect | null>(null);
	const items = at ? windowItems(win.id) : null;
	const menu = at && items ? <Menu id="w2k-window-menu" label={win.title} items={items} anchor={at} point onClose={() => setAt(null)} /> : null;
	return { menu, open: (rect: DOMRect) => setAt(rect) };
}

/** What follows a window's title when it has tabs, by its appId: the page's own name for it. */
const APP: Record<string, string> = { terminal: "Terminal" };

const TAB_CLOSE = <span aria-hidden="true" className="w2k-tabx" />;
const TAB_NEW = <span aria-hidden="true" className="w2k-tabplus" />;
const SHEET: TabsLookValue = { part: "all", newContent: TAB_NEW, closeContent: TAB_CLOSE };

export function Caption(props: WindowTitleProps) {
	if (props.compact) return <WindowTitle {...props} />;
	return <Classic {...props} />;
}

function Classic({ win, fixed, closable, onTitleDown }: WindowTitleProps) {
	const { menu, open } = useWindowMenu(win);
	const tabs = win.titleContent;
	const app = tabs ? APP[win.appId] : undefined;
	return (
		<>
			<header className="wm-title w2k-caption" onPointerDown={onTitleDown} onMouseDown={keepFocus}
				onContextMenu={(e) => {
					if ((e.target as Element).closest(".w2k-capbtn")) return;
					e.preventDefault();
					open(new DOMRect(e.clientX, e.clientY, 0, 0));
				}}>
				<button type="button" className="w2k-sysicon" aria-label={`${win.title}: window menu`} aria-haspopup="menu" onMouseDown={keepFocus}
					onClick={(e) => { const r = e.currentTarget.getBoundingClientRect(); open(new DOMRect(r.left - 2, r.bottom + 2, 0, 0)); }}
					onDoubleClick={() => { if (closable) void wm.close(win.id); }}>
					<AppIcon meta={win.meta} size={16} />
				</button>
				<span className="wm-name w2k-title">{app ? `${win.title} - ${app}` : win.title}</span>
				<span className="w2k-capbtns">
					<CapButton kind="min" label="Minimize" onClick={() => wm.minimize(win.id)} />
					<CapButton kind={win.maximized ? "restore" : "max"} label={win.maximized ? "Restore" : "Maximize"} disabled={fixed} onClick={() => wm.maximize(win.id)} />
					<CapButton kind="close" label="Close" disabled={!closable} onClick={() => void wm.close(win.id)} />
				</span>
				{menu}
			</header>
			{tabs && (
				<div className="w2k-sheet" onPointerDown={onTitleDown} onMouseDown={keepFocus}>
					<TabsLook.Provider value={SHEET}>{tabs}</TabsLook.Provider>
				</div>
			)}
		</>
	);
}
