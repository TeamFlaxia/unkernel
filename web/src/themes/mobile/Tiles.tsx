// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The mobile themes' app icons (the home screen, the dock row, the app list
// and search): an app's tile (its glyph on its colours, its name under it)
// and a folder's (its first apps' glyphs in small), as buttons. A tap opens
// (apps.ts openApp(): launched, or why not in a toast); a long press (or a
// right click, or the context menu key) opens the tile's menu (Open, Keep
// in or Remove from the pinned row: apps.ts), drawn by the page's Menu at
// the tile. A tile whose app is being installed (installer.ts) shows the
// install's progress as a ring over its glyph; one whose app runs, a dot.
// The theme's stylesheet draws the shapes (.m-icon: a rounded square on
// iOS, a circle on Android) and sizes (--m-icon).
import { useState, type CSSProperties, type MouseEvent as ReactMouseEvent, type ReactNode } from "react";
import { AppGlyph } from "../../components/icons.tsx";
import { Menu, type MenuEntry } from "../../components/Menu.tsx";
import { useLongPress } from "../../hooks.ts";
import type { HomeApp, HomeFolder } from "./apps.ts";
import { appItems, folderItems, openApp } from "./apps.ts";

/** A tile's menu: where, and its items. */
interface TileMenu { at: DOMRect; items: MenuEntry[]; header: string }

function useTileMenu(build: () => { items: MenuEntry[]; header: string }) {
	const [menu, setMenu] = useState<TileMenu | null>(null);
	const show = (el: Element) => { const b = build(); setMenu({ at: el.getBoundingClientRect(), ...b }); };
	const long = useLongPress(({ el }) => show(el), { ms: 450 });
	const onContextMenu = (e: ReactMouseEvent<HTMLElement>) => { e.preventDefault(); if (!long.context()) show(e.currentTarget); };
	const node = menu && (
		<Menu id="m-tile-menu" label={menu.header} header={menu.header} items={menu.items} anchor={menu.at} onClose={() => setMenu(null)} />
	);
	return { long, onContextMenu, node, open: !!menu };
}

/** The ring of an install in progress over a glyph (0 to 1; null: unknown, it turns). */
function InstallRing({ p }: { p: number | null }) {
	return (
		<svg className="m-ring" viewBox="0 0 36 36" aria-hidden="true" data-spin={p == null || undefined} style={{ "--p": p ?? 0.25 } as CSSProperties}>
			<circle cx="18" cy="18" r="15" className="m-ring-track" />
			<circle cx="18" cy="18" r="15" pathLength="100" transform="rotate(-90 18 18)" className="m-ring-arc" />
		</svg>
	);
}

/** An app's or group's icon face: its glyph on its gradient. */
export function Face({ icon, colors, children }: { icon: HomeApp["icon"]; colors: [string, string]; children?: ReactNode }) {
	return (
		<span className="m-icon" aria-hidden="true" style={{ "--c0": colors[0], "--c1": colors[1] } as CSSProperties}>
			<AppGlyph icon={icon} className="m-glyph" textClassName="m-glyph-text" />
			{children}
		</span>
	);
}

/**
 * An app's tile. `dock`: the pinned row's name in its menu ("Dock",
 * "Favourites"); `label`: show the name (not in the dock row); `run`: how
 * it opens (default openApp()); `onOpened`: after it did (a folder closes).
 */
export function AppTile({ t, dock, label = true, run, onOpened }: { t: HomeApp; dock: string; label?: boolean; run?: (el: Element | null) => void; onOpened?: () => void }) {
	const open = (el?: Element | null) => { if (run) run(el ?? null); else openApp(t, el); onOpened?.(); };
	const m = useTileMenu(() => ({ header: t.title, items: appItems(t, dock, () => open(document.querySelector(`[data-app="${CSS.escape(t.id)}"] .m-icon`))) }));
	const inst = t.install?.state === "running" ? t.install : undefined;
	const note = [t.running, t.why, inst && "installing"].filter(Boolean).join(", ");
	return (
		<>
			<button type="button" className="m-app" data-app={t.id} data-off={t.why ? "" : undefined} data-running={t.running ? "" : undefined}
				data-menu={m.open || undefined} aria-label={note ? `${t.title} (${note})` : t.title} title={t.desc}
				{...m.long.handlers} onContextMenu={m.onContextMenu}
				onClick={(e) => { if (m.long.consumed()) return; open(e.currentTarget.querySelector(".m-icon")); }}>
				<Face icon={t.icon} colors={t.colors}>{inst && <InstallRing p={inst.progress} />}</Face>
				{label && <span className="m-label">{t.title}</span>}
			</button>
			{m.node}
		</>
	);
}

/** A folder's tile: its first nine apps' glyphs in small (the theme shows as many as fit its shape). */
export function FolderTile({ f, dock, label = true, onOpen }: { f: HomeFolder; dock: string; label?: boolean; onOpen: (f: HomeFolder) => void }) {
	const m = useTileMenu(() => ({ header: f.title, items: folderItems(f, dock, () => onOpen(f)) }));
	return (
		<>
			<button type="button" className="m-app m-folder" data-folder={f.id} data-off={f.off ? "" : undefined} data-running={f.running ? "" : undefined}
				data-menu={m.open || undefined} aria-label={`${f.title} folder, ${f.apps.length} apps`} aria-haspopup="dialog" title={f.group.desc}
				{...m.long.handlers} onContextMenu={m.onContextMenu}
				onClick={() => { if (m.long.consumed()) return; onOpen(f); }}>
				<span className="m-icon m-folder-icon" aria-hidden="true">
					{f.apps.slice(0, 9).map((a) => (
						<span key={a.id} className="m-mini" style={{ "--c0": a.colors[0], "--c1": a.colors[1] } as CSSProperties}>
							<AppGlyph icon={a.icon} className="m-glyph" textClassName="m-glyph-text" />
						</span>
					))}
				</span>
				{label && <span className="m-label">{f.title}</span>}
			</button>
			{m.node}
		</>
	);
}
