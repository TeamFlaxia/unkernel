// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The window manager: a desktop's windows as plain state (its own store,
// state$), and the operations on them. It draws nothing and touches no DOM
// (dom.ts follows the pointer and measures the workspace for it); a UI draws
// state$ and calls these operations, and apps open and drive their windows
// through it, never through the UI.
//
// The app/window contract (WindowSpec), shaped loosely like xdg_toplevel:
// - id: unique and stable; meta: what the chrome shows of it (WindowMeta:
//   its app's id and name, and whatever else the UI draws, such as AppMeta's
//   icon), declared once by the window kind that opens it and updated with
//   the window when it changes; appId: the window's kind (default meta.id,
//   kept when meta changes); title: the window's own (default meta.title);
//   titleContent: the window's tabs, which the UI draws with the title bar
//   (in place of the title, or in a row of their own);
// - frame: "normal" (the UI draws a title bar: title, minimize, maximize,
//   close; dragging it moves the window), or "none": the app draws its own
//   decorations and starts moves and resizes itself (beginMove(),
//   beginResize(); xdg_toplevel.move/resize);
// - content: what the window shows, of the caller's type (a DOM element, a
//   framework's node): the window manager only keeps it. onRelease(content):
//   the UI let go of it (the window closed), so the app may keep it;
// - geometry: x, y, w, h in px in the workspace; left out, a new window is
//   cascaded from the top one at w x h (default DEFAULT_W x DEFAULT_H), or
//   centered when it is the first; minW, minH; it is clamped into the
//   workspace when that shrinks (a maximized one when it is restored).
//   maximized: open maximized;
// - closable (default true; false: close() refuses); resizable (default
//   true; false: a fixed size: no maximize, no tiles, no resizing by the
//   pointer; its app may still resize() it, and compact mode still draws it
//   maximized);
// - status: "busy" or "error", for the UI to show;
// - onClose(): a request (close()); returning false keeps the window (the
//   app may close it later with remove(), say after asking);
//   onFocus()/onBlur(): it became the focused window, or stopped being it;
//   onVisible(visible): shown or not (minimized; in compact mode, not the
//   one on top), so an app can stop painting; onResize(size): its content
//   box's size changed (reportSize()).
//
// State: windows in the order they opened (raising one never reorders
// them, so a UI that draws them in this order moves no DOM node), z-order
// (order, bottom to top), one focused window (the top one that is not
// minimized; focusing raises), the workspace's size, and compact (phones,
// narrow viewports): every window drawn maximized, only the top one shown.
// Geometry is kept in compact mode and used again when it ends. While a
// maximized window is shown (showsMaximized()) a UI may hide its dock and
// give the workspace that strip. Callbacks run synchronously after each
// change, before any other listener of state$, so an app sees focus and
// visibility changes at once.
//
// Snapping (the geometry is snap.ts's): a window's x, y, w, h are always
// its own geometry; maximized, or snapped to a tile (snap: a half or a
// quarter of the workspace, with gaps), it is drawn at that instead
// (drawnGeom()), so the own geometry is what restoring, a drag out and the
// keys go back to, and tiles follow the workspace's size by themselves. A
// move (beginMove()) previews the zone under the pointer (snapPreview$) and
// tiles or maximizes the window when it ends there; cancel() puts it back
// where it started. Dragging a tiled or maximized window restores its own
// size under the pointer; resizing a tiled one makes the tile its own
// geometry; maximizing one forgets the tile. A frameless app sizes itself:
// the size it takes for its tile is kept (fitTile()) and drawn against the
// tile's outer side and corner.
import type { AppMeta } from "./apps.ts";
import { SNAP_GAP, anchorTile, nextTile, tileRect, zoneAt, type Arrow, type Rect, type Size, type Snap, type Zone } from "./snap.ts";
import { createStore, type ReadonlyStore } from "./store.ts";

/** "normal": the UI draws the title bar; "none": the app draws its own decorations. */
export type Frame = "normal" | "none";
/** A resize edge or corner. */
export type Edge = "n" | "s" | "e" | "w" | "ne" | "nw" | "se" | "sw";
/** A window's geometry in workspace px. */
export interface Geom { x: number; y: number; w: number; h: number }
/** A point in px (a pointer's place on the page, or the workspace's origin there). */
export interface Point { x: number; y: number }

/** What the chrome shows of a window: its app's id and its name. UIs may require more (AppMeta). */
export interface WindowMeta {
	/** Its app's id. */
	id: string;
	/** Its app's name; a window opened without a title takes it. */
	title: string;
}

/**
 * A window as an app opens it (see the top of this file). `C` is the
 * content's type (a DOM element, a framework's node); `M` what the chrome
 * shows of it. A UI may extend it with fields of its own: they are kept.
 */
export interface WindowSpec<C = unknown, M extends WindowMeta = AppMeta> {
	/** Unique and stable. */
	id: string;
	meta: M;
	/** The window's kind. Default meta.id. */
	appId?: string;
	/** Default meta.title. */
	title?: string;
	/** The window's tabs, drawn by the UI with the title bar (in place of the title, or in a row of their own). */
	titleContent?: C;
	/** Default "normal". */
	frame?: Frame;
	content: C;
	x?: number;
	y?: number;
	/** Default DEFAULT_W. */
	w?: number;
	/** Default DEFAULT_H. */
	h?: number;
	/** Default MIN_W. */
	minW?: number;
	/** Default MIN_H. */
	minH?: number;
	maximized?: boolean;
	/** Default true; false: close() refuses. */
	closable?: boolean;
	/** Default true; false: a fixed size (see the top of this file). */
	resizable?: boolean;
	status?: "busy" | "error";
	/** A close was asked for (close()): false keeps the window. */
	onClose?(): boolean | void;
	/** It became the focused window. */
	onFocus?(): void;
	/** It stopped being the focused window. */
	onBlur?(): void;
	/** It is shown, or not (minimized; in compact mode, not the top one). */
	onVisible?(visible: boolean): void;
	/** Its content box's size changed (reportSize()). */
	onResize?(size: Size): void;
	/** The UI let go of its content (the window closed), so the app may keep it. */
	onRelease?(content: C): void;
}

/** Any window spec, whatever its content and meta. */
export type AnyWindowSpec = WindowSpec<any, any>;

/** A window as the store keeps it: its spec, and where and how it is now. */
export type WmWindow<S extends AnyWindowSpec = WindowSpec> = Omit<S, "x" | "y" | "w" | "h" | "frame" | "maximized" | "appId" | "title"> & Geom & {
	appId: string;
	title: string;
	frame: Frame;
	minimized: boolean;
	maximized: boolean;
	/** Snapped to a tile (not while maximized): drawn there, x, y, w, h kept as its own geometry. */
	snap: Snap | null;
	/** The size a frameless app took for its tile (fitTile()), while the tile is tw x th. */
	tileSize?: { tw: number; th: number; w: number; h: number };
	/** It has a geometry in the workspace (placed once the workspace has a size outside compact mode). */
	placed: boolean;
};

/** The window manager's state (state$). */
export interface WmState<S extends AnyWindowSpec = WindowSpec> {
	/** In the order they opened. */
	windows: WmWindow<S>[];
	/** Ids, bottom to top. */
	order: string[];
	/** The top window that is not minimized, or null. */
	focused: string | null;
	/** The workspace's size (0 until it is measured: setArea()). */
	area: Size;
	/** Compact mode (setCompact()). */
	compact: boolean;
}

/** A window's spec fields that update() may change. */
export type WindowPatch<S extends AnyWindowSpec = WindowSpec> = Partial<Omit<S, "id" | "appId" | "x" | "y" | "w" | "h" | "maximized">>;

/** The zone a move would put its window in, and the window's z-index (draw it just under the window). */
export interface SnapPreview {
	id: string;
	zone: Zone;
	/** Where the zone is in the workspace: its tile, or all of it ("max"). */
	rect: Rect;
	/** The moved window's z-index (WindowManagerOptions.zIndex()): draw the preview just under it. */
	z: number;
}

/** A pointer drag in progress (beginMove(), beginResize()), as drag$ shows it. */
export interface DragInfo {
	id: string;
	kind: "move" | "resize";
	/** The CSS cursor it wants on the whole page while it lasts. */
	cursor: string;
	/** The resize's edge. */
	edge?: Edge;
}

/**
 * A pointer drag of a window: feed it the pointer's places on the page
 * (move()), then end() it or cancel() it. It does nothing until the
 * pointer has gone DRAG_THRESHOLD px from the press.
 */
export interface Drag {
	readonly info: DragInfo;
	/** The pointer is here now (page px). */
	move(to: Point): void;
	/** Released: a move snaps to the zone it ended in. Returns whether the pointer moved (else it was a tap). */
	end(): boolean;
	/** Put the window back as it was before the drag (Esc), and end. */
	cancel(): void;
}

/** createWindowManager()'s options. */
export interface WindowManagerOptions {
	/**
	 * The z-index the UI draws a window at, for the snap preview (default:
	 * its place in the z-order, from 1). A UI that draws closing windows
	 * too reads its own.
	 */
	zIndex?(id: string): number;
	/** The gap (px) between tiles and around them. Default SNAP_GAP (8). */
	snapGap?: number;
	/** How much (px) of a moved window's title bar stays inside the workspace. Default 72. */
	keep?: number;
	/** The title bar's height (px): it stays inside the workspace, and a tiled window dragged away is held by it. Default 34. */
	titleHeight?: number;
}

/** The window manager (see the top of this file). `S`: its window spec. */
export interface WindowManager<S extends AnyWindowSpec = WindowSpec> {
	/** The state; a UI draws it. */
	readonly state$: ReadonlyStore<WmState<S>>;
	/** The zone a move would snap its window to, while it would. */
	readonly snapPreview$: ReadonlyStore<{ preview: SnapPreview | null }>;
	/** The pointer drag in progress, if any. */
	readonly drag$: ReadonlyStore<{ drag: DragInfo | null }>;

	/** Open a window: focused and on top, or at the bottom (`focus: false`). An id already open is updated with the spec (not its geometry) and focused. Returns the id. */
	open(spec: S, opts?: { focus?: boolean }): string;
	/** Ask it to close: false when it stays (not closable, or onClose() refused). */
	close(id: string): boolean;
	/** Remove it at once (its app closed it); the next one down takes the focus. */
	remove(id: string): void;
	/** Raise it, restore it if minimized, and give it the focus. */
	focus(id: string): void;
	/**
	 * Focus the next window in the z-order (back: the previous), minimized
	 * ones included, as Alt-Tab cycles; returns its id, or null with none.
	 */
	focusNext(back?: boolean): string | null;
	/** Minimize every shown window (show the desktop); returns their ids, bottom first, to focus() them back. */
	minimizeAll(): string[];
	/** Minimize it: hidden, out of the focus order. */
	minimize(id: string): void;
	/** Maximize it (true; a tile is forgotten), restore its own geometry (false; from a tile too), or toggle. */
	maximize(id: string, on?: boolean): void;
	/** Back to its own geometry, shown and focused. */
	restore(id: string): void;
	/** Move it, keeping part of its title bar inside the workspace. */
	move(id: string, x: number, y: number): void;
	/** Set its geometry (any of x, y, w, h), within its minimum size and the workspace. A snapped window leaves its tile (from the tile's geometry). */
	resize(id: string, g: Partial<Geom>): void;
	/** Change spec fields (title, meta, status, callbacks...). */
	update(id: string, patch: WindowPatch<S>): void;
	/** Snap it to a tile, maximize it ("max"), or put it back at its own geometry (null). Not in compact mode, nor before it is placed. */
	snap(id: string, zone: Zone | null): void;
	/** The focused window, one tile on by an arrow key (snap.ts nextTile()). */
	snapKey(key: Arrow): void;
	/** A frameless app took this size for its tile: drawn at it, against the tile's outer side and corner. */
	fitTile(id: string, size: Size): void;

	/** Follow a pointer that pressed at `at` (page px) to move the window; null when it cannot move now (compact mode, no such window). */
	beginMove(id: string, at: Point): Drag | null;
	/** Follow a pointer that pressed at `at` to resize the window from `edge`; null when it cannot (maximized, fixed size, compact mode). */
	beginResize(id: string, edge: Edge, at: Point): Drag | null;

	/** Set the workspace's size: windows are placed in it, and clamped into it when it shrinks. */
	setArea(w: number, h: number): void;
	/** Where the workspace's top left corner is on the page, read at each pointer move (default 0, 0). */
	setOrigin(origin: Point | (() => Point) | null): void;
	/** Compact mode: every window drawn maximized, only the top one shown. */
	setCompact(compact: boolean): void;
	/** The window's content box measured this size: onResize() when it changed. */
	reportSize(id: string, w: number, h: number): void;

	get(id: string): WmWindow<S> | undefined;
	/** The windows, in the order they opened. */
	list(): WmWindow<S>[];
	focused(): string | null;
	/** Shown: not minimized, and in compact mode the top one. */
	isVisible(w: string | WmWindow<S>, state?: WmState<S>): boolean;
	/** A maximized window is shown (outside compact mode). */
	showsMaximized(state?: WmState<S>): boolean;
	/** Where it is drawn: maximized (or compact) fills the workspace, snapped its tile (snapGeom()). */
	drawnGeom(w: WmWindow<S>, state?: WmState<S>): Geom;
	/** Where a snapped window is drawn: its tile (at least its minimum size), or the size its app took for this tile. */
	snapGeom(w: WmWindow<S>, area?: Size): Geom;
}

/** A new window's size when its spec gives none. */
export const DEFAULT_W = 760, DEFAULT_H = 480;
/** A window's minimum size when its spec gives none. */
export const MIN_W = 240, MIN_H = 140;
/** A moved window keeps this much (px) of its title bar inside the workspace, by default; the title bar's default height. */
const KEEP = 72, TITLE = 34;
/** The cascade's step (px). */
const STEP = 30;
/** How far (px) a pointer goes from its press before a drag moves anything. */
export const DRAG_THRESHOLD = 3;

const CURSOR: Record<Edge, string> = { n: "ns-resize", s: "ns-resize", e: "ew-resize", w: "ew-resize", ne: "nesw-resize", sw: "nesw-resize", nw: "nwse-resize", se: "nwse-resize" };
const UNSNAP = { snap: null, tileSize: undefined } as const;
const clamp = (v: number, lo: number, hi: number) => Math.min(Math.max(v, lo), Math.max(lo, hi));

/** A window manager of its own (see the top of this file). Two may live in one page. */
export function createWindowManager<S extends AnyWindowSpec = WindowSpec>(options: WindowManagerOptions = {}): WindowManager<S> {
	type W = WmWindow<S>;
	type St = WmState<S>;
	const keepPx = options.keep ?? KEEP, titleH = options.titleHeight ?? TITLE, gap = options.snapGap ?? SNAP_GAP;
	const $ = createStore<St>({ windows: [], order: [], focused: null, area: { w: 0, h: 0 }, compact: false });
	const preview$ = createStore<{ preview: SnapPreview | null }>({ preview: null });
	const drag$ = createStore<{ drag: DragInfo | null }>({ drag: null });
	let origin: () => Point = () => ({ x: 0, y: 0 });

	const find = (s: St, id: string | null) => (id ? s.windows.find((w) => w.id === id) : undefined);

	/** The top window that is not minimized. */
	function topId(s: St): string | null {
		for (let i = s.order.length - 1; i >= 0; i--) {
			const w = find(s, s.order[i]!);
			if (w && !w.minimized) return w.id;
		}
		return null;
	}
	function isVisible(w: W, s: St = $.get()): boolean {
		if (w.minimized) return false;
		if (!s.compact) return true;
		return topId(s) === w.id;
	}
	const showsMaximized = (s: St = $.get()): boolean => !s.compact && s.windows.some((w) => w.maximized && !w.minimized);
	function snapGeom(w: W, area: Size = $.get().area): Geom {
		if (!w.snap) return { x: w.x, y: w.y, w: w.w, h: w.h };
		const r = tileRect(w.snap, area, gap), t = w.tileSize;
		const size = t && t.tw === r.w && t.th === r.h ? { w: t.w, h: t.h }
			: { w: Math.max(r.w, Math.min(w.minW ?? MIN_W, area.w)), h: Math.max(r.h, Math.min(w.minH ?? MIN_H, area.h)) };
		return anchorTile(w.snap, r, size, area);
	}
	function drawnGeom(w: W, s: St = $.get()): Geom {
		return w.maximized || s.compact ? { x: 0, y: 0, w: s.area.w, h: s.area.h } : w.snap ? snapGeom(w, s.area) : { x: w.x, y: w.y, w: w.w, h: w.h };
	}

	/** Fit a geometry into the workspace: as large as it may be, then wholly inside it where it fits. */
	function fit(g: Geom, w: W, area: Size): Geom {
		if (!area.w || !area.h) return g;
		const ww = clamp(g.w, Math.min(w.minW ?? MIN_W, area.w), area.w), hh = clamp(g.h, Math.min(w.minH ?? MIN_H, area.h), area.h);
		return { w: ww, h: hh, x: clamp(g.x, 0, area.w - ww), y: clamp(g.y, 0, area.h - hh) };
	}

	/** Windows whose spec gave a position, until they are placed. */
	const specPos = new Set<string>();
	/** Where a new window goes: as its spec says, else centered (the first) or cascaded from the top placed one. */
	function place(w: W, s: St): W {
		const { area } = s;
		const ww = Math.min(w.w, area.w), hh = Math.min(w.h, area.h);
		let x: number, y: number;
		const anchor = [...s.order].reverse().map((id) => find(s, id)).find((o) => o && o.id !== w.id && o.placed && !o.minimized && !o.maximized && !o.snap);
		if (specPos.has(w.id)) {
			x = w.x; y = w.y;
		} else if (!anchor) {
			x = (area.w - ww) / 2; y = (area.h - hh) / 2;
		} else {
			x = anchor.x + STEP; y = anchor.y + STEP;
			if (x + ww > area.w || y + hh > area.h) {
				const k = s.windows.length % 6;
				x = 24 + k * STEP; y = 16 + k * STEP;
			}
		}
		specPos.delete(w.id);
		return { ...w, ...fit({ x: Math.round(x), y: Math.round(y), w: ww, h: hh }, w, area), placed: true };
	}

	/** Keep the invariants: one focused window, the top visible one; unplaced windows placed when they can be. */
	function commit(next: St): void {
		let s = next;
		if (s.area.w > 0 && s.area.h > 0 && !s.compact && s.windows.some((w) => !w.placed)) {
			let cur = s;
			for (const w of s.windows) if (!w.placed) cur = { ...cur, windows: cur.windows.map((o) => (o.id === w.id ? place(o, cur) : o)) };
			s = cur;
		}
		const f = find(s, s.focused);
		if (!f || f.minimized || (s.compact && topId(s) !== f.id)) s = { ...s, focused: topId(s) };
		$.set(s);
	}

	function open(spec: S, { focus = true }: { focus?: boolean } = {}): string {
		const s = $.get();
		if (find(s, spec.id)) {
			const { x: _x, y: _y, w: _w, h: _h, maximized: _m, appId: _a, ...patch } = spec;
			update(spec.id, patch as WindowPatch<S>);
			if (focus) focusWin(spec.id);
			return spec.id;
		}
		if (spec.x !== undefined && spec.y !== undefined) specPos.add(spec.id);
		const w = {
			...spec, appId: spec.appId ?? spec.meta.id, title: spec.title ?? spec.meta.title, frame: spec.frame ?? "normal",
			x: spec.x ?? 0, y: spec.y ?? 0, w: spec.w ?? DEFAULT_W, h: spec.h ?? DEFAULT_H,
			minimized: false, maximized: !!spec.maximized, snap: null, placed: false,
		} as W;
		commit({
			...s, windows: [...s.windows, w],
			order: focus ? [...s.order, w.id] : [w.id, ...s.order],
			focused: focus ? w.id : s.focused,
		});
		return w.id;
	}

	function close(id: string): boolean {
		const w = find($.get(), id);
		if (!w || w.closable === false) return false;
		if (w.onClose?.() === false) return false;
		remove(id);
		return true;
	}

	function remove(id: string): void {
		const s = $.get();
		if (!find(s, id)) return;
		commit({ ...s, windows: s.windows.filter((w) => w.id !== id), order: s.order.filter((o) => o !== id), focused: s.focused === id ? null : s.focused });
	}

	function focusWin(id: string): void {
		const s = $.get(), w = find(s, id);
		if (!w) return;
		if (s.focused === id && !w.minimized && s.order[s.order.length - 1] === id) return;
		commit({
			...s, focused: id,
			order: [...s.order.filter((o) => o !== id), id],
			windows: w.minimized ? s.windows.map((o) => (o.id === id ? { ...o, minimized: false } : o)) : s.windows,
		});
	}

	function patchWin(id: string, f: (w: W, s: St) => Partial<W>): void {
		const s = $.get(), w = find(s, id);
		if (!w) return;
		commit({ ...s, windows: s.windows.map((o) => (o.id === id ? { ...o, ...f(o, s) } : o)) });
	}

	/** A maximized or snapped window keeps its own geometry while the workspace shrinks (setArea): fitted when it is restored. */
	const unmaxGeom = (w: W, s: St): Partial<Geom> => ((w.maximized || w.snap) && w.placed ? fit(w, w, s.area) : {});
	const minimize = (id: string): void => patchWin(id, () => ({ minimized: true }) as Partial<W>);
	const maximize = (id: string, on?: boolean): void => patchWin(id, (w, s) => ((on ?? !w.maximized)
		? (w.resizable === false ? {} : { maximized: true, ...UNSNAP })
		: { maximized: false, ...UNSNAP, ...unmaxGeom(w, s) }) as Partial<W>);
	const restore = (id: string): void => {
		patchWin(id, (w, s) => ({ maximized: false, minimized: false, ...UNSNAP, ...unmaxGeom(w, s) }) as Partial<W>);
		focusWin(id);
	};

	function move(id: string, x: number, y: number): void {
		patchWin(id, (w, s) => {
			const { area } = s;
			if (!area.w) return { x, y } as Partial<W>;
			return { x: Math.round(clamp(x, keepPx - w.w, area.w - keepPx)), y: Math.round(clamp(y, 0, area.h - titleH)) } as Partial<W>;
		});
	}
	function resize(id: string, g: Partial<Geom>): void {
		patchWin(id, (w0, s) => {
			const w = w0.snap ? { ...w0, ...snapGeom(w0, s.area) } : w0;
			const n = { x: g.x ?? w.x, y: g.y ?? w.y, w: g.w ?? w.w, h: g.h ?? w.h };
			n.w = Math.max(n.w, w.minW ?? MIN_W);
			n.h = Math.max(n.h, w.minH ?? MIN_H);
			if (s.area.w) { n.w = Math.min(n.w, s.area.w); n.h = Math.min(n.h, s.area.h); }
			return { x: Math.round(n.x), y: Math.round(n.y), w: Math.round(n.w), h: Math.round(n.h), placed: true, ...UNSNAP } as Partial<W>;
		});
	}
	function update(id: string, patch: WindowPatch<S>): void {
		patchWin(id, () => patch as Partial<W>);
	}

	function focusNext(back = false): string | null {
		const { order, focused } = $.get();
		if (!order.length) return null;
		// The z-order top first: the next is the one under the focused window (Alt-Tab), back the bottom one.
		const top = [...order].reverse(), i = focused ? top.indexOf(focused) : -1;
		const id = top[((back ? i - 1 : i + 1) % top.length + top.length) % top.length]!;
		focusWin(id);
		return id;
	}
	function minimizeAll(): string[] {
		const s = $.get(), ids = s.order.filter((id) => { const w = find(s, id); return !!w && !w.minimized; });
		for (const id of ids) minimize(id);
		return ids;
	}

	// ---- the workspace ----
	/** showsMaximized() was false when the workspace was last measured (a UI's dock showed). */
	let hadDock = true;
	function setArea(w: number, h: number): void {
		const s = $.get();
		w = Math.floor(w); h = Math.floor(h);
		if (s.area.w === w && s.area.h === h) return;
		const shrank = w < s.area.w || h < s.area.h;
		const area = { w, h };
		// When only the dock came back (no maximized window shown any more, the same width), windows
		// move no further than to keep their title bars in, so maximizing one and restoring it leaves
		// the others where they were.
		const dock = !showsMaximized(s), dockOnly = dock && !hadDock && w === s.area.w;
		hadDock = dock;
		const refit = (o: W): Partial<Geom> => (dockOnly ? { y: clamp(o.y, 0, h - titleH), h: Math.min(o.h, h) } : fit(o, o, area));
		// In compact mode geometry is not drawn: it is kept as it was, and fitted when compact mode ends.
		commit({ ...s, area, windows: shrank && !s.compact ? s.windows.map((o) => (o.placed && !o.maximized ? { ...o, ...refit(o) } : o)) : s.windows });
	}
	function setCompact(compact: boolean): void {
		const s = $.get();
		if (s.compact === compact) return;
		const windows = compact ? s.windows : s.windows.map((o) => {
			if (!o.placed || o.maximized) return o;
			const g = fit(o, o, s.area);
			return g.x === o.x && g.y === o.y && g.w === o.w && g.h === o.h ? o : { ...o, ...g };
		});
		commit({ ...s, compact, windows });
	}
	function setOrigin(o: Point | (() => Point) | null): void {
		origin = typeof o === "function" ? o : o ? () => o : () => ({ x: 0, y: 0 });
	}

	// ---- callbacks: focus and visibility, after each change, before any other listener ----
	let lastFocused: string | null = null;
	const shown = new Map<string, boolean>();
	$.subscribe(() => {
		const s = $.get();
		for (const w of s.windows) {
			const v = isVisible(w, s);
			if (shown.get(w.id) !== v) { shown.set(w.id, v); w.onVisible?.(v); }
		}
		for (const id of [...shown.keys()]) if (!find(s, id)) shown.delete(id);
		if (s.focused !== lastFocused) {
			const prev = find(s, lastFocused);
			lastFocused = s.focused;
			prev?.onBlur?.();
			find(s, s.focused)?.onFocus?.();
		}
	});

	const sizes = new Map<string, string>();
	function reportSize(id: string, w: number, h: number): void {
		const key = `${Math.round(w)}x${Math.round(h)}`;
		if (sizes.get(id) === key) return;
		sizes.set(id, key);
		find($.get(), id)?.onResize?.({ w: Math.round(w), h: Math.round(h) });
	}

	// ---- snapping ----
	function snapTo(id: string, zone: Zone | null): void {
		const s = $.get(), w = find(s, id);
		if (!w || s.compact || !w.placed || !s.area.w || (zone && w.resizable === false)) return;
		if (zone === "max") maximize(id, true);
		else if (zone) patchWin(id, () => ({ maximized: false, snap: zone, tileSize: undefined }) as Partial<W>);
		else maximize(id, false);
	}
	function snapKey(key: Arrow): void {
		const s = $.get(), w = find(s, s.focused);
		if (!w || w.minimized) return;
		const cur = w.maximized ? "max" : w.snap;
		const next = nextTile(cur, key);
		if (next !== cur) snapTo(w.id, next);
	}
	function fitTile(id: string, size: Size): void {
		const s = $.get(), w = find(s, id);
		if (!w?.snap) return;
		const r = tileRect(w.snap, s.area, gap), t = w.tileSize;
		if (t && t.tw === r.w && t.th === r.h && t.w === size.w && t.h === size.h) return;
		patchWin(id, () => ({ tileSize: { tw: r.w, th: r.h, w: size.w, h: size.h } }) as Partial<W>);
	}
	const zIndex = options.zIndex ?? ((id: string) => $.get().order.indexOf(id) + 1);

	// ---- pointer drags ----
	/** A drag's shared part: the threshold, drag$, and ending once. */
	function drag(info: DragInfo, at: Point, step: (dx: number, dy: number) => void, finish: (moved: boolean) => void, undo: () => void): Drag {
		let moved = false, over = false;
		// drag$ is set once the pointer has gone DRAG_THRESHOLD px: a click on a title bar is no drag.
		const stop = () => { over = true; if (drag$.get().drag === info) drag$.set({ drag: null }); };
		return {
			info,
			move(to) {
				if (over) return;
				const dx = to.x - at.x, dy = to.y - at.y;
				if (!moved && Math.hypot(dx, dy) < DRAG_THRESHOLD) return;
				if (!moved) drag$.set({ drag: info });
				moved = true;
				step(dx, dy);
			},
			end() {
				if (over) return moved;
				stop();
				finish(moved);
				return moved;
			},
			cancel() {
				if (over) return;
				stop();
				undo();
			},
		};
	}

	function beginMove(id: string, at: Point): Drag | null {
		const s0 = $.get(), w0 = find(s0, id);
		if (!w0 || s0.compact) return null;
		const r0 = origin(), d0 = drawnGeom(w0, s0);
		let start = { x: d0.x + r0.x, y: d0.y + r0.y };
		let tiled = w0.maximized || !!w0.snap;
		// The zone under the pointer (snap.ts zoneAt()), previewed while the pointer is in it and applied
		// at the end. The zone the press was in counts only once the pointer has left it (a title bar
		// at the workspace's top).
		const zoneOf = (cx: number, cy: number): Zone | null => {
			if (w0.resizable === false) return null; // a fixed-size window takes no tile
			const r = origin();
			return zoneAt({ x: cx - r.x, y: cy - r.y }, $.get().area, -r.y);
		};
		const z0 = zoneOf(at.x, at.y);
		let live = z0 === null, zone: Zone | null = null;
		const show = (z: Zone | null) => {
			if (z === zone) return;
			zone = z;
			const { area } = $.get();
			preview$.set({ preview: z ? { id, zone: z, rect: z === "max" ? { x: 0, y: 0, w: area.w, h: area.h } : tileRect(z, area, gap), z: zIndex(id) } : null });
		};
		return drag({ id, kind: "move", cursor: "grabbing" }, at, (dx, dy) => {
			const s = $.get(), w = find(s, id);
			if (!w) return;
			if (tiled) {
				// Restored to its own size under the pointer, at the same share of its width.
				tiled = false;
				const r = origin();
				const share = d0.w ? (at.x - r0.x - d0.x) / d0.w : 0.5;
				start = { x: at.x - share * w.w, y: Math.max(r.y, at.y - titleH / 2) };
				commit({ ...s, windows: s.windows.map((o) => (o.id === id ? { ...o, maximized: false, ...UNSNAP, x: start.x - r.x, y: start.y - r.y } : o)) });
			}
			const r = origin();
			move(id, start.x + dx - r.x, start.y + dy - r.y);
			let z = zoneOf(at.x + dx, at.y + dy);
			if (!live) { if (z === z0) z = null; else live = true; }
			show(z);
		}, (moved) => {
			const z = zone;
			show(null);
			if (moved && z && !$.get().compact) patchWin(id, () => ({ x: w0.x, y: w0.y, maximized: z === "max", snap: z === "max" ? null : z, tileSize: undefined }) as Partial<W>);
		}, () => {
			show(null);
			patchWin(id, () => ({ x: w0.x, y: w0.y, maximized: w0.maximized, snap: w0.snap, tileSize: w0.tileSize }) as Partial<W>);
		});
	}

	function beginResize(id: string, edge: Edge, at: Point): Drag | null {
		const s0 = $.get(), w0 = find(s0, id);
		if (!w0 || s0.compact || w0.maximized || w0.resizable === false) return null;
		const g0 = drawnGeom(w0, s0);
		const minW = w0.minW ?? MIN_W, minH = w0.minH ?? MIN_H;
		return drag({ id, kind: "resize", cursor: CURSOR[edge], edge }, at, (dx, dy) => {
			const { area } = $.get();
			let { x, y, w, h } = g0;
			if (edge.includes("e")) w = clamp(g0.w + dx, minW, (area.w || Infinity) - g0.x);
			if (edge.includes("s")) h = clamp(g0.h + dy, minH, (area.h || Infinity) - g0.y);
			if (edge.includes("w")) { const nx = clamp(g0.x + dx, 0, g0.x + g0.w - minW); w = g0.w + g0.x - nx; x = nx; }
			if (edge.includes("n")) { const ny = clamp(g0.y + dy, 0, g0.y + g0.h - minH); h = g0.h + g0.y - ny; y = ny; }
			resize(id, { x, y, w, h });
		}, () => {}, () => {
			patchWin(id, () => ({ x: w0.x, y: w0.y, w: w0.w, h: w0.h, snap: w0.snap, tileSize: w0.tileSize }) as Partial<W>);
		});
	}

	return {
		state$: $, snapPreview$: preview$, drag$,
		open, close, remove, focus: focusWin, focusNext, minimizeAll, minimize, maximize, restore, move, resize, update,
		snap: snapTo, snapKey, fitTile, beginMove, beginResize,
		setArea, setOrigin, setCompact, reportSize,
		get: (id) => find($.get(), id),
		list: () => $.get().windows,
		focused: () => $.get().focused,
		isVisible: (w, s = $.get()) => {
			const win = typeof w === "string" ? find(s, w) : w;
			return !!win && isVisible(win, s);
		},
		showsMaximized, drawnGeom, snapGeom,
	};
}
