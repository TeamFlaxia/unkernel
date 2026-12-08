// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// Kickoff, Plasma's Application Launcher, in the launcher's place (#launcher
// while ui$().launcher is set: the panel's button, the page's shortcuts,
// Ctrl-Shift-O and the rest, launcher.ts): a popup above the panel at its
// left, the Plasma style's dialog surface. As plasma-desktop's
// applets/kickoff:
// - the header: the user (unkernel's mark and the host's name) over the
//   sidebar's width, the search field (typing anywhere goes there), the
//   Configure button (Settings, Desktop) and Keep Open (the pin: presses
//   outside no longer close it);
// - Applications: the sidebar (Favorites, All Applications, then the
//   launcher's groups, apps/index.ts GROUPS, as categories with their
//   icons), the content to its right: Favorites as a grid (the apps and
//   groups kept, pins.ts: a group's opens its category), the rest as a list
//   with each app's description; a search lists every app it matches (the
//   title, the id, the description, the group's title);
// - Places: the page's own places (Settings, System, the kernel log, the
//   keyboard shortcuts, the wallpaper, About), as the Control Center has them;
// - the footer: the Applications and Places tabs under the sidebar, the
//   leave buttons on the right (Sleep: Suspend or Resume; Restart: Reboot,
//   which asks first).
// An app runs as from the page's launcher (launcher.ts launch(); one the
// page cannot run is dimmed, why in its tooltip and a toast). A right click
// on an app (or a long press) opens its menu: Open, Add to or Remove from
// Favorites. Keys: the arrows move the selection in the content (by rows
// in the grid), Enter runs it, Esc clears the search, else closes; Tab and
// Shift-Tab move through the controls. A press outside closes it (not while
// pinned), as does the panel's button.
import { useEffect, useLayoutEffect, useMemo, useReducer, useRef, useState, type KeyboardEvent as RKeyboardEvent, type ReactNode } from "react";
import { groups } from "../../apps/index.ts";
import { useInstalledGroups } from "../../installed.ts";
import { isPageApp, type App, type Group } from "../../apps/types.ts";
import { openAbout } from "../../components/About.tsx";
import { MetaIcon } from "../../components/icons.tsx";
import { Menu } from "../../components/Menu.tsx";
import { useLongPress, useOutsidePress } from "../../hooks.ts";
import { KW } from "../../kw.ts";
import { launch, setLauncher, unavailable } from "../../launcher.ts";
import { canPin, canPinGroup, isPinned, pin, unpin, usePins } from "../../pins.ts";
import { isRunning, isStopped, useStore } from "../../store.ts";
import { openSection, openSettings, SETTINGS, SYSTEM } from "../../sysapps.ts";
import { newTerminalWindow } from "../../terminals.ts";
import { BIcon, DefIcon, GROUP_ICON, type IconName } from "./icons.tsx";

export function Kickoff() {
	const open = useStore((s) => s.launcher);
	return open ? <Popup /> : null;
}

/** An entry in the content: an app, a favorite group, or one of Places. */
interface Entry {
	key: string;
	title: string;
	desc?: string;
	icon: ReactNode;
	/** Why it cannot run now (dimmed, its tooltip). */
	why?: string | null;
	run(): void;
	/** Its app, for its menu (Open, Favorites). */
	app?: App;
	group?: Group;
}

type Page = "apps" | "places";
/** The sidebar's choice on Applications: Favorites, All Applications, or a group's id. */
type Cat = "fav" | "all" | string;

const close = () => setLauncher(false);

/** The panel's top: Kickoff stands above it, at its left. */
function usePlace(): { left: number; bottom: number; maxH: number } {
	const [, relayout] = useReducer((n: number) => n + 1, 0);
	useEffect(() => { addEventListener("resize", relayout); return () => removeEventListener("resize", relayout); }, []);
	const p = document.querySelector("#dock .kde-panel")?.getBoundingClientRect();
	const top = p?.height ? p.top : innerHeight - 54;
	const left = p?.width ? p.left : 8;
	return { left, bottom: Math.round(innerHeight - top + 6), maxH: Math.round(top - 14) };
}

function Popup() {
	const stopped = useStore(isStopped);
	const running = useStore(isRunning);
	const suspended = useStore((s) => s.suspended);
	const pins = usePins();
	const [page, setPage] = useState<Page>("apps");
	const [cat, setCat] = useState<Cat>("fav");
	const [query, setQuery] = useState("");
	const [sel, setSel] = useState(-1);
	const [pinned, setPinned] = useState(false);
	const [menu, setMenu] = useState<{ e: Entry; at: DOMRect } | null>(null);
	const box = useRef<HTMLDivElement>(null);
	const input = useRef<HTMLInputElement>(null);
	const content = useRef<HTMLDivElement>(null);
	const place = usePlace();
	const q = query.trim().toLowerCase();
	useInstalledGroups(); // the guest's list arrives after boot

	const appEntry = (a: App): Entry => {
		const why = !isPageApp(a) && stopped ? "the system is not running" : unavailable(a);
		return {
			key: `app-${a.id}`, title: a.title, desc: a.desc, app: a, why,
			icon: <DefIcon icon={a.icon} colors={a.colors} title={a.title} size={32} />,
			run: () => { if (why) { KW.ui?.toast(`${a.title}: ${why}`); return; } close(); void launch(a); },
		};
	};
	const gs = groups().filter((g) => g.apps.some((a) => !a.hidden));
	const all = gs.flatMap((g) => g.apps.filter((a) => !a.hidden));

	const entries: Entry[] = useMemo(() => {
		if (q) {
			const title = new Map(gs.map((g) => [g.id, g.title]));
			return all.filter((a) => `${a.title} ${a.id} ${a.desc} ${title.get(a.group) ?? ""}`.toLowerCase().includes(q)).map(appEntry);
		}
		if (page === "places") {
			const place = (key: string, title: string, desc: string, icon: ReactNode, run: () => void): Entry => ({ key, title, desc, icon, run: () => { close(); run(); } });
			const icon = (n: IconName) => <span className="kde-place-icon"><BIcon name={n} size={22} /></span>;
			return [
				place("settings", "Settings", "The page's settings: boot options, storage, network, devices, the desktop", <span className="kde-place-icon"><MetaIcon meta={SETTINGS} size={22} /></span>, openSettings),
				place("system", "System", "The machine: its state, resources, processes and the boot", <span className="kde-place-icon"><MetaIcon meta={SYSTEM} size={22} /></span>, () => openSection("status")),
				place("terminal", "New Terminal", "A new Terminal window", icon("terminal"), newTerminalWindow),
				place("log", "Kernel Log", "The kernel's messages", icon("computer"), () => openSection("log")),
				place("keys", "Keyboard Shortcuts", "Every shortcut of the page", icon("configure"), () => openSection("keys")),
				place("wallpaper", "Wallpaper", "Settings, Desktop: the wallpaper and the desktop's look", icon("userDesktop"), () => openSection("desktop")),
				place("about", "About unkernel", "Linux on WebAssembly", icon("helpAbout"), openAbout),
			];
		}
		if (cat === "fav") {
			return pins.map((p): Entry => p.app ? appEntry(p.app) : {
				key: `group-${p.group.id}`, title: p.group.title, desc: p.group.desc, group: p.group,
				icon: <DefIcon icon={p.group.icon} colors={p.group.colors} title={p.group.title} size={32} />,
				run: () => { setCat(p.group.id); setSel(-1); },
			});
		}
		const list = cat === "all" ? [...all].sort((a, b) => a.title.localeCompare(b.title)) : (gs.find((g) => g.id === cat)?.apps.filter((a) => !a.hidden) ?? []);
		return list.map(appEntry);
		// appEntry reads stopped (in the deps).
	}, [q, page, cat, pins, all, stopped]);
	const grid = !q && page === "apps" && cat === "fav";

	// A new list: the first entry selected while searching, none otherwise (the mouse picks).
	useEffect(() => setSel(q ? 0 : -1), [q, page, cat]);
	useEffect(() => {
		if (!KW.config.coarse) input.current?.focus({ preventScroll: true });
		else box.current?.focus({ preventScroll: true });
	}, []);
	useLayoutEffect(() => {
		content.current?.querySelector<HTMLElement>(`[data-idx="${sel}"]`)?.scrollIntoView({ block: "nearest" });
	}, [sel]);
	// Esc anywhere (the focus may be in a terminal after a click): the search, then Kickoff.
	useEffect(() => {
		const key = (e: KeyboardEvent) => {
			if (e.key !== "Escape" || document.querySelector('[role="menu"]')) return;
			e.preventDefault();
			e.stopImmediatePropagation();
			if (input.current?.value) setQuery("");
			else close();
		};
		addEventListener("keydown", key, true);
		return () => removeEventListener("keydown", key, true);
	}, []);
	useOutsidePress((t) => pinned || !!box.current?.contains(t as Node) || !!(t as Element | null)?.closest?.('#dock-launcher, [role="menu"]'), close);

	const columns = () => {
		const c = content.current?.querySelector<HTMLElement>(".kde-ko-grid");
		if (!c) return 1;
		return getComputedStyle(c).gridTemplateColumns.split(" ").length || 1;
	};
	const onKey = (e: RKeyboardEvent<HTMLDivElement>) => {
		const n = entries.length;
		const step = (d: number) => { e.preventDefault(); setSel((s) => (n ? Math.min(n - 1, Math.max(0, s < 0 ? 0 : s + d)) : -1)); };
		switch (e.key) {
			case "ArrowDown": step(grid ? columns() : 1); break;
			case "ArrowUp": step(grid ? -columns() : -1); break;
			case "ArrowRight": if (grid) step(1); break;
			case "ArrowLeft": if (grid) step(-1); break;
			case "Enter": if (sel >= 0 && entries[sel]) { e.preventDefault(); entries[sel]!.run(); } break;
			default:
				// Typing goes to the search field.
				if (e.key.length === 1 && !e.ctrlKey && !e.metaKey && !e.altKey && document.activeElement !== input.current) input.current?.focus();
		}
	};

	const menuItems = (en: Entry) => {
		const t = en.app ? { app: en.app } : en.group ? { group: en.group } : null;
		const can = t && (t.app ? canPin(t.app) : canPinGroup(t.group));
		return [
			{ label: "Open", disabled: !!en.why, run: en.run },
			...(t && can ? [null, isPinned(t) ? { label: "Remove from Favorites", run: () => unpin(t) } : { label: "Add to Favorites", run: () => pin(t) }] : []),
		];
	};
	const sideW = 224;
	const power: { id: string; label: string; icon: IconName; run: () => void; off?: boolean }[] = [
		suspended ? { id: "kde-ko-resume", label: "Resume", icon: "suspend", run: () => KW.ui?.resume() }
			: { id: "kde-ko-sleep", label: "Sleep", icon: "suspend", off: !running || !KW.suspend, run: () => KW.ui?.suspend() },
		{ id: "kde-ko-restart", label: "Restart", icon: "reboot", run: () => void KW.ui?.confirmReboot() },
	];

	return (
		<div id="launcher" ref={box} role="dialog" aria-label="Application Launcher" tabIndex={-1} onKeyDown={onKey}
			className="kde-kickoff" style={{ left: place.left, bottom: place.bottom, maxHeight: place.maxH }}>
			<header className="kde-ko-head">
				<div className="kde-ko-user" style={{ width: sideW }}>
					<span className="kde-ko-avatar" aria-hidden="true"><BIcon name="startHere" size={18} /></span>
					<span className="truncate">unkernel</span>
				</div>
				<label className="kde-ko-search">
					<BIcon name="search" size={16} />
					<input ref={input} type="search" placeholder="Search…" aria-label="Search" value={query} spellCheck={false} autoComplete="off"
						onChange={(e) => setQuery(e.target.value)} />
				</label>
				<button type="button" className="kde-tool" aria-label="Configure Application Launcher…" title="Configure Application Launcher…"
					onClick={() => { close(); openSection("desktop"); }}><BIcon name="configure" size={16} /></button>
				<button type="button" className="kde-tool" aria-pressed={pinned} aria-label="Keep Open" title="Keep Open" onClick={() => setPinned(!pinned)}>
					<BIcon name="pin" size={16} />
				</button>
			</header>
			<div className="kde-ko-body">
				{!q && (
					<nav className="kde-ko-side" style={{ width: sideW }} aria-label={page === "apps" ? "Categories" : "Places"}>
						{page === "apps" ? (
							<>
								<SideItem on={cat === "fav"} icon="bookmarks" label="Favorites" onClick={() => setCat("fav")} />
								<SideItem on={cat === "all"} icon="allApps" label="All Applications" onClick={() => setCat("all")} />
								<div role="separator" className="kde-ko-sep" />
								{gs.map((g) => <SideItem key={g.id} on={cat === g.id} icon={GROUP_ICON[g.id] ?? "other"} label={g.title} onClick={() => setCat(g.id)} />)}
							</>
						) : <SideItem on icon="computer" label="Computer" onClick={() => {}} />}
					</nav>
				)}
				<div ref={content} className="kde-ko-content" role="listbox" aria-label={q ? "Search results" : "Applications"}>
					{!entries.length && <p className="kde-ko-empty">{q ? "No matches" : cat === "fav" ? "No favorites: an app's menu adds one" : "Nothing here"}</p>}
					<div className={grid ? "kde-ko-grid" : "kde-ko-list"}>
						{entries.map((en, i) => (
							<Item key={en.key} e={en} idx={i} grid={grid} on={i === sel} onHover={() => setSel(i)}
								onMenu={en.app || en.group ? (at) => setMenu({ e: en, at }) : undefined} />
						))}
					</div>
				</div>
			</div>
			<footer className="kde-ko-foot">
				<div className="kde-ko-tabs" role="tablist" style={{ width: sideW }}>
					<button type="button" role="tab" aria-selected={page === "apps"} className="kde-ko-tab" onClick={() => { setPage("apps"); setQuery(""); }}>
						<BIcon name="allApps" size={16} />Applications
					</button>
					<button type="button" role="tab" aria-selected={page === "places"} className="kde-ko-tab" onClick={() => { setPage("places"); setQuery(""); }}>
						<BIcon name="compass" size={16} />Places
					</button>
				</div>
				<div className="kde-ko-leave">
					{power.map((p) => (
						<button key={p.id} id={p.id} type="button" className="kde-tool kde-tool-text" disabled={p.off} onClick={() => { close(); p.run(); }}>
							<BIcon name={p.icon} size={16} />{p.label}
						</button>
					))}
				</div>
			</footer>
			{menu && <Menu id="kde-ko-menu" label={menu.e.title} items={menuItems(menu.e)} anchor={menu.at} point onClose={() => setMenu(null)} />}
		</div>
	);
}

function SideItem({ on, icon, label, onClick }: { on: boolean; icon: IconName; label: string; onClick: () => void }) {
	return (
		<button type="button" className="kde-ko-cat" aria-current={on || undefined} onClick={onClick}>
			<BIcon name={icon} size={22} /><span className="truncate">{label}</span>
		</button>
	);
}

function Item({ e, idx, grid, on, onHover, onMenu }: { e: Entry; idx: number; grid: boolean; on: boolean; onHover: () => void; onMenu?: (at: DOMRect) => void }) {
	const long = useLongPress(onMenu && ((at) => onMenu(new DOMRect(at.x, at.y, 0, 0))), { ms: 500 });
	return (
		<button type="button" role="option" aria-selected={on} data-idx={idx} className={grid ? "kde-ko-cell" : "kde-ko-row"} data-off={e.why ? "" : undefined}
			title={e.why ? `${e.title}: ${e.why}` : e.desc} {...long.handlers}
			onPointerMove={(ev) => { long.handlers.onPointerMove(ev); if (ev.pointerType === "mouse" && !on) onHover(); }}
			onMouseDown={(ev) => ev.preventDefault()} onClick={() => { if (!long.consumed()) e.run(); }}
			onContextMenu={onMenu && ((ev) => { ev.preventDefault(); long.context(); onMenu(new DOMRect(ev.clientX, ev.clientY, 0, 0)); })}>
			{e.icon}
			{grid ? <span className="kde-ko-name">{e.title}</span> : (
				<span className="kde-ko-text"><span className="truncate">{e.title}</span>{e.desc && <span className="kde-ko-desc truncate">{e.desc}</span>}</span>
			)}
		</button>
	);
}
