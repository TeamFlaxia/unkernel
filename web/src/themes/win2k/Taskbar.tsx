// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The taskbar, in the Dock's place (#dock: the workspace ends above it, so a
// maximized window ends above it too; it never hides; focus.ts and
// KeysHud.tsx know it by that id): a raised grey bar along the bottom,
// 28 px, left to right:
// - the Start button (#dock-launcher): the page's mark and "Start", pressed
//   in while the Start menu is open (StartMenu.tsx; the launcher's state,
//   launcher.ts), dimmed while the system does not run;
// - Quick Launch, after a grip: Show Desktop (minimizes every shown window;
//   again: brings them back), then the apps and groups kept (pins.ts, "Keep
//   in Dock" in the page's words: here Quick Launch), 16 px icons on flat
//   buttons that rise under the pointer. An app's runs it as the Dock's tile
//   does (components/Dock.tsx openPinned()); a group's opens a menu of its
//   apps above it;
// - the task buttons, after a grip: one per window (wm.ts), in the order
//   they opened, its icon and name (appwindows.ts windowName()), as wide
//   as 160 px and narrower as they fill the bar (the names elide); the
//   focused window's pressed in with a dithered face and a bold name, a
//   window that ended or failed in the highlight colour (a flashing task),
//   an install's progress in blocks along its bottom; a click shows the
//   window, or minimizes it when it has the focus (Dock.tsx activate());
//   while wland's relay is connected, a button for the Wayland apps;
// - the notification area and the clock (Tray.tsx).
// A right click, Shift-F10 or the ContextMenu key on a button opens its menu
// (the Dock's: Dock.tsx windowMenu(), pinMenu(), dockItems(); "Dock" read
// as Quick Launch). Tooltips as the classic ones (tip.ts). Minimizing windows
// fly into their task button (wmfx.ts setTileRect(); the Dock's provider is
// put back on unmount). While the prefix is armed, the buttons with a
// command show its key. Compact mode has the page's own Dock (index.tsx).
import { useEffect, useRef, useState, type KeyboardEvent as RKeyboardEvent, type MouseEvent as ReactMouseEvent, type ReactNode } from "react";
import { isPageApp, type Group } from "../../apps/types.ts";
import { appMeta, appWindow, windowName } from "../../appwindows.ts";
import {
	activate, dockItems, dotOf, installNote, keepItems, notes, openPinned, pinMenu, tileRect as dockTileRect, whyNot, windowMenu, windowNote,
	type MenuBuild, type TileMenu,
} from "../../components/Dock.tsx";
import { DesktopIcon } from "../../components/icons.tsx";
import { KeyHint } from "../../components/KeyHint.tsx";
import { Menu, type MenuClose, type MenuEntry } from "../../components/Menu.tsx";
import { WallpaperCredit } from "../../components/Wallpaper.tsx";
import { useInstalls, type Install } from "../../installer.ts";
import { keyFor, type CommandId } from "../../keys.ts";
import { KW } from "../../kw.ts";
import { launch, toggleLauncher, unavailable } from "../../launcher.ts";
import { groupApps, usePins } from "../../pins.ts";
import { isRunning, isStopped, ui$, useStore } from "../../store.ts";
import { useTermTabs } from "../../termtabs.ts";
import { useWaylandFocused } from "../../wayland.ts";
import { toggleWayland } from "../../winmenu.tsx";
import { useWm, wm, wm$, type WmWindow } from "../../wm.ts";
import { setTileRect } from "../../wmfx.ts";
import { AppIcon, DefIcon, Glyph } from "./icons.tsx";
import { useTips } from "./tip.ts";
import { Tray } from "./Tray.tsx";

/** A press on the taskbar never moves the keyboard focus (the terminal keeps it), as the page's Dock. */
const keepFocus = (e: ReactMouseEvent<HTMLElement>) => e.preventDefault();

/** Where window id's task is drawn (wmfx.ts: a window minimizes into it): its button, else the task band's middle. */
function taskRect(id: string): DOMRect | null {
	const band = document.querySelector<HTMLElement>("#dock .w2k-tasks");
	const b = band?.getBoundingClientRect();
	if (!band || !b?.height) return null;
	const w = wm.get(id);
	let el = band.querySelector<HTMLElement>(`[data-win="${CSS.escape(id)}"]`) ?? document.getElementById(w?.dockId ?? `dock-${id}`);
	if (el && !band.contains(el)) el = null;
	const r = el?.getBoundingClientRect();
	if (r?.width) return r;
	return new DOMRect(b.left + 4, b.top, Math.min(160, b.width), b.height);
}

/** The Dock's menu words in Quick Launch's. */
const WORDS: Record<string, string> = { "Keep in Dock": "Add to Quick Launch", "Remove from Dock": "Remove from Quick Launch" };
function words(m: TileMenu | null): TileMenu | null {
	return m && { ...m, items: m.items.map((it) => (it && WORDS[it.label] ? { ...it, label: WORDS[it.label]! } : it)) };
}

/** Opens a button's menu against it (the taskbar's state). */
type OpenMenu = (el: HTMLElement, build: MenuBuild) => void;

/** The menu triggers of a button: a right click, Shift-F10, the ContextMenu key. */
function menuProps(menu: MenuBuild | undefined, open: OpenMenu) {
	if (!menu) return {};
	return {
		onContextMenu: (e: ReactMouseEvent<HTMLButtonElement>) => { e.preventDefault(); open(e.currentTarget, menu); },
		onKeyDown: (e: RKeyboardEvent<HTMLButtonElement>) => {
			if (e.key === "ContextMenu" || (e.key === "F10" && e.shiftKey)) { e.preventDefault(); open(e.currentTarget, menu); }
		},
	};
}

function StartButton() {
	const open = useStore((s) => s.launcher);
	const running = useStore(isRunning);
	const hint = keyFor("launcher");
	return (
		<button id="dock-launcher" type="button" className="w2k-start" aria-expanded={open} aria-haspopup="menu" aria-pressed={open}
			aria-label="Start" data-tip={running ? "Click here to begin." : "Start: opens once the system is running"} data-off={!running || undefined}
			onMouseDown={keepFocus} onClick={toggleLauncher}>
			<Glyph name="mark" size={16} />
			<b>Start</b>
			{hint && <KeyHint k={hint} small />}
		</button>
	);
}

const Grip = () => <span aria-hidden="true" className="w2k-grip" />;

/**
 * Show Desktop: a click minimizes every shown window, a second one brings
 * them back in their order (the top one focused); a window shown meanwhile
 * ends it.
 */
let peeked: string[] | null = null;
function ShowDesktop() {
	const shown = useWm((s) => s.windows.some((w) => !w.minimized));
	const [on, setOn] = useState(false);
	useEffect(() => { if (on && shown) { peeked = null; setOn(false); } }, [on, shown]);
	const toggle = () => {
		if (peeked) {
			const ids = peeked;
			peeked = null;
			setOn(false);
			for (const id of ids) if (wm.get(id)) wm.focus(id);
			return;
		}
		const ids = wm$.get().order.filter((id) => { const w = wm.get(id); return !!w && !w.minimized; });
		if (!ids.length) return;
		for (const id of ids) wm.minimize(id);
		peeked = ids;
		setOn(true);
	};
	return (
		<button id="w2k-show-desktop" type="button" className="w2k-ql" aria-pressed={on} aria-label="Show Desktop" data-tip="Show Desktop"
			onMouseDown={keepFocus} onClick={toggle}>
			<Glyph name="desktop" size={16} />
		</button>
	);
}

/** A group's menu of its apps (as the launcher's folder): each runs as from the launcher, one that cannot run now is dimmed. */
function groupMenu(g: Group): MenuBuild {
	return () => {
		const stopped = isStopped(ui$().get());
		const items: MenuEntry[] = groupApps(g).map((a) => {
			const why = !isPageApp(a) && stopped ? "the system is not running" : unavailable(a);
			return {
				label: a.title, icon: <DefIcon icon={a.icon} colors={a.colors} title={a.title} size={16} />, disabled: !!why,
				run: () => void launch(a),
			};
		});
		return { header: g.title, items };
	};
}

function QuickLaunch({ openMenu }: { openMenu: OpenMenu }) {
	const pins = usePins();
	const running = useStore(isRunning);
	const installs = useInstalls();
	return (
		<div className="w2k-quick" role="group" aria-label="Quick Launch">
			<ShowDesktop />
			{pins.map((p) => {
				if (p.group) {
					const g = p.group, menu = groupMenu(g);
					return (
						<button key={`g-${g.id}`} id={`ql-group-${g.id}`} type="button" className="w2k-ql" aria-label={g.title} aria-haspopup="menu"
							data-tip={g.title} data-tip-sub={!running ? "opens once the system is running" : g.desc} data-off={!running || undefined}
							onMouseDown={keepFocus} {...menuProps(() => words({ header: g.title, items: [{ label: "Open", run: () => openMenu(document.getElementById(`ql-group-${g.id}`)!, menu) }, null, ...dockItems({ group: g })] }), openMenu)}
							onClick={(e) => {
								if (!running) { KW.ui?.toast(`${g.title}: opens once the system is running`); return; }
								openMenu(e.currentTarget, menu);
							}}>
							<DefIcon icon={g.icon} colors={g.colors} title={g.title} size={16} />
						</button>
					);
				}
				const app = p.app, w = appWindow(app), meta = appMeta(app), why = w ? null : whyNot(app, running), inst = installs[app.id];
				const hint = meta.cmd && keyFor(meta.cmd);
				return (
					<button key={`a-${app.id}`} id={`ql-${app.id}`} type="button" className="w2k-ql" aria-label={meta.title}
						data-tip={meta.title} data-tip-sub={inst ? installNote(inst) : why ?? (app.desc || undefined)} data-off={why ? "" : undefined}
						onMouseDown={keepFocus} {...menuProps(() => words(pinMenu(app, () => openPinned(app))()), openMenu)} onClick={() => openPinned(app)}>
						<AppIcon meta={meta} size={16} />
						{hint && <KeyHint k={hint} small />}
					</button>
				);
			})}
		</div>
	);
}

/** A task button: its icon and name; pressed in while its window has the focus. */
function Task({ id, win, title, note, cmd, on, flash, busy, install, menu, openMenu, onClick, children }: {
	id?: string; win?: string; title: string; note?: string; cmd?: CommandId; on: boolean; flash?: boolean; busy?: boolean; install?: Install;
	menu?: MenuBuild; openMenu: OpenMenu; onClick: () => void; children: ReactNode;
}) {
	const hint = cmd && keyFor(cmd);
	const progress = install ? (install.state === "failed" ? 1 : install.progress ?? null) : undefined;
	return (
		<button id={id} type="button" className="w2k-task" data-win={win} aria-pressed={on} data-flash={flash || undefined} data-busy={busy || undefined}
			aria-label={notes(title, note)} data-tip={title} data-tip-sub={note || undefined} onMouseDown={keepFocus} {...menuProps(menu, openMenu)} onClick={onClick}>
			<span className="w2k-task-icon">{children}</span>
			<span className="w2k-task-name">{title}</span>
			{progress !== undefined && (
				<span aria-hidden="true" className="w2k-task-progress" data-failed={install?.state === "failed" || undefined}
					data-indeterminate={progress === null || undefined} style={{ width: progress === null ? undefined : `${Math.round(progress * 100)}%` }} />
			)}
			{hint && <KeyHint k={hint} small />}
		</button>
	);
}

function Tasks({ openMenu }: { openMenu: OpenMenu }) {
	const wayland = useStore((s) => s.wayland);
	const wlFocused = useWaylandFocused();
	const windows = useWm((s) => s.windows);
	const focused = useWm((s) => s.focused);
	const termWindows = useTermTabs((s) => s.windows);
	const installs = useInstalls();
	const wlCount = wayland.windows.length;
	return (
		<div className="w2k-tasks" role="group" aria-label="Running windows">
			{windows.map((w: WmWindow) => {
				const tabs = termWindows.find((t) => t.id === w.id)?.tabs.length ?? 0;
				const name = windowName(w);
				const inst = w.appId === "installer" ? installs[w.meta.id] : undefined;
				const dot = dotOf(w);
				const on = focused === w.id && !w.minimized;
				return (
					<Task key={w.id} id={w.dockId ?? `dock-${w.id}`} win={w.id} title={name} cmd={w.meta.cmd} on={on} flash={dot === "error"} busy={dot === "busy"}
						note={inst ? notes(installNote(inst), w.minimized && "minimized") : windowNote(w, tabs) || (w.title !== name ? w.title : undefined)}
						install={inst} menu={() => words(windowMenu(w.id, name, undefined, () => keepItems(w.id))())} openMenu={openMenu} onClick={() => activate(w)}>
						<AppIcon meta={w.meta} size={16} />
					</Task>
				);
			})}
			{(wayland.attached || wlFocused) && (
				<Task id="dock-wayland" title="Wayland apps" note={wlCount ? `${wlCount} window${wlCount > 1 ? "s" : ""}` : "no windows"} cmd="wayland"
					on={wlFocused} openMenu={openMenu} onClick={toggleWayland}>
					<span className="w2k-appicon w2k-appicon-bare" style={{ width: 16, height: 16 }}><DesktopIcon size={14} /></span>
				</Task>
			)}
		</div>
	);
}

export function Taskbar() {
	const root = useRef<HTMLElement>(null);
	const [menu, setMenu] = useState<{ el: HTMLElement; rect: DOMRect; build: MenuBuild } | null>(null);
	/** The button whose press just closed its menu: the click that follows does not open it again. */
	const shut = useRef<{ el: HTMLElement | null; t: number }>({ el: null, t: 0 });
	const openMenu: OpenMenu = (el, build) => {
		if (shut.current.el === el && performance.now() - shut.current.t < 500) { shut.current.el = null; return; }
		setMenu({ el, rect: el.getBoundingClientRect(), build });
	};
	const spec = menu?.build() ?? null;
	useEffect(() => { if (menu && !spec) setMenu(null); }, [menu, spec]);
	const closeMenu = (how: MenuClose) => {
		const el = menu?.el;
		setMenu(null);
		if (how === "away") shut.current = { el: el ?? null, t: performance.now() };
		if (how === "key" && el?.isConnected) el.focus({ preventScroll: true });
	};
	// Minimizing windows fly into their task button; the page's Dock gets them back when it goes.
	useEffect(() => {
		setTileRect(taskRect);
		return () => setTileRect(dockTileRect);
	}, []);
	useTips(root);
	return (
		<footer id="dock" ref={root} aria-label="Taskbar" className="w2k-taskbar">
			<WallpaperCredit />
			<nav className="w2k-bar" aria-label="Taskbar">
				<StartButton />
				<Grip />
				<QuickLaunch openMenu={openMenu} />
				<Grip />
				<Tasks openMenu={openMenu} />
				<Tray />
			</nav>
			{menu && spec && <Menu id="dock-tile-menu" label={spec.header} header={spec.header} items={spec.items} anchor={menu.rect} onClose={closeMenu} />}
		</footer>
	);
}
