// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The mobile themes' home screen: under the windows (#desktop is raised
// over it by the themes' stylesheets), shown while no window is (state.ts
// isHome()), the launcher's apps as a phone has them:
// - pages of icons (the page's own apps, then a folder per group: apps.ts),
//   swiped sideways (scroll snapping), with dots under them that also turn
//   the pages;
// - a folder opens over the page (#m-folder: its name and its apps; a tap
//   outside, Esc or the back gesture closes it);
// - the search field (#dock-launcher: the page's launcher, which the themes
//   draw as their search or app list), and the pinned row (pins.ts: the
//   Dock's pins, apps and folders; a long press keeps an app there or takes
//   it away);
// - `top`: what the theme puts above the pages (Android's At a Glance).
// A pull down on the empty home screen opens `onPullDown` (iOS: search;
// Android: the notification shade), a swipe up `onSwipeUp` (Android: the app
// list). Each has its tap: the search field, the status bar.
import { useEffect, useLayoutEffect, useRef, useState, type ReactNode } from "react";
import { groups } from "../../apps/index.ts";
import { useInstalledGroups } from "../../installed.ts";
import { openPinned } from "../../components/Dock.tsx";
import { setLauncher } from "../../launcher.ts";
import { useHomeApps, type HomeApp, type HomeFolder } from "./apps.ts";
import { attachPullDown } from "./gestures.ts";
import { markFrom, useHome } from "./state.ts";
import { AppTile, FolderTile } from "./Tiles.tsx";
import { usePins } from "../../pins.ts";
import type { CSSProperties } from "react";

export interface HomeProps {
	variant: "ios" | "android";
	/** The pinned row's name in the tiles' menus. */
	dock: string;
	/** Over the pages. */
	top?: ReactNode;
	/** The search field's face. */
	search: ReactNode;
	/** The search field's place: over the pinned row (iOS) or under it (Android). */
	searchAt: "above" | "below";
	/** A cell's height, px (an icon, its label and the gap under it). */
	cellH: number;
	/** A cell's least width, px. */
	cellW: number;
	onPullDown?: () => void;
	onSwipeUp?: () => void;
	/** The folder view's look. */
	folderTitle?: (f: HomeFolder) => ReactNode;
}

type Entry = { kind: "app"; t: HomeApp } | { kind: "folder"; f: HomeFolder };

export function Home({ variant, dock, top, search, searchAt, cellH, cellW, onPullDown, onSwipeUp, folderTitle }: HomeProps) {
	const home = useHome();
	const { apps, folders, all } = useHomeApps();
	const pins = usePins();
	const [folder, setFolder] = useState<string | null>(null);
	const [page, setPage] = useState(0);
	const pagesRef = useRef<HTMLDivElement>(null);
	const root = useRef<HTMLDivElement>(null);
	const [grid, setGrid] = useState({ cols: 4, rows: 5 });

	// The grid's size from the pages' box.
	useLayoutEffect(() => {
		const el = pagesRef.current;
		if (!el) return;
		const read = () => {
			const w = el.clientWidth, h = el.clientHeight;
			if (!w || !h) return;
			const cols = Math.max(4, Math.min(8, Math.floor(w / cellW)));
			const rows = Math.max(2, Math.floor(h / cellH));
			setGrid((g) => (g.cols === cols && g.rows === rows ? g : { cols, rows }));
		};
		read();
		const ro = new ResizeObserver(read);
		ro.observe(el);
		return () => ro.disconnect();
	}, [cellW, cellH]);

	// Away from home, a folder closes.
	useEffect(() => { if (!home) setFolder(null); }, [home]);

	// The pull and the swipe on the empty home screen.
	useEffect(() => {
		const el = root.current;
		if (!el) return;
		const empty = (e: PointerEvent) => !(e.target as Element).closest("button, a, input, [role=dialog]");
		const offs: (() => void)[] = [];
		if (onPullDown) offs.push(attachPullDown(el, { may: empty, follow: () => {}, end: (open) => { if (open) onPullDown(); } }));
		if (onSwipeUp) offs.push(attachPullDown(el, { up: true, may: empty, follow: () => {}, end: (open) => { if (open) onSwipeUp(); } }));
		return () => offs.forEach((f) => f());
	}, [onPullDown, onSwipeUp]);

	const entries: Entry[] = [...apps.map((t) => ({ kind: "app" as const, t })), ...folders.map((f) => ({ kind: "folder" as const, f }))];
	const per = grid.cols * grid.rows;
	const pages: Entry[][] = [];
	for (let i = 0; i < entries.length; i += per) pages.push(entries.slice(i, i + per));
	const open = folders.find((f) => f.id === folder) ?? null;
	const byId = new Map(all.map((t) => [t.id, t]));
	const groupsById = new Map(folders.map((f) => [f.id, f]));

	const turn = (i: number) => {
		const el = pagesRef.current;
		if (el) el.scrollTo({ left: i * el.clientWidth, behavior: "smooth" });
	};

	const searchField = (
		<button id="dock-launcher" type="button" className="m-search" aria-label="Search apps" onClick={() => setLauncher(true)}>{search}</button>
	);

	return (
		<div ref={root} className="m-home" data-m-home="" data-variant={variant} data-shown={home || undefined} aria-hidden={!home || undefined} inert={!home}
			style={{ "--m-cols": grid.cols, "--m-rows": grid.rows } as CSSProperties}>
			{top}
			<div ref={pagesRef} className="m-pages" aria-label="Home screen"
				onScroll={(e) => { const el = e.currentTarget; const p = Math.round(el.scrollLeft / Math.max(1, el.clientWidth)); if (p !== page) setPage(p); }}>
				{pages.map((p, i) => (
					<div key={i} className="m-page" role="group" aria-label={`Page ${i + 1} of ${pages.length}`}>
						{p.map((e) => e.kind === "app"
							? <AppTile key={e.t.id} t={e.t} dock={dock} />
							: <FolderTile key={e.f.id} f={e.f} dock={dock} onOpen={(f) => setFolder(f.id)} />)}
					</div>
				))}
			</div>
			{pages.length > 1 && (
				<div className="m-dots" role="tablist" aria-label="Pages">
					{pages.map((_, i) => (
						<button key={i} type="button" role="tab" aria-selected={i === page} aria-label={`Page ${i + 1}`} className="m-dot" onClick={() => turn(i)} />
					))}
				</div>
			)}
			{searchAt === "above" && searchField}
			<div className="m-dockrow" role="toolbar" aria-label={dock}>
				{pins.map((p) => {
					if (p.group) {
						const f = groupsById.get(p.group.id);
						return f ? <FolderTile key={p.key} f={f} dock={dock} label={false} onOpen={(x) => setFolder(x.id)} /> : null;
					}
					const t = byId.get(p.app.id);
					return t ? <PinnedTile key={p.key} t={t} dock={dock} /> : null;
				})}
			</div>
			{searchAt === "below" && searchField}
			{open && <FolderView f={open} dock={dock} title={folderTitle} onClose={() => setFolder(null)} />}
		</div>
	);
}

/** A pinned app: opened as the Dock opens it (its window or its terminal comes to the front, else it is launched, or a toast says why not). */
function PinnedTile({ t, dock }: { t: HomeApp; dock: string }) {
	return <AppTile t={t} dock={dock} label={false} run={(el) => { markFrom(el); openPinned(t.app); }} />;
}

/** A folder open over the home screen: its name, its apps; a tap outside, Esc or a back gesture closes it. */
export function FolderView({ f, dock, title, onClose, id = "m-folder" }: { f: HomeFolder; dock: string; title?: (f: HomeFolder) => ReactNode; onClose: () => void; id?: string }) {
	const box = useRef<HTMLDivElement>(null);
	useInstalledGroups(); // the guest's list arrives after boot
	useEffect(() => {
		const key = (e: KeyboardEvent) => { if (e.key === "Escape") { e.preventDefault(); e.stopImmediatePropagation(); onClose(); } };
		addEventListener("keydown", key, true);
		box.current?.querySelector<HTMLElement>("button")?.focus({ preventScroll: true });
		return () => removeEventListener("keydown", key, true);
	}, [onClose]);
	const group = groups().find((g) => g.id === f.id);
	return (
		<div className="m-folder-scrim" onClick={(e) => { if (e.target === e.currentTarget) onClose(); }}>
			<div ref={box} id={id} role="dialog" aria-label={f.title} className="m-folder-view">
				<h2 className="m-folder-title">{title ? title(f) : f.title}</h2>
				{group?.desc && <p className="m-folder-desc">{group.desc}</p>}
				<div className="m-folder-grid">
					{f.apps.map((t) => <AppTile key={t.id} t={t} dock={dock} onOpened={onClose} />)}
				</div>
			</div>
		</div>
	);
}
