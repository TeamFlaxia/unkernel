// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// Plasma's default panel, in the Dock's place (#dock: the workspace ends
// above it; focus.ts and KeysHud.tsx know it by that id): a floating bar
// along the bottom (46 px thick, 8 px off the page's edges, the Plasma
// style's translucent background), which de-floats while a maximized window
// is shown (wm.ts dockHides(): full width, flush with the page's bottom and
// sides, opaque), as Plasma's adaptive panel does. Left to right, as
// Plasma's default layout:
// - the Application Launcher (Kickoff's button, #dock-launcher: Kickoff.tsx;
//   dimmed while the system does not run);
// - the icons-only Task Manager (Tasks below): the apps and groups kept in
//   it (pins.ts, "Keep in Dock" in the page's words) and then one task per
//   other window, as the page's Dock has them (components/Dock.tsx, whose
//   helpers it uses: the same clicks, menus, notes and ids); the boot
//   indicator after them until the boot is over (BootIndicator.tsx);
// - the System Tray (Tray.tsx), the Digital Clock (Clock.tsx) and Peek at
//   Desktop (ShowDesktop below).
// Popups that belong to an item mark it as Plasma does an expanded applet:
// a highlight line along the panel's top edge over it. Compact mode has the
// page's own Dock (index.tsx).
import { useEffect, useRef, useState, type MouseEvent as ReactMouseEvent, type ReactNode } from "react";
import { isPageApp, type Group } from "../../apps/types.ts";
import { appMeta, appWindow, WAYLAND, windowName } from "../../appwindows.ts";
import {
	activate, dockItems, dotOf, groupLive, installNote, keepItems, notes, openPinned, pinMenu, tabDot,
	tileRect as dockTileRect, whyNot, windowMenu, windowNote, type MenuBuild, type TileMenu,
} from "../../components/Dock.tsx";
import { DockStack, type StackClose } from "../../components/DockStack.tsx";
import { DesktopIcon } from "../../components/icons.tsx";
import { Menu, type MenuClose } from "../../components/Menu.tsx";
import { WallpaperCredit } from "../../components/Wallpaper.tsx";
import { BootSlot } from "../../components/BootIndicator.tsx";
import { useLongPress } from "../../hooks.ts";
import { useInstalls, type Install } from "../../installer.ts";
import { KW } from "../../kw.ts";
import { toggleLauncher } from "../../launcher.ts";
import { groupApps, usePins } from "../../pins.ts";
import { isRunning, ui$, useStore } from "../../store.ts";
import { useTermTabs, windowOf } from "../../termtabs.ts";
import { useWaylandFocused } from "../../wayland.ts";
import { toggleWayland } from "../../winmenu.tsx";
import { dockHides, useWm, wm, wm$ } from "../../wm.ts";
import { setTileRect } from "../../wmfx.ts";
import { Clock } from "./Clock.tsx";
import { AppIcon, BIcon, DefIcon } from "./icons.tsx";
import { usePanelTips } from "./tip.ts";
import { Tray } from "./Tray.tsx";

/** A press on the panel never moves the keyboard focus (the terminal keeps it), as the page's Dock. */
const keepFocus = (e: ReactMouseEvent<HTMLElement>) => e.preventDefault();

/** Where window id's task is drawn (wmfx.ts: a window minimizes into it): its icon, else the task manager's middle. */
function taskRect(id: string): DOMRect | null {
	const tasks = document.querySelector<HTMLElement>("#dock .kde-tasks");
	const t = tasks?.getBoundingClientRect();
	if (!tasks || !t?.height) return null;
	const w = wm.get(id);
	let el = tasks.querySelector<HTMLElement>(`[data-win="${CSS.escape(id)}"]`) ?? document.getElementById(w?.dockId ?? `dock-${id}`);
	if (el && !tasks.contains(el)) el = null;
	const icon = el?.querySelector(".kde-task-icon")?.getBoundingClientRect();
	if (icon?.width) return icon;
	return new DOMRect(t.left + t.width / 2 - 14, t.top + t.height / 2 - 14, 28, 28);
}

/** The task frame's state, as Plasma's tasks.svg prefixes (normal, focus, minimized, attention); a launcher has none. */
type TaskState = "launcher" | "normal" | "focus" | "minimized" | "attention";
const stateOf = (dot: "on" | "dim" | "busy" | "error" | undefined, focused: boolean): TaskState =>
	!dot ? "launcher" : dot === "error" ? "attention" : focused ? "focus" : dot === "dim" ? "minimized" : "normal";

/** The Dock's menu words in Plasma's (pins.ts: the Task Manager's launchers). */
const WORDS: Record<string, string> = { "Keep in Dock": "Pin to Task Manager", "Remove from Dock": "Unpin from Task Manager" };
function plasmaWords(m: TileMenu | null): TileMenu | null {
	return m && { ...m, items: m.items.map((it) => (it && WORDS[it.label] ? { ...it, label: WORDS[it.label]! } : it)) };
}

/** Opens a task's menu against it (the panel's state). */
type OpenMenu = (el: HTMLElement, build: MenuBuild) => void;

/** A task: its frame, its icon, a badge (a tab count), an install's bar; a right click, a long press, Shift-F10 open its menu. */
function Task({ id, win, title, note, state, busy, off, badge, install, expanded, menu, openMenu, onClick, children }: {
	id?: string; win?: string; title: string; note?: string; state: TaskState; busy?: boolean; off?: boolean; badge?: string;
	install?: Install; expanded?: boolean; menu?: MenuBuild; openMenu: OpenMenu; onClick: (e: ReactMouseEvent<HTMLButtonElement>) => void; children: ReactNode;
}) {
	const long = useLongPress(menu && ((at) => openMenu(at.el, menu)), { ms: 500 });
	const progress = install ? (install.state === "failed" ? 1 : install.progress ?? null) : undefined;
	return (
		<button id={id} type="button" className="kde-task" data-win={win} data-state={state} data-busy={busy || undefined} data-off={off || undefined}
			data-tip={title} data-tip-sub={note || undefined} aria-label={notes(title, note)} aria-pressed={state === "focus"}
			aria-haspopup={expanded === undefined ? undefined : "dialog"} aria-expanded={expanded} aria-disabled={off || undefined}
			onMouseDown={keepFocus} onClick={(e) => { if (!long.consumed()) onClick(e); }}
			onContextMenu={menu && ((e) => { e.preventDefault(); long.context(); openMenu(e.currentTarget, menu); })}
			onKeyDown={menu && ((e) => { if (e.key === "ContextMenu" || (e.key === "F10" && e.shiftKey)) { e.preventDefault(); openMenu(e.currentTarget, menu); } })}
			{...long.handlers}>
			<span className="kde-task-icon">{children}</span>
			{badge && <span aria-hidden="true" className="kde-badge">{badge}</span>}
			{progress !== undefined && (
				<span aria-hidden="true" className="kde-task-progress" data-failed={install?.state === "failed" || undefined}
					data-indeterminate={progress === null || undefined} style={{ width: progress === null ? undefined : `${Math.round(progress * 100)}%` }} />
			)}
		</button>
	);
}

/** The open group's stack (DockStack.tsx): its group and its task. */
interface Stack { group: Group; el: HTMLElement; kb: boolean }

/** The icons-only Task Manager. */
function Tasks({ openMenu }: { openMenu: OpenMenu }) {
	const wayland = useStore((s) => s.wayland);
	const wlFocused = useWaylandFocused();
	const running = useStore(isRunning);
	const launcher = useStore((s) => s.launcher);
	const windows = useWm((s) => s.windows);
	const focused = useWm((s) => s.focused);
	const termWindows = useTermTabs((s) => s.windows);
	const terms = useTermTabs((s) => s.terms);
	const pins = usePins();
	const installs = useInstalls();
	const [stack, setStack] = useState<Stack | null>(null);
	useEffect(() => {
		if (stack && (!running || launcher || !pins.some((p) => p.group?.id === stack.group.id) || !stack.el.isConnected)) setStack(null);
	}, [stack, running, launcher, pins]);
	const pinWins = pins.map((p) => (p.app ? appWindow(p.app) : undefined));
	const claimed = new Set(pinWins.flatMap((w) => (w ? [w.id] : [])));
	const appWins = windows.filter((w) => !claimed.has(w.id));
	const toggleStack = (g: Group, el: HTMLElement | null, kb: boolean) => {
		if (!isRunning(ui$().get())) { KW.ui?.toast(`${g.title}: opens once the system is running`); return; }
		setStack((s) => (s?.group.id === g.id || !el ? null : { group: g, el, kb }));
	};
	const closeStack = (how: StackClose) => {
		const el = stack?.el;
		setStack(null);
		if (how === "key" && el?.isConnected) el.focus({ preventScroll: true });
	};
	const wlCount = wayland.windows.length;
	return (
		<div className="kde-tasks" role="group" aria-label="Task Manager">
			{pins.map((p, i) => {
				if (p.group) {
					const g = p.group, inst = groupApps(g).map((a) => installs[a.id]).find(Boolean);
					return (
						<Task key={`pin-${p.key}`} id={`dock-group-${g.id}`} title={g.title} note={!running ? "opens once the system is running" : g.desc}
							state={groupLive(g, terms) ? "normal" : "launcher"} off={!running} install={inst} expanded={stack?.group.id === g.id}
							menu={() => ({ header: g.title, items: [{ label: "Open", run: () => toggleStack(g, document.getElementById(`dock-group-${g.id}`), true) }, null, ...dockItems({ group: g })] })}
							openMenu={openMenu} onClick={(e) => toggleStack(g, e.currentTarget, e.detail === 0)}>
							<DefIcon icon={g.icon} colors={g.colors} title={g.title} size={28} />
						</Task>
					);
				}
				const app = p.app, w = pinWins[i], meta = appMeta(app);
				const n = w || isPageApp(app) ? undefined : terms.find((x) => x.name === app.id)?.n;
				const tabWin = n !== undefined ? windowOf(n) : undefined;
				const tabs = w ? termWindows.find((t) => t.id === w.id)?.tabs.length ?? 0 : 0;
				const why = w || n !== undefined ? null : whyNot(app, running);
				const inst = installs[app.id];
				const title = !inst && w?.appId === WAYLAND ? windowName(w) : meta.title;
				const note = inst ? notes(installNote(inst), w?.minimized && "minimized")
					: w ? windowNote(w, tabs) : n !== undefined ? `running in terminal ${n}` : why ?? (app.desc || undefined);
				const dot = w ? dotOf(w) : n !== undefined ? tabDot(terms.find((x) => x.n === n)?.state, tabWin && windows.find((x) => x.id === tabWin.id)) : undefined;
				return (
					<Task key={`pin-${app.id}`} id={app.id === "settings" ? "dock-settings" : w ? w.dockId ?? `dock-${w.id}` : `dock-app-${app.id}`} win={w?.id}
						title={title} note={note} state={stateOf(dot, !!w && focused === w.id)} busy={dot === "busy"} off={!!why}
						badge={tabs > 1 ? String(tabs) : undefined} install={inst} menu={pinMenu(app, () => openPinned(app))} openMenu={openMenu} onClick={() => openPinned(app)}>
						<AppIcon meta={meta} size={28} />
					</Task>
				);
			})}
			{appWins.map((w) => {
				const tabs = termWindows.find((t) => t.id === w.id)?.tabs.length ?? 0;
				const name = windowName(w);
				const inst = w.appId === "installer" ? installs[w.meta.id] : undefined;
				const dot = dotOf(w);
				return (
					<Task key={w.id} id={w.dockId ?? `dock-${w.id}`} win={w.id} title={name}
						note={inst ? notes(installNote(inst), w.minimized && "minimized") : windowNote(w, tabs) || (w.title !== name ? w.title : undefined)}
						state={stateOf(dot, focused === w.id)} busy={dot === "busy"} badge={tabs > 1 ? String(tabs) : undefined} install={inst}
						menu={windowMenu(w.id, name, undefined, () => keepItems(w.id))} openMenu={openMenu} onClick={() => activate(w)}>
						<AppIcon meta={w.meta} size={28} />
					</Task>
				);
			})}
			{(wayland.attached || wlFocused) && (
				<Task id="dock-wayland" title="Wayland apps" note={wlCount ? `${wlCount} window${wlCount > 1 ? "s" : ""}` : "no windows"}
					state={wlFocused ? "focus" : wayland.attached ? "normal" : "launcher"} openMenu={openMenu} onClick={toggleWayland}>
					<span className="kde-appicon kde-appicon-bare" style={{ width: 28, height: 28 }}><DesktopIcon size={22} /></span>
				</Task>
			)}
			<BootSlot>{null}</BootSlot>
			{stack && (
				<DockStack key={stack.group.id} group={stack.group} tile={stack.el} top={stack.el.getBoundingClientRect().top - 8} kb={stack.kb}
					inside={(t) => !!stack.el.contains(t as Node)} onClose={closeStack} />
			)}
		</div>
	);
}

/** Kickoff's button: the start-here icon; highlighted while Kickoff is open. */
function KickoffButton() {
	const open = useStore((s) => s.launcher);
	const running = useStore(isRunning);
	return (
		<button id="dock-launcher" type="button" className="kde-applet kde-kickoff-btn" data-expanded={open || undefined} aria-expanded={open} aria-haspopup="dialog"
			aria-label="Application Launcher" data-tip="Application Launcher" data-tip-sub={running ? "Launcher to start applications" : "Opens once the system is running"}
			data-off={!running || undefined} onMouseDown={keepFocus} onClick={toggleLauncher}>
			<BIcon name="startHere" size={24} />
		</button>
	);
}

/**
 * Peek at Desktop: a click minimizes every shown window, a second one brings
 * them back in their order (shown, not minimized, the top one focused); a
 * window shown meanwhile ends it.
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
		const s = wm$.get();
		const ids = s.order.filter((id) => { const w = wm.get(id); return !!w && !w.minimized; });
		if (!ids.length) return;
		for (const id of ids) wm.minimize(id);
		peeked = ids;
		setOn(true);
	};
	return (
		<button id="kde-show-desktop" type="button" className="kde-applet kde-showdesktop" aria-pressed={on} data-expanded={on || undefined}
			aria-label="Peek at Desktop" data-tip={on ? "Stop Peeking at Desktop" : "Peek at Desktop"} data-tip-sub="Temporarily reveals the desktop by minimizing all windows"
			onMouseDown={keepFocus} onClick={toggle}>
			<BIcon name="userDesktop" size={22} />
		</button>
	);
}

export function Panel() {
	const max = useWm(dockHides);
	const root = useRef<HTMLElement>(null);
	const [menu, setMenu] = useState<{ el: HTMLElement; rect: DOMRect; build: MenuBuild } | null>(null);
	const openMenu: OpenMenu = (el, build) => setMenu((m) => (m?.el === el ? m : { el, rect: el.getBoundingClientRect(), build }));
	const spec = plasmaWords(menu?.build() ?? null);
	useEffect(() => { if (menu && !spec) setMenu(null); }, [menu, spec]);
	const closeMenu = (how: MenuClose) => {
		const el = menu?.el;
		setMenu(null);
		if (how === "key" && el?.isConnected) el.focus({ preventScroll: true });
	};
	// Minimizing windows fly into this panel's tasks; the page's Dock gets them back when it goes.
	useEffect(() => {
		setTileRect(taskRect);
		return () => setTileRect(dockTileRect);
	}, []);
	usePanelTips(root);
	return (
		<footer id="dock" ref={root} aria-label="Panel" className="kde-panel-strip" data-floating={!max || undefined}>
			<WallpaperCredit />
			<nav className="kde-panel" aria-label="Panel">
				<KickoffButton />
				<Tasks openMenu={openMenu} />
				<Tray />
				<Clock />
				<ShowDesktop />
			</nav>
			{menu && spec && <Menu id="dock-tile-menu" label={spec.header} header={spec.header} items={spec.items} anchor={menu.rect} onClose={closeMenu} />}
		</footer>
	);
}
