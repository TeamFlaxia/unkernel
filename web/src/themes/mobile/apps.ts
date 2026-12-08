// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The launcher's apps (apps/index.ts GROUPS) as the mobile themes' home
// screens and app lists show them: the page's own apps (the inline group:
// Terminal, Browser, Settings, System...), and one folder per other group,
// each app with why it cannot run now (launcher.ts unavailable(), or a
// terminal app before the system runs), where it runs and its install
// (installer.ts), as the page's launcher (components/Launcher.tsx) has them.
// Opening one is the launcher's: launch() (a running app's window comes to
// the front, one being installed shows its installer); one that cannot run
// says why in a toast. The menus' items (Open, Keep in Dock or Remove from
// Dock: pins.ts) are the page's.
import { useMemo } from "react";
import { groups } from "../../apps/index.ts";
import { useInstalledGroups } from "../../installed.ts";
import { isPageApp, type App, type AppIcon, type Group } from "../../apps/types.ts";
import type { MenuEntry } from "../../components/Menu.tsx";
import { useInstalls, type Install } from "../../installer.ts";
import { KW } from "../../kw.ts";
import { launch, setLauncher, unavailable } from "../../launcher.ts";
import { canPin, canPinGroup, isPinned, pin, unpin, type PinTarget } from "../../pins.ts";
import { isStopped, ui$, useStore } from "../../store.ts";
import { useTermTabs } from "../../termtabs.ts";
import { useWm } from "../../wm.ts";
import { markFrom } from "./state.ts";

export interface HomeApp {
	app: App;
	id: string;
	title: string;
	desc: string;
	icon: string | AppIcon;
	colors: [string, string];
	/** Why it cannot run now, or null. */
	why: string | null;
	/** Where it runs ("open", "running in terminal 3"), or null. */
	running: string | null;
	group: string;
	install?: Install;
}
export interface HomeFolder {
	group: Group;
	id: string;
	title: string;
	icon: string | AppIcon;
	colors: [string, string];
	apps: HomeApp[];
	running: boolean;
	/** Every app in it cannot run now. */
	off: boolean;
}

const GRAY: [string, string] = ["#636366", "#3a3a3c"];

/** The apps and folders, live (the system's state, the terminals, the windows, the installs). */
export function useHomeApps(): { apps: HomeApp[]; folders: HomeFolder[]; all: HomeApp[] } {
	const stopped = useStore(isStopped);
	const terms = useTermTabs((s) => s.terms);
	const windows = useWm((s) => s.windows);
	const installs = useInstalls();
	const installed = useInstalledGroups();
	return useMemo(() => {
		const gs = groups(), titles = new Map(gs.map((g) => [g.id, g.title]));
		const tileOf = (a: App): HomeApp => {
			const page = isPageApp(a);
			const why = !page && stopped ? "the system is not running" : unavailable(a);
			let running: string | null = null;
			if (page) running = a.win && windows.some((w) => w.id === a.win) ? "open" : null;
			else {
				const n = terms.find((x) => x.name === a.id)?.n;
				running = n ? `running in terminal ${n}` : null;
			}
			return {
				app: a, id: a.id, title: a.title, desc: a.desc, icon: a.icon ?? a.title[0]!.toUpperCase(), colors: a.colors ?? GRAY,
				why, running, group: titles.get(a.group) ?? "", install: installs[a.id],
			};
		};
		const apps: HomeApp[] = [], folders: HomeFolder[] = [], all: HomeApp[] = [];
		for (const g of gs) {
			const tiles = g.apps.filter((a) => !a.hidden).map(tileOf);
			if (!tiles.length) continue;
			all.push(...tiles);
			if (g.inline) apps.push(...tiles);
			else folders.push({
				group: g, id: g.id, title: g.title, icon: g.icon ?? g.title[0]!.toUpperCase(), colors: g.colors ?? GRAY, apps: tiles,
				running: tiles.some((t) => t.running), off: tiles.every((t) => t.why),
			});
		}
		return { apps, folders, all };
	}, [stopped, terms, windows, installs, installed]);
}

/** Apps whose title, id, description or group has `q` in it (lower case). */
export const search = (all: HomeApp[], q: string): HomeApp[] => {
	q = q.trim().toLowerCase();
	return q ? all.filter((t) => `${t.title} ${t.id} ${t.desc} ${t.group}`.toLowerCase().includes(q)) : [];
};

/** Open an app from its icon `el` (the window zooms out of it): launched, or why not in a toast. Closes the launcher. */
export function openApp(t: HomeApp, el?: Element | null): void {
	if (t.why) { KW.ui?.toast(`${t.title}: ${t.why}`); return; }
	markFrom(el ?? null);
	if (ui$().get().launcher) setLauncher(false);
	void launch(t.app);
}

/** Keep in Dock or Remove from Dock, for an app or a folder's group (`dock`: the theme's word for the pinned row). */
function dockItem(t: PinTarget, dock: string): MenuEntry {
	return isPinned(t) ? { label: `Remove from ${dock}`, run: () => unpin(t) } : { label: `Keep in ${dock}`, run: () => pin(t) };
}

/** An app's menu: Open, then Keep in or Remove from the pinned row. */
export function appItems(t: HomeApp, dock: string, open: () => void): MenuEntry[] {
	const items: MenuEntry[] = [{ label: "Open", disabled: !!t.why, run: open }];
	if (canPin(t.app)) items.push(null, dockItem({ app: t.app }, dock));
	return items;
}

/** A folder's menu: Open, then Keep in or Remove from the pinned row (its group). */
export function folderItems(f: HomeFolder, dock: string, open: () => void): MenuEntry[] {
	const items: MenuEntry[] = [{ label: "Open", run: open }];
	if (canPinGroup(f.group)) items.push(null, dockItem({ group: f.group }, dock));
	return items;
}
