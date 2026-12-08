// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The page's window manager: the core's (core/wm.ts,
// whose top describes the app/window contract, the state, snapping and the
// drags) on the page's desktop (`desktop`), bound to React (useWm()) and to
// the page's DOM. React only draws it (components/Workspace.tsx, Window.tsx,
// Dock.tsx); apps (termtabs.ts: the Terminal windows) open and drive windows
// through `wm` and never through React.
//
// What the page adds to the core's contract (WindowSpec):
// - content: an element the window mounts in its body (and moves there if it
//   is elsewhere; it is never recreated, so an app may keep state in it), or
//   a React node it renders. An element lent elsewhere for a while comes
//   back with adoptContent(id) (components/Window.tsx); onRelease(el): the
//   body let go of it (the window closed and its close effect is over), so
//   the app can keep it somewhere (else it goes with the body);
// - titleContent: the window's tab strip (the Terminal windows',
//   components/Tabs.tsx), drawn by the title bar part: in the title bar in
//   place of the title (the page's own, and the compact strip), or where a
//   desktop theme puts it, in rows under the bar (themes/types.ts
//   WindowTitleProps); presses on its buttons do not move the window,
//   presses on the rest of it do;
// - frame "normal" draws a title bar (title, minimize, maximize, close; drag
//   it to move, double-click or double-tap it to maximize), "none" nothing
//   (startMove(), startResize() are the app's); both get resize edges and
//   corners, and both are raised and focused by a press anywhere;
// - status: shown on the Dock's running dot; dockId: the Dock item's element id.
// - The workspace (#workspace: the area between the top bar and the Dock) is
//   attached by Workspace.tsx (attachWorkspace()); compact mode is phones and
//   narrow viewports, where the Dock is the switcher; while a maximized window
//   is shown (dockHides()) the Dock hides itself and the workspace takes its
//   strip too.
// - While a pointer drag lasts the root has wm-dragging (style.css: iframes
//   and canvases take no pointer events, no text selection, the cursor stays
//   --wm-cursor), so nothing under the pointer steals the moves.
import type { ReactNode } from "react";
import { useSyncExternalStore } from "react";
import {
	DEFAULT_H, DEFAULT_W, attachWorkspace as attachEl, createDesktop, isApple, startMove as followMove, startResize as followResize,
	type Edge, type Press, type WindowSpec as CoreWindowSpec, type WmState as CoreWmState, type WmWindow as CoreWmWindow,
	type WindowPatch as CoreWindowPatch,
} from "./core/index.ts";
import type { AppMeta } from "./apps/types.ts";
import { hasText } from "./focus.ts";
import { KW } from "./kw.ts";
import { prefs } from "./prefs.ts";
import { ui$ } from "./store.ts";

export { DEFAULT_H, DEFAULT_W };
export type { Edge, Frame, Geom, Press, SnapPreview } from "./core/index.ts";

/** A window as the page's apps open it (see the top of this file and core/wm.ts). */
export interface WindowSpec extends CoreWindowSpec<HTMLElement | ReactNode, AppMeta> {
	/** The window's tab strip, drawn by the title bar part (see the top of this file). */
	titleContent?: ReactNode;
	/** The Dock item's element id. */
	dockId?: string;
	onRelease?(el: HTMLElement): void;
}
/** A window as the store keeps it: its spec, and where and how it is now. */
export type WmWindow = CoreWmWindow<WindowSpec>;
export type WmState = CoreWmState<WindowSpec>;
/** A window's spec fields that update() may change. */
export type WindowPatch = CoreWindowPatch<WindowSpec>;

/**
 * The page's desktop: its window manager, its app registry (apps/index.ts
 * registers the groups), its Dock pins (pins.ts binds them), kept with the
 * page's other preferences (prefs.ts: kw.pins, kw.pins-added), and its
 * commands and keyboard dispatch (keys.ts registers the page's commands and
 * installs it; the window commands, snap-*, are the desktop's own).
 */
/** macOS, iOS, iPadOS: ⌘J is the shortcut prefix and ⌘ keys run commands (keys.ts). */
export const APPLE = isApple();

export const desktop = createDesktop<HTMLElement | ReactNode, WindowSpec>({
	storage: prefs,
	shortcuts: {
		apple: APPLE,
		// GNU screen's prefix, Ctrl-A (twice sends one on), but for a field of the page's with text in it,
		// where it is select all. On Apple devices ⌘J (twice only disarms), so Ctrl-A always goes on; another ⌘ key
		// or Ctrl-A while it is armed disarms it and does what it does otherwise.
		...(APPLE
			? { prefix: "Meta+J", prefixAgain: "disarm", passWhileArmed: (e) => e.metaKey || (e.ctrlKey && e.code === "KeyA") }
			: { prefix: "Ctrl+KeyA", canArm: (e) => !e.repeat && !hasText(e.target as EventTarget | undefined) }),
		// The confirm dialog (a modal <dialog>) takes its keys itself.
		ignore: () => !!ui$().get().ask,
		onUnbound: (key) => KW.ui?.toast(`${desktop.shortcuts.prefix} ${key}: not a shortcut (${desktop.shortcuts.prefix} ${desktop.commands.keyFor("keys")} lists them)`),
	},
	// The prefix and an arrow snaps the focused window.
	windowCommands: { "snap-left": { keys: ["←"] }, "snap-right": { keys: ["→"] }, "snap-up": { keys: ["↑"] }, "snap-down": { keys: ["↓"] } },
	// A fresh profile's pins: the console's Terminal, Settings and Docs; Docs came after profiles had stored their own.
	pins: { defaults: ["terminal", "settings", "docs"], later: ["docs"] },
	// The snap preview goes just under the window: at the z-index Workspace.tsx drew it at (wmfx.ts drawn()).
	wm: { zIndex: (id) => Number(document.getElementById(`win-${id}`)?.style.zIndex) || 0 },
});
const core = desktop.wm;

export const wm$ = core.state$;
/** The zone a move would put its window in (components/SnapPreview.tsx draws it just under the window). */
export const snapPreview$ = core.snapPreview$;

/** A field of the WM's state; the component re-renders when it changes. */
export function useWm<U>(select: (s: WmState) => U): U {
	return useSyncExternalStore(core.state$.subscribe, () => select(core.state$.get()));
}

/** Shown: not minimized, and in compact mode the top one. */
export const isVisible = (w: WmWindow, s: WmState = core.state$.get()): boolean => core.isVisible(w, s);
/** The Dock hides itself (components/Dock.tsx) and the workspace has its strip: a maximized window is shown. Not in compact mode, where the Dock is the switcher. */
export const dockHides = (s: WmState = core.state$.get()): boolean => core.showsMaximized(s);
/** The geometry it is drawn at: maximized (or compact) fills the workspace, snapped its tile (snapGeom). */
export const drawnGeom = (w: WmWindow, s: WmState = core.state$.get()) => core.drawnGeom(w, s);
/** Where a snapped window is drawn: its tile (at least its minimum size), or the size its app took for this tile (fitTile). */
export const snapGeom = (w: WmWindow, area: WmState["area"]) => core.snapGeom(w, area);

// wm-dragging on the root while a drag lasts (see the top of this file).
core.drag$.subscribe(() => {
	const d = core.drag$.get().drag, root = document.documentElement;
	if (d) {
		root.classList.add("wm-dragging");
		root.style.setProperty("--wm-cursor", d.cursor);
	} else {
		root.classList.remove("wm-dragging");
		root.style.removeProperty("--wm-cursor");
	}
});

let detach: (() => void) | null = null;
/** The element windows are drawn in (components/Workspace.tsx: #workspace); its size is the workspace's. */
function attachWorkspace(el: HTMLElement | null): void {
	detach?.();
	detach = el ? attachEl(core, el) : null;
}

/** The WM's operations (see core/wm.ts). startMove and startResize follow a pointerdown (React's or the DOM's). */
export const wm = {
	open: core.open, close: core.close, remove: core.remove, focus: core.focus, minimize: core.minimize,
	maximize: core.maximize, restore: core.restore, move: core.move, resize: core.resize, update: core.update,
	/** Move it with the pointer (the title bar; xdg_toplevel.move); Esc puts it back. done(moved): false for a tap. */
	startMove: (id: string, e: Press, done?: (moved: boolean) => void): void => { followMove(core, id, e, done); },
	/** Resize it from an edge or corner with the pointer (xdg_toplevel.resize). */
	startResize: (id: string, edge: Edge, e: Press): void => { followResize(core, id, edge, e); },
	snap: core.snap, snapKey: core.snapKey, fitTile: core.fitTile,
	setArea: core.setArea, setCompact: core.setCompact, attachWorkspace, reportSize: core.reportSize,
	get: core.get,
	list: core.list,
	focused: core.focused,
	isVisible: (id: string): boolean => core.isVisible(id),
};
export type Wm = typeof wm;
