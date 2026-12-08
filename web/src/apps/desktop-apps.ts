// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The guest's desktop entries as the launcher's apps and folders: each
// becomes a TerminalApp with `desktop` set (launcher.ts launchDesktop()),
// bucketed into a folder by its first known Categories value. Pure: the
// reading from the guest is installed.ts.
import type { DesktopEntry } from "./desktop-file.ts";
import type { Group, TerminalApp } from "./types.ts";

interface GroupMeta {
	id: string;
	title: string;
	icon?: string;
}

/** The launcher folders installed apps are bucketed into, in this order. */
const GROUP_META: GroupMeta[] = [
	{ id: "net", title: "Internet", icon: "🌐" },
	{ id: "dev", title: "Development", icon: "⌨" },
	{ id: "game", title: "Games", icon: "🎮" },
	{ id: "media", title: "Media", icon: "▶" },
	{ id: "graphics", title: "Graphics", icon: "◇" },
	{ id: "office", title: "Office", icon: "▤" },
	{ id: "tools", title: "Tools", icon: "⚙" },
	{ id: "other", title: "Other", icon: "•" },
];

/** A desktop Category (its main one) and the folder it belongs to. */
const CATEGORY_GROUP: readonly (readonly [string, string])[] = [
	["Network", "net"], ["WebBrowser", "net"], ["Email", "net"], ["InstantMessaging", "net"], ["Chat", "net"],
	["Development", "dev"],
	["Game", "game"],
	["AudioVideo", "media"], ["Audio", "media"], ["Video", "media"],
	["Graphics", "graphics"],
	["Office", "office"],
	["Utility", "tools"], ["System", "tools"], ["Settings", "tools"],
];

/** The folder of an entry: its first known Category, else "other". */
export function groupOf(e: DesktopEntry): string {
	for (const c of e.categories) {
		const m = CATEGORY_GROUP.find(([cat]) => cat === c);
		if (m) return m[1];
	}
	return "other";
}

/** The launcher app of a desktop entry. */
export function desktopApp(e: DesktopEntry): TerminalApp & { group: string } {
	return {
		kind: "terminal",
		id: e.id,
		title: e.name,
		desc: e.comment ?? "",
		group: groupOf(e),
		commands: [],
		terminal: e.terminal ? "tab" : undefined,
		waylandIds: e.startupWMClass ? [e.startupWMClass] : undefined,
		desktop: e,
	};
}

/** The entries as launcher groups, in GROUP_META's order, without the empty ones. */
export function desktopGroups(entries: DesktopEntry[]): Group[] {
	const apps = entries.map(desktopApp);
	const groups: Group[] = [];
	for (const meta of GROUP_META) {
		const own = apps.filter((a) => a.group === meta.id);
		if (own.length) groups.push({ ...meta, apps: own });
	}
	return groups;
}
