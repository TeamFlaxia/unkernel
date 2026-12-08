// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The app contract and a desktop's app registry, without a UI.
//
// - An app (AppDef, defineApp()) is a declaration: its id, name, icon and
//   colours (AppMeta: what the chrome shows of it, and of the windows it
//   opens), a line of description, what it needs of the machine (needs),
//   and how it runs: its own launch(), or a runner for its `kind` that the
//   desktop provides (setRunner(): a terminal app's install-and-run, say).
//   Apps may carry fields of their own for their runner; the registry keeps
//   them, getters included.
// - A group (defineGroup()) is a launcher folder: its apps, in order, each
//   given the group's id. An `inline` group's apps sit at the launcher's top
//   level instead of in a folder.
// - The registry (AppRegistry, a desktop's `apps`) holds the groups in the
//   order they were added, and every app by its id (unique across groups).
import type { Desktop } from "./desktop.ts";
import type { WindowMeta } from "./wm.ts";
import { createStore, type ReadonlyStore } from "./store.ts";

/**
 * An icon: a character or an emoji (none: the title's first letter); a
 * pictogram as SVG markup (paths, shapes) in `viewBox` (default
 * "0 0 24 24"), static markup the app ships; or an image by URL, drawn in
 * an <img>, never inlined.
 */
export type AppIcon = string | { svg: string; viewBox?: string } | { src: string };

/** What the chrome (a dock, a top bar, a title bar) shows of an app, or of a window that stands for one. */
export interface AppMeta extends WindowMeta {
	icon?: AppIcon;
	/** Its tile's gradient, top left to bottom right (CSS colours). */
	colors?: [string, string];
	/** The id of the command that opens or shows it: the chrome shows the command's key with it. */
	command?: string;
}

/** A machine feature an app may need (Desktop.has()). */
export type AppFeature = "display" | "net" | "sound" | "camera" | "gl" | "vk" | "wayland" | "serial" | "bluetooth" | "usb" | (string & {});

/** What an app needs of the machine: features, and at least `cpus` CPUs. */
export interface AppNeeds {
	display?: boolean; net?: boolean; sound?: boolean; camera?: boolean; gl?: boolean; vk?: boolean;
	wayland?: boolean; serial?: boolean; bluetooth?: boolean; usb?: boolean;
	cpus?: number;
	/** A feature of the desktop's own (DesktopOptions.features()). */
	[feature: string]: boolean | number | undefined;
}

/**
 * What an app's launch() and its runner get. `A`: the desktop's app type;
 * `D`: the desktop (createDesktop() gives its own, typed with its window
 * spec, apps and machine).
 */
export interface AppContext<A extends AppDef<any> = AppDef<any>, D = Desktop> {
	/** The app, as the registry holds it. */
	readonly app: App<A>;
	/** The desktop it runs on (its window manager, commands, machine). */
	readonly desktop: D;
}

/** What an app file declares (defineApp()). `Ctx`: what its launch() gets (an AppContext). */
export interface AppDef<Ctx = AppContext> extends AppMeta {
	/** One line: a tile's tooltip, and what search matches besides the title. */
	desc?: string;
	/** Left out of launchers and pins (an app that is not ready yet); it stays in the registry. */
	hidden?: boolean;
	/** Which runner runs it when it has no launch() of its own (setRunner()). */
	kind?: string;
	/** The machine features it needs, and its CPUs: without one it is unavailable. */
	needs?: AppNeeds;
	/** The id of the window it lives in while it runs (a running indicator). */
	window?: string;
	/** Run it (open or show its window). Without it, the runner for its kind runs it. */
	launch?(ctx: Ctx): void | Promise<void>;
	/** Why it cannot run now, or null; asked before its needs. */
	unavailable?(ctx: Ctx): string | null;
}

/** An app in the registry: its definition, and the group it is listed in. */
export type App<A extends AppDef<any> = AppDef> = A & { readonly group: string };

/** A group's declaration: a launcher folder. */
export interface GroupDef {
	/** The folder's id. */
	id: string;
	title: string;
	/** One line, for the folder's tooltip. */
	desc?: string;
	icon?: AppIcon;
	colors?: [string, string];
	/** Its apps sit at the launcher's top level, not in a folder. */
	inline?: boolean;
}

/** A group and its apps, in the order a launcher lists them. */
export interface Group<A extends AppDef<any> = AppDef> extends GroupDef {
	apps: App<A>[];
}

/** Declare an app (an identity: it types the declaration). */
export function defineApp<A extends AppDef<any>>(app: A): A {
	return app;
}

/** A group and its apps, each given the group's id. An app's getters stay getters. */
export function defineGroup<A extends AppDef<any>>(group: GroupDef, apps: readonly A[]): Group<A> {
	return { ...group, apps: apps.map((a) => Object.defineProperties({ group: group.id }, Object.getOwnPropertyDescriptors(a)) as App<A>) };
}

/** Runs the apps of one kind (AppRegistry.setRunner()). */
export type AppRunner<Ctx = AppContext> = (ctx: Ctx) => void | Promise<void>;

/** A desktop's apps (see the top of this file). `A`: its app type; `Ctx`: what launch() and the runners get. */
export interface AppRegistry<A extends AppDef<any> = AppDef, Ctx = AppContext<A>> {
	/** The groups in the order they were added, and every app in the groups' order (hidden ones too). */
	readonly state$: ReadonlyStore<{ groups: readonly Group<A>[]; apps: readonly App<A>[] }>;
	/** Add groups; an app or group id already registered throws. Returns the removal. */
	add(groups: Group<A> | readonly Group<A>[]): () => void;
	get(id: string): App<A> | undefined;
	group(id: string): Group<A> | undefined;
	/** Every app, hidden ones too. */
	list(): readonly App<A>[];
	groups(): readonly Group<A>[];
	/** Run the apps of this kind with `runner` (one per kind). Returns the removal. */
	setRunner(kind: string, runner: AppRunner<Ctx>): () => void;
	/** Why the app cannot run now (its unavailable(), then its needs), or null. */
	unavailable(app: App<A> | string): string | null;
	/**
	 * Run the app: its launch(), else its kind's runner. False (and the
	 * desktop's onUnavailable()) when it is unavailable; an unknown id or a
	 * kind without a runner throws.
	 */
	launch(app: App<A> | string): Promise<boolean>;
}

/** createAppRegistry()'s options: what a desktop gives its registry. */
export interface AppRegistryOptions<A extends AppDef<any> = AppDef, Ctx = AppContext<A>> {
	/** The context launch() and the runners get. */
	context(app: App<A>): Ctx;
	/** Why the machine lacks `feature` (or `count` of it, for a number such as cpus), or null when it has it. */
	missing?(feature: string, count?: number): string | null;
	/** An app could not run: tell the user. */
	onUnavailable?(app: App<A>, reason: string): void;
}

/** A registry of apps (createDesktop() makes a desktop's). */
export function createAppRegistry<A extends AppDef<any> = AppDef, Ctx = AppContext<A>>(options: AppRegistryOptions<A, Ctx>): AppRegistry<A, Ctx> {
	type G = Group<A>;
	const $ = createStore<{ groups: readonly G[]; apps: readonly App<A>[] }>({ groups: [], apps: [] });
	const runners = new Map<string, AppRunner<Ctx>>();
	const get = (id: string) => $.get().apps.find((a) => a.id === id);
	const group = (id: string) => $.get().groups.find((g) => g.id === id);
	const setGroups = (groups: readonly G[]) => $.set({ groups, apps: groups.flatMap((g) => g.apps) });
	const resolve = (app: App<A> | string): App<A> => {
		const a = typeof app === "string" ? get(app) : app;
		if (!a) throw new Error(`no app "${String(app)}"`);
		return a;
	};

	function add(gs: G | readonly G[]): () => void {
		const list = Array.isArray(gs) ? (gs as readonly G[]) : [gs as G];
		const gids = new Set($.get().groups.map((g) => g.id)), aids = new Set($.get().apps.map((a) => a.id));
		for (const g of list) {
			if (gids.has(g.id)) throw new Error(`a group with id "${g.id}" is already registered`);
			gids.add(g.id);
			for (const a of g.apps) {
				if (aids.has(a.id)) throw new Error(`an app with id "${a.id}" is already registered`);
				aids.add(a.id);
			}
		}
		setGroups([...$.get().groups, ...list]);
		return () => setGroups($.get().groups.filter((g) => !list.includes(g)));
	}

	function unavailable(app: App<A> | string): string | null {
		const a = resolve(app);
		const own = a.unavailable?.(options.context(a)) ?? null;
		if (own !== null) return own;
		for (const [feature, need] of Object.entries(a.needs ?? {})) {
			if (!need) continue;
			const why = options.missing?.(feature, typeof need === "number" ? need : undefined) ?? null;
			if (why !== null) return why;
		}
		return null;
	}

	async function launch(app: App<A> | string): Promise<boolean> {
		const a = resolve(app);
		const why = unavailable(a);
		if (why !== null) { options.onUnavailable?.(a, why); return false; }
		const ctx = options.context(a);
		if (a.launch) { await a.launch(ctx); return true; }
		const runner = runners.get(a.kind ?? "");
		if (!runner) throw new Error(`no runner for app "${a.id}" (kind ${a.kind ?? "none"}): it has no launch() either`);
		await runner(ctx);
		return true;
	}

	return {
		state$: $, add, get, group, unavailable, launch,
		list: () => $.get().apps,
		groups: () => $.get().groups,
		setRunner(kind, runner) {
			if (runners.has(kind)) throw new Error(`a runner for kind "${kind}" is already set`);
			runners.set(kind, runner);
			return () => { if (runners.get(kind) === runner) runners.delete(kind); };
		},
	};
}
