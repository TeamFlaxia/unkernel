// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// A window's title bar as Breeze's KWin decoration draws it (breeze
// kdecoration: breezedecoration.cpp, breezebutton.cpp): 28 px, the
// header colour (lighter while the window is inactive), the app's icon on
// the left as the window menu's button (a click opens the window's menu,
// winmenu.tsx windowItems(); a double click closes the window), the title
// centred across the whole bar in the body font, then Minimize, Maximize
// (Restore while maximized) and Close on the right: 20 px buttons, 4 px
// apart, whose glyphs are thin strokes (chevrons down and up, a diamond, an
// X) and whose hover is a filled circle in the title's colour, light red
// for Close (style: theme.css). A right click on the bar opens the window's
// menu at the pointer. Compact mode keeps the page's strip (Window.tsx).
//
// A window with a tab strip (titleContent: the Terminal windows') is drawn
// as Konsole with its defaults (konsole: konsoleui.rc, konsole.kcfg
// [TabBar], widgets/ViewContainer.cpp): the title is the active tab's
// followed by " — Terminal" (KXmlGui's caption); under the bar the main
// toolbar with its New Tab button (the strip's +: TabsLook part "new"),
// in the header colour as Breeze's tools area (one line under it, none
// under the title bar); then the tab bar (part "tabs", QTabBar in document
// mode as Breeze draws it, theme.css), shown only with more than one tab
// (TabBarVisibility ShowTabBarWhenNeeded; by CSS, so nothing remounts).
// The toolbar's and the tab bar's free space move the window, as the
// title bar does (Breeze's WindowDragMode WD_MINIMAL drags by toolbars).
import { useState, type MouseEvent as ReactMouseEvent, type ReactNode } from "react";
import { Menu } from "../../components/Menu.tsx";
import { TabsLook, type TabsLookValue } from "../../components/Tabs.tsx";
import { WindowTitle } from "../../components/Window.tsx";
import { windowItems } from "../../winmenu.tsx";
import { wm, type WmWindow } from "../../wm.ts";
import type { WindowTitleProps } from "../types.ts";
import { AppIcon, BIcon } from "./icons.tsx";

/** A press on the chrome keeps the keyboard focus where it is (the terminal), as Window.tsx's own. */
const keepFocus = (e: ReactMouseEvent<HTMLElement>) => e.preventDefault();

type Glyph = "min" | "max" | "restore" | "close";
/** The glyphs in Breeze's 20-unit button box (its 18-unit drawing, moved 1 unit in). */
const GLYPH: Record<Glyph, ReactNode> = {
	min: <polyline points="5,8 10,13 15,8" />,
	max: <polyline points="5,12 10,7 15,12" />,
	restore: <polygon points="5,10 10,5 15,10 10,15" />,
	close: <path d="M6 6l8 8M14 6l-8 8" />,
};

function Button({ kind, label, onClick }: { kind: Glyph; label: string; onClick: () => void }) {
	return (
		<button type="button" className="kde-wbtn" data-kind={kind} aria-label={label} title={label} onClick={onClick}>
			<svg viewBox="0 0 20 20" width="20" height="20" aria-hidden="true">
				<circle cx="10" cy="10" r="9" className="kde-wbtn-bg" />
				<g className="kde-wbtn-fg">{GLYPH[kind]}</g>
			</svg>
		</button>
	);
}

/** The window's menu: its own items (as on its task's menu), at a point or under the icon. */
function useWindowMenu(win: WmWindow) {
	const [at, setAt] = useState<{ rect: DOMRect; point: boolean } | null>(null);
	const items = at ? windowItems(win.id) : null;
	const menu = at && items ? (
		<Menu id="kde-window-menu" label={win.title} items={items} anchor={at.rect} point={at.point} onClose={() => setAt(null)} />
	) : null;
	return { menu, open: (rect: DOMRect, point: boolean) => setAt({ rect, point }) };
}

export function BreezeTitle(props: WindowTitleProps) {
	if (props.compact) return <WindowTitle {...props} />;
	return <Breeze {...props} />;
}

/** What ends the title of a window with tabs, by its appId, as KXmlGui's caption ends with the app's name: the page's own name for it, never a KDE app's (the window is not that app). */
const NATIVE: Record<string, string> = { terminal: "Terminal" };

/** Breeze's tab close button: the decoration's X (16 px, the 18-unit drawing), a filled circle under it on hover (breezestyle.cpp titleBarButtonIcon). */
const TAB_CLOSE = (
	<svg viewBox="0 0 18 18" width="16" height="16" aria-hidden="true" className="kde-tabclose">
		<circle cx="9" cy="9" r="9" className="kde-tabclose-bg" />
		<path d="M5 5l8 8M13 5l-8 8" className="kde-tabclose-fg" />
	</svg>
);
const TOOLBAR: TabsLookValue = { part: "new", newContent: <><BIcon name="tabNew" size={22} /><span>New Tab</span></> };
const TABBAR: TabsLookValue = { part: "tabs", closeContent: TAB_CLOSE };

function Breeze({ win, fixed, closable, onTitleDown }: WindowTitleProps) {
	const { menu, open } = useWindowMenu(win);
	const tabs = win.titleContent;
	const app = tabs ? NATIVE[win.appId] : undefined;
	return (
		<>
		<header className="wm-title kde-title" data-tools={tabs ? "" : undefined} onPointerDown={onTitleDown} onMouseDown={keepFocus}
			onContextMenu={(e) => {
				if ((e.target as Element).closest(".kde-wbtn, .kde-wicon")) return;
				e.preventDefault();
				open(new DOMRect(e.clientX, e.clientY, 0, 0), true);
			}}>
			<button type="button" className="kde-wicon" aria-label={`${win.title}: window menu`} aria-haspopup="menu"
				onClick={(e) => { const r = e.currentTarget.getBoundingClientRect(); open(new DOMRect(r.left, r.bottom, 0, 0), true); }}
				onDoubleClick={() => { if (closable) void wm.close(win.id); }}>
				<AppIcon meta={win.meta} size={16} />
			</button>
			<span className="wm-name kde-title-text">{app ? `${win.title} — ${app}` : win.title}</span>
			<div className="kde-wbtns">
				<Button kind="min" label="Minimize" onClick={() => wm.minimize(win.id)} />
				{!fixed && <Button kind={win.maximized ? "restore" : "max"} label={win.maximized ? "Restore" : "Maximize"} onClick={() => wm.maximize(win.id)} />}
				{closable && <Button kind="close" label="Close" onClick={() => void wm.close(win.id)} />}
			</div>
			{menu}
		</header>
		{tabs && (
			<>
			<div className="kde-toolbar" onPointerDown={onTitleDown} onMouseDown={keepFocus}>
				<TabsLook.Provider value={TOOLBAR}>{tabs}</TabsLook.Provider>
			</div>
			<div className="kde-tabbar" onPointerDown={onTitleDown} onMouseDown={keepFocus}>
				<TabsLook.Provider value={TABBAR}>{tabs}</TabsLook.Provider>
			</div>
			</>
		)}
		</>
	);
}
