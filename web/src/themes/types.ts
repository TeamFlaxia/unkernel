// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// A desktop theme: how the page's desktop looks and is laid out (the page's
// own, GNOME, KDE Plasma...), apart from the colour theme (dark or light,
// ui.ts: data-theme), which every desktop theme draws both of. A theme lives
// in its own directory (themes/<id>/) and is loaded when first chosen
// (themes/index.ts); it has two halves:
// - a stylesheet, every rule of it under :root[data-desktop="<id>"] (the
//   attribute names the theme shown; the sheet stays loaded after a switch
//   to another theme), which sets the page's tokens (style.css: the colours,
//   --wm-*, --tb-*, --dock-*, the fonts) and restyles what it keeps of the
//   page's parts;
// - parts: React components that take the place of the page's own shell
//   parts (App.tsx and Window.tsx draw them). A part a theme leaves out is
//   the page's. Parts read the same state as the page's own (wm.ts,
//   store.ts, pins.ts, apps/, keys.ts) and own no window: a switch of theme
//   remounts the parts and never a window or its content.
import type { ComponentType, PointerEvent as ReactPointerEvent } from "react";
import type { WmWindow } from "../wm.ts";

/**
 * What a window's title bar is given (components/Window.tsx, whose own is
 * the default). The part draws the frame's top: the bar, and for a window
 * with a tab strip (win.titleContent: the Terminal windows', Tabs.tsx) the
 * strip where the theme's own app would have its tabs: in the bar in place
 * of the title (the page's own), or in rows of the part's own under the bar
 * (a toolbar, a tab bar), several elements in a fragment. Around each copy
 * of the strip it may put Tabs.tsx's TabsLook to draw a part of it (only
 * the tabs, or only the +, say in the header bar) with its own + and ×
 * contents; the theme's stylesheet draws the rest. A row that should show
 * only with two tabs or more hides by CSS (.tab + .tab), so the part's
 * elements never change with the tabs. Whatever the part draws comes before
 * the window's body, which never remounts (a switch of theme remounts the
 * part alone); the body's size changes with it, as with any resize.
 */
export interface WindowTitleProps {
	win: WmWindow;
	focused: boolean;
	/** Phones and narrow viewports: every window fills the workspace, and the bar is a slim strip (style.css --wm-strip). */
	compact: boolean;
	/** A fixed size: no maximize. */
	fixed: boolean;
	closable: boolean;
	/** For the bar's pointerdown: moves the window, and maximizes it on a double click or tap. Presses on a <button> in it do neither. */
	onTitleDown(e: ReactPointerEvent<HTMLElement>): void;
}

/** The shell parts a theme may replace; `null` draws nothing in that place. */
export interface ThemeParts {
	/** Across the top, over the desktop (components/TopBar.tsx, #topbar); the workspace starts --tb-space below the page's top. */
	TopBar: ComponentType | null;
	/** The strip that ends the workspace at the bottom (components/Dock.tsx, #dock): a dock, a panel, a taskbar. */
	Dock: ComponentType | null;
	/** The app launcher over the page while ui$().launcher is set (components/Launcher.tsx). */
	Launcher: ComponentType | null;
	/** A window's title bar (frame "normal"), in place of components/Window.tsx's. */
	WindowTitle: ComponentType<WindowTitleProps>;
	/** Anything else of the theme's, drawn in #app after the top bar (an overview, a side panel, a start menu). */
	Extras: ComponentType | null;
}

/** What a theme's module exports as `theme` (themes/<id>/index.tsx, which also imports the theme's stylesheet). */
export interface ThemeModule {
	parts?: Partial<ThemeParts>;
	/** The theme has this colour scheme only, whatever the page's Theme setting (which then says so, Options.tsx). */
	scheme?: "light" | "dark";
}

/** A theme as the page lists it (themes/index.ts THEMES). */
export interface ThemeInfo {
	/** Also the value of :root's data-desktop and of ?desktop=. */
	id: string;
	name: string;
	/** Its module, fetched when the theme is first chosen. */
	load(): Promise<{ theme: ThemeModule }>;
}
