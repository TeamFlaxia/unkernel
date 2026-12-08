// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The Start menu, in the launcher's place (#launcher while ui$().launcher is
// set: the Start button, the page's shortcuts, Ctrl-Shift-O and the rest,
// launcher.ts): a classic cascading menu above the taskbar at its left, the
// banner along its left edge (the page's name, bottom to top). Top to bottom:
// - About unkernel;
// - Programs ▸: a folder ▸ per launcher group (apps/index.ts GROUPS, the
//   inline group's apps after the folders), each listing its apps; an app
//   runs as from the page's launcher (launcher.ts launch()); one the page
//   cannot run now is greyed, why in its tooltip and, when picked, a toast;
//   an install shows its progress after the name;
// - Settings ▸: Settings, System, then some of their sections (Network,
//   Display and sound, Storage, Desktop: the wallpaper and the theme), the
//   keyboard shortcuts, the kernel log, Full Screen;
// - Search ▸: a field and the apps it matches (the title, the id, the
//   description, the group's title, as the launcher's search); typing
//   anywhere in the menu goes there;
// - Help: the Docs;
// - Run…: a command run in a new Terminal window (RunDialog below), after
//   which the window keeps a login shell;
// - Suspend (Resume while suspended), Reboot… (asks first; "Reboot to
//   apply…" while the options differ from this boot's), and in safe mode
//   with a distro, Leave Safe Mode… (asks first).
// The mouse: an item with a submenu opens it after resting DELAY ms on it
// (a click at once), another item closes it. The keys: Up and Down move in
// the deepest open menu, Right or Enter opens a submenu, Left or Esc closes
// it (Esc at the top closes the Start menu), Enter runs an item. A right
// click on an app opens its menu (Open, Add to or Remove from Quick Launch:
// pins.ts); on a folder (Add to or Remove from Quick Launch). A press
// outside closes it, as does the Start button.
import { useEffect, useLayoutEffect, useReducer, useRef, useState, type KeyboardEvent as RKeyboardEvent, type ReactNode } from "react";
import { groups } from "../../apps/index.ts";
import { useInstalledGroups } from "../../installed.ts";
import { isPageApp, type App, type Group } from "../../apps/types.ts";
import { openAbout } from "../../components/About.tsx";
import { installNote } from "../../components/Dock.tsx";
import { Dialog } from "../../components/Dialog.tsx";
import { Menu, type MenuEntry } from "../../components/Menu.tsx";
import { offerFullscreen, toggleFullscreen } from "../../display.ts";
import { openDocs } from "../../docs.ts";
import { useOutsidePress } from "../../hooks.ts";
import { useInstalls } from "../../installer.ts";
import { KW } from "../../kw.ts";
import { launch, setLauncher, unavailable } from "../../launcher.ts";
import { canPin, canPinGroup, isPinned, pin, unpin, type PinTarget } from "../../pins.ts";
import { isRunning, isStopped, useStore } from "../../store.ts";
import { openSection, openSettings, SETTINGS, SYSTEM } from "../../sysapps.ts";
import { AppIcon, DefIcon, Glyph, type GlyphName } from "./icons.tsx";
import { useTips } from "./tip.ts";

/** How long the mouse rests on an item before its submenu opens, or another one closes (ms). */
const DELAY = 300;

/** An entry of a menu: an item (a submenu's, a command's), or a separator. */
interface Entry {
	key: string;
	label?: string;
	icon?: ReactNode;
	/** Its submenu's entries; "search": the Search panel. */
	sub?: (() => Entry[]) | "search";
	run?: () => void;
	/** Greyed: why it cannot run now (its tooltip, a toast when picked). */
	why?: string | null;
	disabled?: boolean;
	tip?: string;
	/** After the name, greyed (an install's progress). */
	note?: string;
	/** What it pins (its menu). */
	pins?: PinTarget;
	sep?: boolean;
}

const sep = (key: string): Entry => ({ key, sep: true });
const close = () => setLauncher(false);
const selectable = (e: Entry | undefined): e is Entry => !!e && !e.sep && !e.disabled;
/** Our panels carry role="menu" too: other menus are the ones Esc and the tips wait for. */
const OTHER_MENU = '[role="menu"]:not(.w2k-sm-panel)';

const big = (name: GlyphName) => <Glyph name={name} size={32} />;

export function StartMenu() {
	const open = useStore((s) => s.launcher);
	const [run, setRun] = useState(false);
	return (
		<>
			{open && <Panels onRun={() => setRun(true)} />}
			<RunDialog open={run} onClose={() => setRun(false)} />
		</>
	);
}

/** The Start menu's bottom left corner: on the taskbar's top edge, at its left. */
function usePlace(): { left: number; bottom: number } {
	const [, relayout] = useReducer((n: number) => n + 1, 0);
	useEffect(() => { addEventListener("resize", relayout); return () => removeEventListener("resize", relayout); }, []);
	const bar = document.querySelector("#dock .w2k-bar")?.getBoundingClientRect();
	return { left: bar?.width ? Math.round(bar.left) : 0, bottom: Math.round(innerHeight - (bar?.height ? bar.top : innerHeight - 28)) };
}

function Panels({ onRun }: { onRun: () => void }) {
	const stopped = useStore(isStopped);
	const running = useStore(isRunning);
	const suspended = useStore((s) => s.suspended);
	useStore((s) => s.options); // "Reboot to apply" follows the options
	const installs = useInstalls();
	/** The keys of the open submenus' items, level by level. */
	const [path, setPath] = useState<string[]>([]);
	/** The selected item's key at each level. */
	const [sel, setSel] = useState<(string | null)[]>([null]);
	/** The level the keys work in. */
	const [lvl, setLvl] = useState(0);
	const [query, setQuery] = useState("");
	const [ctx, setCtx] = useState<{ e: Entry; level: number; at: DOMRect } | null>(null);
	const root = useRef<HTMLDivElement>(null);
	const input = useRef<HTMLInputElement>(null);
	const panels = useRef<(HTMLDivElement | null)[]>([]);
	const timer = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);
	const place = usePlace();
	useTips(root);

	const appEntry = (a: App): Entry => {
		const why = !isPageApp(a) && stopped ? "the system is not running" : unavailable(a);
		const inst = installs[a.id];
		return {
			key: `a-${a.id}`, label: a.title, tip: why ? `${a.title}: ${why}` : a.desc, why, pins: { app: a },
			icon: <DefIcon icon={a.icon} colors={a.colors} title={a.title} size={16} />, note: inst ? installNote(inst) : undefined,
			run: () => void launch(a),
		};
	};
	useInstalledGroups(); // the guest's list arrives after boot
	const gs = groups().filter((g) => g.apps.some((a) => !a.hidden));
	const all = gs.flatMap((g) => g.apps.filter((a) => !a.hidden));
	const folder = (g: Group): Entry => ({
		key: `g-${g.id}`, label: g.title, tip: g.desc, icon: <Glyph name="folder" size={16} />, pins: { group: g },
		sub: () => g.apps.filter((a) => !a.hidden).map(appEntry),
	});
	const programs = (): Entry[] => {
		const folders = gs.filter((g) => !g.inline).map(folder);
		const inline = gs.filter((g) => g.inline).flatMap((g) => g.apps.filter((a) => !a.hidden).map(appEntry));
		return [...folders, ...(inline.length ? [sep("p-sep"), ...inline] : [])];
	};
	const place16 = (key: string, label: string, icon: ReactNode, go: () => void, tip?: string): Entry => ({ key, label, icon, tip, run: go });
	const settings = (): Entry[] => [
		place16("s-settings", "Settings", <AppIcon meta={SETTINGS} size={16} />, openSettings, "The page's settings: boot options, storage, network, devices, the desktop"),
		place16("s-system", "System", <AppIcon meta={SYSTEM} size={16} />, () => openSection("status"), "The machine: its state, resources, processes and the boot"),
		sep("s-sep1"),
		place16("s-network", "Network", <Glyph name="computer16" size={16} />, () => openSection("network")),
		place16("s-display", "Display and Sound", <Glyph name="computer16" size={16} />, () => openSection("display")),
		place16("s-storage", "Storage", <Glyph name="computer16" size={16} />, () => openSection("storage")),
		place16("s-desktop", "Desktop", <Glyph name="desktop" size={16} />, () => openSection("desktop"), "The wallpaper and the desktop's theme"),
		sep("s-sep2"),
		place16("s-keys", "Keyboard Shortcuts", <Glyph name="computer16" size={16} />, () => openSection("keys")),
		place16("s-log", "Kernel Log", <Glyph name="computer16" size={16} />, () => openSection("log")),
		...(offerFullscreen() ? [place16("s-fs", "Full Screen", <Glyph name="desktop" size={16} />, () => void toggleFullscreen().then((m) => { if (m) KW.ui?.toast(m); }))] : []),
	];
	const q = query.trim().toLowerCase();
	const results = (): Entry[] => {
		if (!q) return [];
		const title = new Map(gs.map((g) => [g.id, g.title]));
		return all.filter((a) => `${a.title} ${a.id} ${a.desc} ${title.get(a.group) ?? ""}`.toLowerCase().includes(q)).map(appEntry);
	};
	const ui = KW.ui;
	const cfg = KW.config;
	const main: Entry[] = [
		{ key: "about", label: "About unkernel", icon: <Glyph name="mark" size={32} />, run: openAbout, tip: "Linux on WebAssembly" },
		sep("m-sep0"),
		{ key: "programs", label: "Programs", icon: big("programs"), sub: programs },
		{ key: "settings", label: "Settings", icon: big("settings"), sub: settings },
		{ key: "search", label: "Search", icon: big("search"), sub: "search" },
		{ key: "help", label: "Help", icon: big("help"), run: openDocs, tip: "The unkernel documentation" },
		{ key: "run", label: "Run…", icon: big("run"), run: onRun, tip: "Runs a command in a new Terminal window" },
		sep("m-sep1"),
		suspended ? { key: "resume", label: "Resume", icon: big("resume"), run: () => ui?.resume() }
			: { key: "suspend", label: "Suspend", icon: big("suspend"), disabled: !running || !KW.suspend, run: () => ui?.suspend() },
		{ key: "reboot", label: ui?.optionsChanged() ? "Reboot to Apply…" : "Reboot…", icon: big("reboot"), run: () => void ui?.confirmReboot() },
		...(cfg.root === "initramfs" && cfg.distro ? [{ key: "safe", label: "Leave Safe Mode…", icon: big("layers"), run: () => void ui?.safeModeToggle() }] : []),
	];

	/** The entries of each open level: the top, then each open submenu's. */
	const levels: Entry[][] = [main];
	for (let i = 0; i < path.length; i++) {
		const owner = levels[i]!.find((e) => e.key === path[i]);
		if (!owner?.sub) break;
		levels.push(owner.sub === "search" ? results() : owner.sub());
	}
	const searchAt = path.indexOf("search") + 1; // the Search panel's level, 0: not open

	const openSub = (level: number, key: string, kb: boolean) => {
		setPath((p) => [...p.slice(0, level), key]);
		const e = levels[level]?.find((x) => x.key === key);
		const first = e?.sub && e.sub !== "search" ? e.sub().find(selectable)?.key ?? null : null;
		setSel((s) => [...s.slice(0, level + 1), kb ? first : null]);
		if (kb) setLvl(level + 1);
		if (key === "search") { setLvl(level + 1); requestAnimationFrame(() => input.current?.focus({ preventScroll: true })); }
	};
	const closeTo = (level: number) => {
		setPath((p) => p.slice(0, level));
		setSel((s) => s.slice(0, level + 1));
		setLvl(level);
		if (searchAt > level) root.current?.focus({ preventScroll: true });
	};
	const pick = (level: number, e: Entry, kb: boolean) => {
		clearTimeout(timer.current);
		if (e.sep) return;
		if (e.why) { KW.ui?.toast(`${e.label}: ${e.why}`); return; }
		if (e.disabled) return;
		if (e.sub) { if (path[level] !== e.key) openSub(level, e.key, kb); else if (kb) setLvl(level + 1); return; }
		close();
		e.run?.();
	};
	const hover = (level: number, e: Entry) => {
		setSel((s) => { const n = s.slice(0, level + 1); n[level] = e.key; return n; });
		setLvl(level);
		clearTimeout(timer.current);
		if (path[level] === e.key) return;
		timer.current = setTimeout(() => {
			if (e.sub) openSub(level, e.key, false);
			else if (path.length > level) closeTo(level);
		}, DELAY);
	};
	useEffect(() => () => clearTimeout(timer.current), []);

	// Opened: the menu takes the keys (not on touch devices, where the field would raise the keyboard).
	useEffect(() => { if (!KW.config.coarse) root.current?.focus({ preventScroll: true }); }, []);
	// Esc anywhere (the focus may be in a terminal after a click elsewhere): the deepest submenu, then the menu.
	const escape = useRef(() => {});
	escape.current = () => { if (path.length) closeTo(path.length - 1); else close(); };
	useEffect(() => {
		const key = (e: KeyboardEvent) => {
			if (e.key !== "Escape" || document.querySelector(OTHER_MENU) || document.querySelector("dialog[open]")) return;
			if (root.current?.contains(e.target as Node) && e.target === input.current && input.current?.value) return; // the field clears itself first
			e.preventDefault();
			e.stopImmediatePropagation();
			escape.current();
		};
		addEventListener("keydown", key, true);
		return () => removeEventListener("keydown", key, true);
	}, []);
	useOutsidePress((t) => !!root.current?.contains(t as Node) || !!(t as Element | null)?.closest?.('#dock-launcher, [role="menu"]'), close);

	// The submenus beside the item that opened them: right of their parent (left where there is no room), their first item level with it, inside the page.
	useLayoutEffect(() => {
		for (let i = 1; i < levels.length; i++) {
			const el = panels.current[i], parent = panels.current[i - 1];
			const item = parent?.querySelector<HTMLElement>(`[data-key="${CSS.escape(path[i - 1]!)}"]`);
			if (!el || !parent || !item) continue;
			const p = parent.getBoundingClientRect(), it = item.getBoundingClientRect(), w = el.offsetWidth, h = el.offsetHeight;
			let left = p.right - 3;
			if (left + w > innerWidth) left = Math.max(0, p.left - w + 3);
			const top = Math.max(0, Math.min(it.top - 3, innerHeight - h));
			el.style.left = `${Math.round(left)}px`;
			el.style.top = `${Math.round(top)}px`;
		}
	});

	const move = (d: number) => {
		const list = levels[lvl] ?? [];
		const idx = list.findIndex((e) => e.key === sel[lvl]);
		const n = list.length;
		for (let k = 1; k <= n; k++) {
			const e = list[(((idx < 0 ? (d > 0 ? -1 : 0) : idx) + d * k) % n + n) % n];
			if (e && !e.sep) { setSel((s) => { const c = [...s]; c[lvl] = e.key; return c; }); return; }
		}
	};
	const onKey = (e: RKeyboardEvent<HTMLDivElement>) => {
		if (e.ctrlKey || e.metaKey || e.altKey) return;
		const inField = e.target === input.current;
		const cur = levels[lvl]?.find((x) => x.key === sel[lvl]);
		switch (e.key) {
			case "ArrowDown": e.preventDefault(); move(1); return;
			case "ArrowUp": e.preventDefault(); move(-1); return;
			case "ArrowRight":
				if (inField) return;
				e.preventDefault();
				if (cur?.sub) pick(lvl, cur, true);
				return;
			case "ArrowLeft":
				if (inField && input.current?.value) return;
				e.preventDefault();
				if (lvl > 0) closeTo(lvl - 1);
				return;
			case "Enter": {
				e.preventDefault();
				const target = cur ?? (inField ? levels[lvl]?.find(selectable) : undefined);
				if (target) pick(lvl, target, true);
				return;
			}
			default:
				// Typing goes to the search.
				if (e.key.length === 1 && !inField) {
					e.preventDefault();
					setQuery((v) => (searchAt ? v : "") + e.key);
					if (!searchAt) openSub(0, "search", true);
					else { setLvl(searchAt); input.current?.focus({ preventScroll: true }); }
				}
		}
	};
	// A new query selects its first result.
	useEffect(() => {
		if (!searchAt) return;
		const first = results().find((x) => !x.sep)?.key ?? null;
		setSel((s) => { const c = [...s]; c[searchAt] = first; return c; });
	}, [q, searchAt]);

	const ctxItems = (en: Entry, level: number): MenuEntry[] => {
		const t = en.pins!;
		const can = t.app ? canPin(t.app) : canPinGroup(t.group);
		const items: MenuEntry[] = [{ label: "Open", disabled: !!en.why, run: () => pick(level, en, true) }];
		if (can) items.push(null, isPinned(t) ? { label: "Remove from Quick Launch", run: () => unpin(t) } : { label: "Add to Quick Launch", run: () => pin(t) });
		return items;
	};

	const panel = (level: number, list: Entry[]) => {
		const isSearch = level > 0 && path[level - 1] === "search";
		return (
			<div key={level} ref={(el) => { panels.current[level] = el; }} role="menu" aria-label={level ? levels[level - 1]!.find((e) => e.key === path[level - 1])?.label : "Start"}
				className={`w2k-sm-panel ${level ? "w2k-sm-sub" : "w2k-sm-main"}`} style={level ? undefined : { left: place.left, bottom: place.bottom }}>
				{!level && <div aria-hidden="true" className="w2k-banner"><span><b>unkernel</b> Linux on WebAssembly</span></div>}
				<div className="w2k-sm-items">
					{isSearch && (
						<label className="w2k-sm-search">
							<span>Apps named:</span>
							<input ref={input} type="search" className="w2k-field" value={query} spellCheck={false} autoComplete="off" aria-label="Search apps"
								onChange={(ev) => setQuery(ev.target.value)} onFocus={() => setLvl(level)}
								onKeyDown={(ev) => { if (ev.key === "Escape" && query) { ev.preventDefault(); ev.stopPropagation(); setQuery(""); } }} />
						</label>
					)}
					{isSearch && !list.length && <div role="menuitem" aria-disabled="true" className="w2k-sm-item w2k-sm-empty">{q ? "(No matches)" : "(Type an app's name)"}</div>}
					{!isSearch && !list.length && <div role="menuitem" aria-disabled="true" className="w2k-sm-item w2k-sm-empty">(Empty)</div>}
					{list.map((e) => e.sep ? <div key={e.key} role="separator" className="w2k-sep" /> : (
						<button key={e.key} type="button" role="menuitem" tabIndex={-1} data-key={e.key} className={`w2k-sm-item ${level ? "" : "w2k-sm-big"}`}
							aria-haspopup={e.sub ? "menu" : undefined} aria-expanded={e.sub ? path[level] === e.key : undefined}
							aria-disabled={e.disabled || !!e.why || undefined} data-sel={sel[level] === e.key || path[level] === e.key || undefined}
							data-tip={e.tip} onMouseDown={(ev) => ev.preventDefault()}
							onPointerEnter={(ev) => { if (ev.pointerType === "mouse") hover(level, e); }}
							onClick={() => pick(level, e, false)}
							onContextMenu={e.pins ? (ev) => { ev.preventDefault(); setCtx({ e, level, at: new DOMRect(ev.clientX, ev.clientY, 0, 0) }); } : (ev) => ev.preventDefault()}>
							<span className="w2k-sm-icon">{e.icon}</span>
							<span className="w2k-sm-label">{e.label}{e.note && <span className="w2k-sm-note"> ({e.note})</span>}</span>
							{e.sub && <span aria-hidden="true" className="w2k-sm-arrow" />}
						</button>
					))}
				</div>
			</div>
		);
	};

	return (
		<div id="launcher" ref={root} role="dialog" aria-label="Start menu" tabIndex={-1} onKeyDown={onKey} className="w2k-startmenu">
			{levels.map((list, i) => panel(i, list))}
			{ctx && <Menu id="w2k-sm-menu" label={ctx.e.label ?? ""} items={ctxItems(ctx.e, ctx.level)} anchor={ctx.at} point onClose={() => setCtx(null)} />}
		</div>
	);
}

/** Runs `$1` in a login shell, then stays as one (Ctrl-C stops the command, not the window). */
const RUN_SH = 'trap : INT; eval "$1"; s=$?; trap - INT; [ "$s" = 0 ] || printf "\\n[exit %s]\\n" "$s"; exec "${SHELL:-/bin/sh}" -l';

/**
 * Run…: a message box with a field; OK runs the command in a new Terminal
 * window (a tab named after its first word), which stays with a login shell
 * once it ends. Only while the system runs. The last commands are offered
 * in the field's list (this page's session).
 */
const history: string[] = [];
function RunDialog({ open, onClose }: { open: boolean; onClose: () => void }) {
	const [cmd, setCmd] = useState("");
	const field = useRef<HTMLInputElement>(null);
	const running = useStore(isRunning);
	useEffect(() => { if (open) requestAnimationFrame(() => { field.current?.focus(); field.current?.select(); }); }, [open]);
	const ok = () => {
		const c = cmd.trim();
		if (!c) return;
		const t = KW.windows;
		if (!t || !running) { KW.ui?.toast("Commands run once the system is running"); return; }
		history.splice(0, history.length, c, ...history.filter((h) => h !== c).slice(0, 9));
		onClose();
		t.open({ window: "new", name: c.split(/\s+/)[0]!.slice(0, 24), file: "/bin/sh", args: ["-lc", RUN_SH, "sh", c] })
			.catch((e: { term?: number; message?: string }) => { if (e?.term === undefined) KW.ui?.toast(e?.message ?? String(e)); });
	};
	return (
		<Dialog id="w2k-run" open={open} onCancel={onClose} size="wide" labelledBy="w2k-run-title" describedBy="w2k-run-msg" className="w2k-run">
			{open && (
				<form method="dialog" onSubmit={(e) => { e.preventDefault(); ok(); }}>
					<div aria-hidden="true" className="w2k-run-icon"><Glyph name="run" size={32} /></div>
					<h2 id="w2k-run-title" className="alert-title">Run</h2>
					<p id="w2k-run-msg" className="alert-msg">Type a command, and it runs in a new Terminal window, which then stays open with a shell.</p>
					<label className="w2k-run-field">
						<span><u>O</u>pen:</span>
						<input ref={field} className="field" list="w2k-run-history" value={cmd} spellCheck={false} autoComplete="off" autoCapitalize="off"
							onChange={(e) => setCmd(e.target.value)} />
						<datalist id="w2k-run-history">{history.map((h) => <option key={h} value={h} />)}</datalist>
					</label>
					<div className="alert-actions">
						<button type="button" id="w2k-run-cancel" className="btn btn-alert" onClick={onClose}>Cancel</button>
						<button type="submit" id="w2k-run-ok" className="btn btn-alert btn-primary" disabled={!cmd.trim()}>OK</button>
					</div>
				</form>
			)}
		</Dialog>
	);
}
