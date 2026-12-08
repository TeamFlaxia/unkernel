// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// GNOME Shell's Activities overview (themes/types.ts Extras), over the
// page's own parts. Its two views (state.ts):
// - the window picker: the overview's dark background, the current
//   workspace as a card with the wallpaper (radius 30, its shadow) and the
//   next, empty one peeking in at the right edge, the search entry at the
//   top, the dash at the bottom (Dash.tsx: the page's Dock, restyled). The
//   windows themselves are laid out on the card (layout.ts, GNOME's own
//   rows): the real window elements (#win-<id>) are moved and scaled there
//   with a transform, and back when the overview closes, so what shows is
//   their live content. Over each, at this layer, its preview's chrome: a
//   press shows that window and leaves the overview; its app's icon
//   overlapping its bottom edge; under the pointer (or the focus) it grows
//   by 5 px a side and shows its title under the icon and a close button
//   on its corner; a right click opens its window menu (winmenu.tsx).
//   Minimized windows show too, fading in and out at their slots. Typing
//   (the entry has the focus, as GNOME's does) searches: the app grid opens
//   with the text in its field. Esc, Activities or the Super key close it.
// - the app grid: the page's launcher (Launcher.tsx, launcher.ts: its
//   tiles, folders, search, menus and keys), restyled (theme.css) to sit
//   between the panel and the dash over this background, the workspace card
//   shrunk to 15 % of the height above it; a press on the card (the grid's
//   empty space) or Esc goes back to the window picker; launching an app
//   closes the overview.
// GNOME's hot corner and workspace switching are left out (one workspace).
// Everything this sets outside its own elements (the root's
// data-gn-overview, the windows' inline transform, transition, opacity) is
// removed when the overview closes and when the theme goes.
import { useEffect, useLayoutEffect, useMemo, useRef, useState, type CSSProperties, type KeyboardEvent as ReactKeyboardEvent, type PointerEvent as ReactPointerEvent } from "react";
import { MetaIcon } from "../../components/icons.tsx";
import { Menu } from "../../components/Menu.tsx";
import { useDesktop } from "../../desktop.ts";
import { reducedMotion } from "../../hooks.ts";
import { APPLE } from "../../keys.ts";
import { KW } from "../../kw.ts";
import { ui$ } from "../../store.ts";
import { showWindow, windowItems } from "../../winmenu.tsx";
import { drawnGeom, useWm, wm, wm$, type WmWindow } from "../../wm.ts";
import { FX_END } from "../../wmfx.ts";
import { windowName } from "../../appwindows.ts";
import { Sym } from "./icons.tsx";
import { cardPadding, CLOSE_SIZE, ICON_OVERLAP, PREVIEW_ICON, spacingOf, windowSlots, workspaceCard, type Box, type Frame } from "./layout.ts";
import { closeOverview, gnome$, markBack, phase$, showApps, toggleOverview, useOverview, wentBack, type OverviewView } from "./state.ts";

/** The overview's animation (overview.js ANIMATION_TIME) and its curve (Clutter's EASE_OUT_QUAD). */
const MS = 250;
const EASE = "cubic-bezier(0.25, 0.46, 0.45, 0.94)";
/** windowPreview.js WINDOW_ACTIVE_SIZE_INC: a hovered preview grows by this much a side. */
const GROW = 5;
/** The dash's icon sizes (dash.js baseIconSizes) and what a tile adds round its icon: the dash's padding, the tile's, the edge offset. */
const DASH_SIZES = [16, 22, 24, 32, 48, 64];
const DASH_CHROME = 12 + 12 + 12 + 12;

const ms = () => (reducedMotion() ? 0 : MS);

/** The dash's icon size for the overview's height (16 % of it at most: overviewControls.js DASH_MAX_HEIGHT_RATIO). */
export function dashIcon(height: number): number {
	const room = Math.round(height * 0.16) - DASH_CHROME;
	let size = DASH_SIZES[0]!;
	for (const s of DASH_SIZES) if (s <= room) size = s;
	return size;
}

/** The page's size and the workspace's box on it, read again on a resize. */
function usePage() {
	const [page, setPage] = useState(() => ({ w: innerWidth, h: innerHeight }));
	useEffect(() => {
		const on = () => setPage({ w: innerWidth, h: innerHeight });
		addEventListener("resize", on);
		return () => removeEventListener("resize", on);
	}, []);
	return page;
}

/** The wallpaper as the page shows it, again, for a workspace card. */
function WallpaperClone() {
	const shown = useDesktop((s) => s.shown);
	const dim = useDesktop((s) => s.prefs.dim);
	if (!shown || shown.key === "default") return <div className="gn-wp-default" />;
	if (shown.url) return (
		<>
			<img src={shown.blurUrl ?? shown.url} alt="" draggable={false} />
			<div style={{ backgroundColor: `rgb(0 0 0 / ${Math.round(dim * 100)}%)` }} />
		</>
	);
	return <div style={{ background: shown.css }} />;
}

/** An app's icon as the overview draws it: its colours on a rounded square, its glyph in white (or a neutral square). */
export function AppTile({ win, size }: { win: WmWindow; size: number }) {
	const c = win.meta.colors;
	return (
		<span className="gn-app-icon" style={{ width: size, height: size, ...(c ? { backgroundImage: `linear-gradient(135deg, ${c[0]}, ${c[1]})` } : {}) }}>
			<MetaIcon meta={win.meta} size={Math.round(size * 0.5)} />
		</span>
	);
}

const inflate = (b: Box, by: number): Box => {
	const s = (b.w + 2 * by) / b.w;
	return { x: b.x - by, y: b.y - (b.h * s - b.h) / 2, w: b.w * s, h: b.h * s };
};
const boxStyle = (b: Box): CSSProperties => ({ left: b.x, top: b.y, width: b.w, height: b.h });

/** Type into the app grid's field: the launcher mounts a frame or two after it opens. */
function typeIntoGrid(text: string, tries = 20): void {
	const field = document.querySelector<HTMLInputElement>("#launcher input[type=search]");
	if (!field) {
		if (tries > 0 && ui$().get().launcher) requestAnimationFrame(() => typeIntoGrid(text, tries - 1));
		return;
	}
	// The launcher's field is React's: set it as the browser would, so its onChange runs.
	Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value")!.set!.call(field, field.value + text);
	field.dispatchEvent(new Event("input", { bubbles: true }));
	field.focus({ preventScroll: true });
}

export function Overview() {
	const view = useOverview();
	const page = usePage();
	const windows = useWm((s) => s.windows);
	const compact = useWm((s) => s.compact);
	const area = useWm((s) => s.area);
	const [hover, setHover] = useState<string | null>(null);
	const [menu, setMenu] = useState<{ id: string; at: DOMRect } | null>(null);
	const search = useRef<HTMLInputElement>(null);
	/** When a preview's close button was last pressed. */
	const closedAt = useRef(-Infinity);
	/** The last view shown, kept while the overview leaves. */
	const last = useRef<Exclude<OverviewView, "closed">>("windows");
	if (view !== "closed") last.current = view;
	const shownView = view === "closed" ? last.current : view;

	// The overview's frame: below the panel (the workspace's top), the dash's room at the bottom.
	const frame = useMemo<Frame>(() => {
		const ws = document.getElementById("workspace")?.getBoundingClientRect();
		const top = ws?.top ?? 32;
		const bottom = compact && ws ? ws.bottom : page.h;
		const dash = compact ? 0 : dashIcon(page.h - top) + DASH_CHROME;
		return { top, bottom, width: page.w, dash, monitor: { w: page.w, h: page.h } };
		// The workspace's box follows the page's size, the compact mode and the wm's area.
	}, [page, compact, area.w, area.h]);
	const card = workspaceCard(frame, shownView);
	const spacing = spacingOf(frame);
	const ws = document.getElementById("workspace")?.getBoundingClientRect();
	const wsX = ws?.left ?? 0, wsY = ws?.top ?? frame.top;
	const items = windows.map((w) => {
		const g = drawnGeom(w);
		return { id: w.id, box: { x: wsX + g.x, y: wsY + g.y, w: g.w, h: g.h } };
	});
	const pad = shownView === "windows" ? Math.max(spacing, cardPadding(card)) : Math.max(4, Math.round(cardPadding(card) / 2));
	const slotArea: Box = { x: card.x + pad, y: card.y + pad, w: card.w - 2 * pad, h: card.h - 2 * pad - (shownView === "windows" ? Math.round(PREVIEW_ICON * (1 - ICON_OVERLAP)) : 0) };
	const slots = windowSlots(items, slotArea, page.h);
	const open = view !== "closed";

	// ---- the windows: moved onto the card, and back ----
	/** The windows moved, and whether each was hidden (minimized) when it was. */
	const moved = useRef(new Map<HTMLElement, boolean>());
	const leaveTimer = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);
	const reset = (el: HTMLElement) => {
		for (const p of ["transform", "transform-origin", "transition", "opacity"]) el.style.removeProperty(p);
		el.dispatchEvent(new CustomEvent(FX_END, { bubbles: true }));
	};
	const finish = () => {
		clearTimeout(leaveTimer.current);
		for (const el of moved.current.keys()) reset(el);
		moved.current.clear();
		delete document.documentElement.dataset.gnOverview;
		document.documentElement.style.removeProperty("--gn-dash-icon");
		if (phase$.get().phase !== "closed") phase$.set({ phase: "closed" });
	};
	useLayoutEffect(() => {
		const root = document.documentElement;
		if (open) {
			clearTimeout(leaveTimer.current);
			root.dataset.gnOverview = view;
			root.style.setProperty("--gn-dash-icon", `${frame.dash ? frame.dash - DASH_CHROME : 0}px`);
			if (phase$.get().phase !== "open") phase$.set({ phase: "open" });
			const seen = new Set<HTMLElement>();
			for (const it of items) {
				const el = document.getElementById(`win-${it.id}`);
				const slot = slots.get(it.id);
				if (!el || !slot) continue;
				seen.add(el);
				const b = it.id === hover && view === "windows" ? inflate(slot, GROW) : slot;
				const t = `translate(${b.x - it.box.x}px, ${b.y - it.box.y}px) scale(${b.w / it.box.w})`;
				if (!moved.current.has(el)) {
					const hidden = el.hasAttribute("data-hidden");
					moved.current.set(el, hidden);
					el.style.transformOrigin = "0 0";
					if (hidden) {
						// A minimized window fades in at its slot.
						el.style.transition = "none";
						el.style.transform = t;
						el.style.opacity = "0";
						void el.offsetWidth;
					}
				}
				el.style.transition = `transform ${ms()}ms ${EASE}, opacity ${ms()}ms ${EASE}`;
				el.style.transform = t;
				el.style.opacity = "";
			}
			for (const el of [...moved.current.keys()]) if (!seen.has(el)) { moved.current.delete(el); reset(el); }
			return;
		}
		if (phase$.get().phase !== "open") return;
		root.dataset.gnOverview = "leaving";
		phase$.set({ phase: "leaving" });
		for (const [el] of moved.current) {
			// Shown now: back to its place; still minimized: it fades where it is.
			if (el.hasAttribute("data-hidden")) el.style.opacity = "0";
			else el.style.transform = "";
		}
		leaveTimer.current = setTimeout(finish, ms() + 20);
	});
	// The theme goes (or the page): nothing stays moved.
	useEffect(() => finish, []);
	// The terminals' font is Adwaita Mono under this theme: they measure their cells again once it is in, and after the theme
	// goes (wterms.ts on FX_END), so their grids fit the font they draw with.
	useEffect(() => {
		const refit = () => document.getElementById("app")?.dispatchEvent(new CustomEvent(FX_END, { bubbles: true }));
		let live = true;
		refit();
		void document.fonts?.load('14px "Adwaita Mono"').then(() => { if (live) refit(); }, () => {});
		return () => { live = false; setTimeout(refit, 50); };
	}, []);

	// ---- what closes it, and what it does with the keys ----
	useEffect(() => {
		if (!open) return;
		// A window that opens, or one that takes the focus, leaves the overview (GNOME: activating a window does).
		// Not the focus a closed window hands on (a preview's close button keeps the overview).
		let { focused, windows: list } = wm$.get();
		const offWm = wm$.subscribe(() => {
			const s = wm$.get();
			const opened = s.windows.some((w) => !list.some((x) => x.id === w.id));
			const gone = list.some((x) => !s.windows.some((w) => w.id === x.id));
			const handed = gone || performance.now() - closedAt.current < 1000;
			if (opened || (s.focused !== focused && !handed)) closeOverview();
			focused = s.focused; list = s.windows;
		});
		// The app grid closing: back to the window picker when asked (Esc, its empty space, Show Apps), else (an app launched) all of it.
		let grid = ui$().get().launcher;
		const offUi = ui$().subscribe(() => {
			const now = ui$().get().launcher;
			if (grid && !now && !wentBack()) gnome$.set({ open: false });
			grid = now;
		});
		const down = (e: PointerEvent) => {
			const t = e.target as Element | null;
			if (!t?.closest) return;
			// Show Apps, the grid's own backdrop (a folder's backdrop only closes the folder).
			if (t.closest("#dock-launcher") || t.id === "launcher" || (t.closest("#launcher") && t.hasAttribute("data-backdrop"))) markBack();
		};
		const key = (e: KeyboardEvent) => {
			if (e.key === "Escape" && ui$().get().launcher) markBack();
		};
		// The dash: a press on the focused window's app shows it (the page's Dock would minimize it), then leaves.
		const click = (e: MouseEvent) => {
			const t = (e.target as Element | null)?.closest?.("#dock .dock-tile, #dock-stack button");
			if (!t || t.id === "dock-launcher" || t.id.startsWith("dock-group-")) return;
			const id = t.getAttribute("data-win"), s = wm$.get();
			if (id && s.focused === id && !wm.get(id)?.minimized) {
				e.preventDefault();
				e.stopPropagation();
				closeOverview();
				return;
			}
			setTimeout(closeOverview, 0);
		};
		document.addEventListener("pointerdown", down, true);
		document.addEventListener("keydown", key, true);
		document.addEventListener("click", click, true);
		return () => {
			offWm(); offUi();
			document.removeEventListener("pointerdown", down, true);
			document.removeEventListener("keydown", key, true);
			document.removeEventListener("click", click, true);
		};
	}, [open]);

	// The window picker takes the keyboard: its search entry has the focus (not on touch: the on-screen keyboard), and gives it back.
	const prevFocus = useRef<HTMLElement | null>(null);
	const picker = view === "windows";
	useEffect(() => {
		if (!picker) return;
		const a = document.activeElement as HTMLElement | null;
		if (a && !a.closest("#gn-overview, #launcher")) prevFocus.current = a;
		if (!KW.config.coarse) search.current?.focus({ preventScroll: true });
		const esc = (e: KeyboardEvent) => {
			if (e.key !== "Escape" || e.ctrlKey || e.altKey || e.metaKey || e.shiftKey) return;
			e.preventDefault();
			e.stopPropagation();
			closeOverview();
		};
		document.addEventListener("keydown", esc, true);
		return () => document.removeEventListener("keydown", esc, true);
	}, [picker]);
	useEffect(() => {
		if (open) return;
		const a = document.activeElement;
		const back = prevFocus.current;
		prevFocus.current = null;
		if ((!a || a === document.body || a.closest("#gn-overview")) && back?.isConnected) back.focus({ preventScroll: true });
	}, [open]);

	// The Super key alone (not on Apple devices, where it is ⌘) opens and closes the overview, as in GNOME.
	useEffect(() => {
		if (APPLE) return;
		let alone = false;
		const down = (e: KeyboardEvent) => { alone = e.key === "Meta" && !e.repeat ? true : e.key === "Meta" ? alone : false; };
		const up = (e: KeyboardEvent) => { if (e.key === "Meta" && alone) toggleOverview(); alone = false; };
		const blur = () => { alone = false; };
		addEventListener("keydown", down, true);
		addEventListener("keyup", up, true);
		addEventListener("blur", blur);
		return () => {
			removeEventListener("keydown", down, true);
			removeEventListener("keyup", up, true);
			removeEventListener("blur", blur);
		};
	}, []);

	const activate = (id: string) => {
		closeOverview();
		showWindow(id);
	};
	const onKeys = (e: ReactKeyboardEvent) => {
		if (!e.key.startsWith("Arrow")) return;
		const list = [...document.querySelectorAll<HTMLElement>("#gn-overview .gn-preview-hit")];
		if (!list.length) return;
		e.preventDefault();
		const i = list.indexOf(document.activeElement as HTMLElement);
		const n = e.key === "ArrowRight" || e.key === "ArrowDown" ? i + 1 : i < 0 ? list.length - 1 : i - 1;
		list[(n + list.length) % list.length]!.focus();
	};
	const menuItems = menu ? windowItems(menu.id) : null;
	const leaving = !open;
	const nextCard: Box = { x: card.x + card.w + spacing, y: card.y, w: card.w, h: card.h };

	return (
		<>
			{/* Under the windows (#app's layer -1, after the wallpaper): the background and the workspace cards. */}
			<div className="gn-ov-bg" aria-hidden="true" data-show={open || undefined}>
				{(open || leaving) && (
					<>
						<div className="gn-ws-card" data-view={shownView} style={boxStyle(card)}><WallpaperClone /></div>
						{shownView === "windows" && <div className="gn-ws-card gn-ws-next" style={boxStyle(nextCard)}><WallpaperClone /></div>}
					</>
				)}
			</div>
			{open && (
				<div id="gn-overview" role="dialog" aria-label="Activities overview" data-view={view} onKeyDown={onKeys}>
					{view === "windows" && (
						<>
							<label className="gn-search" style={{ top: frame.top + 12 }}>
								<Sym name="system-search" />
								<input ref={search} type="search" placeholder="Type to search" aria-label="Search the apps" autoComplete="off" spellCheck={false}
									onChange={(e) => {
										const v = e.target.value;
										e.target.value = "";
										if (!v) return;
										showApps();
										typeIntoGrid(v);
									}} />
							</label>
							{/* The workspace's empty space: a press leaves the overview. */}
							<div className="gn-ws-hit" style={boxStyle(card)} onClick={closeOverview} />
							<div className="gn-ws-hit" style={boxStyle(nextCard)} onClick={closeOverview} />
							{windows.map((w) => {
								const slot = slots.get(w.id);
								if (!slot) return null;
								const on = hover === w.id;
								const b = on ? inflate(slot, GROW) : slot;
								const name = windowName(w);
								const iconY = b.y + b.h - PREVIEW_ICON * ICON_OVERLAP;
								return (
									<div key={w.id} className="gn-preview" data-hover={on || undefined}
										onPointerEnter={(e: ReactPointerEvent) => { if (e.pointerType === "mouse") setHover(w.id); }}
										onPointerLeave={() => setHover((h) => (h === w.id ? null : h))}>
										<button type="button" className="gn-preview-hit" style={boxStyle(b)} aria-label={`${name}${w.minimized ? ", minimized" : ""}`}
											onFocus={() => setHover(w.id)} onBlur={() => setHover((h) => (h === w.id ? null : h))}
											onClick={() => activate(w.id)}
											onAuxClick={(e) => { if (e.button === 1 && w.closable !== false) { closedAt.current = performance.now(); wm.close(w.id); } }}
											onContextMenu={(e) => { e.preventDefault(); setMenu({ id: w.id, at: new DOMRect(e.clientX, e.clientY, 0, 0) }); }} />
										<span className="gn-preview-icon" style={{ left: b.x + b.w / 2 - PREVIEW_ICON / 2, top: iconY }}><AppTile win={w} size={PREVIEW_ICON} /></span>
										<span className="gn-caption" style={{ left: b.x + b.w / 2, top: iconY + PREVIEW_ICON + 6, maxWidth: Math.max(b.w, 120) }}>{name}</span>
										{w.closable !== false && (
											<button type="button" className="gn-preview-close" aria-label={`Close ${name}`} title="Close"
												style={{ left: b.x + b.w - CLOSE_SIZE / 2, top: b.y - CLOSE_SIZE / 2 }}
												onFocus={() => setHover(w.id)} onClick={() => { closedAt.current = performance.now(); wm.close(w.id); }}>
												<Sym name="window-close" />
											</button>
										)}
									</div>
								);
							})}
						</>
					)}
					{menu && menuItems && <Menu id="gn-preview-menu" label={wm.get(menu.id)?.title ?? ""} items={menuItems} anchor={menu.at} point onClose={() => setMenu(null)} />}
				</div>
			)}
		</>
	);
}
