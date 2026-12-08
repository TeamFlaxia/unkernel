// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// A desktop: one window manager, command registry, keyboard dispatch, app
// registry and set of Dock pins, around one machine (a kernel from
// createKernel(), or none yet). Headless: a UI draws its stores and calls
// its operations. Each createDesktop() is independent; two may live in one
// page.
//
// The machine is the seam where what needs a running guest plugs in: a
// desktop only holds it (machine$, vm) and tells what it has (has(), from
// the kernel's devices: an app's `needs`). A Machine is what a desktop reads
// of one: a kernel from createKernel() is one, and so is a stand-in of a
// UI's own (or a test's); the desktop's types import nothing of the kernel. Terminals, the guest display,
// Wayland windows, the guest preview and a terminal app's install-and-run
// are not part of the desktop yet; each will be a module that takes the
// desktop, opens windows through `wm`, registers its commands, and sets the
// runner for its kind of app (apps.setRunner()).
import { createAppRegistry, type App, type AppContext, type AppDef, type AppRegistry, type Group } from "./apps.ts";
import { createCommands, createShortcuts, type Command, type CommandRegistry, type Shortcuts, type ShortcutsOptions } from "./commands.ts";
import { createPins, type Pin, type Pins } from "./pins.ts";
import { memoryStorage, type DesktopStorage } from "./storage.ts";
import { createStore, type ReadonlyStore } from "./store.ts";
import { createWindowManager, type AnyWindowSpec, type WindowManager, type WindowManagerOptions, type WindowSpec, type WmWindow } from "./wm.ts";

/** How a machine exited (a kernel's ExitResult is one). */
export interface MachineExit {
	code: number;
	reason: string;
	kind?: string;
	error?: unknown;
}

/**
 * What a desktop reads of a machine: when it exits, and its devices (each
 * present or undefined) for has(). A kernel from createKernel() is one.
 */
export interface Machine {
	readonly exited: Promise<MachineExit>;
	readonly display?: unknown;
	readonly sound?: unknown;
	readonly camera?: unknown;
	readonly gl?: unknown;
	readonly vk?: unknown;
	readonly serial?: unknown;
	readonly bluetooth?: unknown;
	readonly usb?: unknown;
	readonly vsock?: unknown;
	readonly shm?: unknown;
	/** Its CPUs (an app's needs.cpus); without stats(), one. */
	stats?(): { cpus: number };
}

/** The desktop's machine (machine$). */
export interface MachineState<M extends Machine = Machine> {
	/** The kernel, or null (none yet, or detached). */
	vm: M | null;
	/** It has not exited. */
	running: boolean;
	/** How it exited, once it has. */
	exit: Awaited<M["exited"]> | null;
}

/** The window commands a desktop registers (DesktopOptions.windowCommands). */
export type WindowCommandId = "snap-left" | "snap-right" | "snap-up" | "snap-down";

/** Who could not run, for onUnavailable(). */
export type Unavailable<A extends AppDef<any> = AppDef<any>> = { app: App<A>; command?: undefined } | { command: Command; app?: undefined };

/** createDesktop()'s options. `A`: the app type; `M`: the machine's. */
export interface DesktopOptions<A extends AppDef<any> = AppDef<any>, M extends Machine = Machine> {
	/** The machine (createKernel()'s result); setMachine() changes it later. */
	vm?: M | null;
	/** Where preferences (the pins) are kept. Default memoryStorage(); webStorage() keeps them in localStorage. */
	storage?: DesktopStorage;
	/** App groups to register at once (defineGroup()). */
	apps?: readonly Group<A>[];
	/** The Dock's pins: a fresh profile's (`defaults`), defaults added later (`later`), the storage keys. */
	pins?: { defaults?: readonly string[]; later?: readonly string[]; key?: string; addedKey?: string };
	/** The window manager's options. */
	wm?: WindowManagerOptions;
	/** The keyboard dispatch's options. */
	shortcuts?: ShortcutsOptions;
	/**
	 * Register the window commands (snap-left, snap-right, snap-up,
	 * snap-down), without keys. Default true; an object gives them keys or
	 * combos by id ({ "snap-left": { keys: ["←"] } }); false leaves them out.
	 */
	windowCommands?: boolean | Partial<Record<WindowCommandId, { keys?: readonly string[]; combos?: readonly string[] }>>;
	/** Whether the machine has `feature` (an app's needs); undefined falls back to the desktop's own answer (has()). */
	features?(feature: string, vm: M): boolean | undefined;
	/**
	 * Why an app that needs `feature` (`count` of it, for a number such as
	 * cpus) cannot run now: a reason, null (it can), or undefined for the
	 * desktop's own answer (the machine must run and have it). Asked first,
	 * with or without a machine, so a desktop judges by its own settings
	 * (a feature turned off, a browser API missing) and in its own words.
	 */
	missing?(feature: string, count: number | undefined, vm: M | null): string | null | undefined;
	/** An app or a command could not run (`reason`): tell the user (a toast). */
	onUnavailable?(reason: string, who: Unavailable<A>): void;
	/** A command's run() threw or rejected. Default: rethrown. */
	onError?(command: Command, error: unknown): void;
}

/** What a desktop's apps get in launch() and their runners. */
export interface DesktopContext<S extends AnyWindowSpec = WindowSpec, A extends AppDef<any> = AppDef<any>, M extends Machine = Machine> extends AppContext<A, Desktop<S, A, M>> {}

/** A desktop (see the top of this file). `S`: its window spec; `A`: its app type; `M`: its machine's. */
export interface Desktop<S extends AnyWindowSpec = WindowSpec, A extends AppDef<any> = AppDef<any>, M extends Machine = Machine> {
	readonly wm: WindowManager<S>;
	readonly commands: CommandRegistry;
	readonly shortcuts: Shortcuts;
	readonly apps: AppRegistry<A, DesktopContext<S, A, M>>;
	readonly pins: Pins<A>;
	/** The machine, and whether it runs. */
	readonly machine$: ReadonlyStore<MachineState<M>>;
	/** The machine now (machine$'s vm). */
	readonly vm: M | null;
	/** Attach another machine (a reboot's), or none. */
	setMachine(vm: M | null): void;
	/** The windows that stand for an app (their appId, by default their meta's id), in the z-order, top last. */
	windowsOf(app: string | App<A>): WmWindow<S>[];
	/** The machine has `feature` (display, sound, camera, gl, vk, serial, bluetooth, usb, wayland: vsock and shm; net is assumed). False without a running machine. */
	has(feature: string): boolean;
	/** Stop following the storage and the apps, and let go of the machine. */
	dispose(): void;
}

/** What the kernel's devices tell of a feature; undefined for one it cannot tell. */
function kernelHas(feature: string, vm: Machine): boolean | undefined {
	switch (feature) {
		case "display": return vm.display !== undefined;
		case "sound": return vm.sound !== undefined;
		case "gl": return vm.gl !== undefined;
		case "vk": return vm.vk !== undefined;
		case "camera": return vm.camera !== undefined;
		case "serial": return vm.serial !== undefined;
		case "bluetooth": return vm.bluetooth !== undefined;
		case "usb": return vm.usb !== undefined;
		case "wayland": return vm.vsock !== undefined && vm.shm !== undefined;
		case "net": return true; // the handle does not say: an app that needs it finds out itself
		default: return undefined;
	}
}

/**
 * A desktop for a machine. `C` is the windows' content type (a DOM
 * element, a framework's node); `S` the window spec, when a UI extends it.
 */
export function createDesktop<C = unknown, S extends AnyWindowSpec = WindowSpec<C>, A extends AppDef<any> = AppDef<any>, M extends Machine = Machine>(options: DesktopOptions<A, M> = {}): Desktop<S, A, M> {
	const storage = options.storage ?? memoryStorage();
	const machine$ = createStore<MachineState<M>>({ vm: null, running: false, exit: null });
	const wm = createWindowManager<S>(options.wm);
	const commands = createCommands({
		onUnavailable: (command, reason) => options.onUnavailable?.(reason, { command }),
		onError: options.onError,
	});
	const shortcuts = createShortcuts(commands, options.shortcuts);

	function has(feature: string): boolean {
		const { vm, running } = machine$.get();
		if (!vm || !running) return false;
		return options.features?.(feature, vm) ?? kernelHas(feature, vm) ?? false;
	}

	let desktop: Desktop<S, A, M> | null = null;
	const apps = createAppRegistry<A, DesktopContext<S, A, M>>({
		context: (app) => ({ app, desktop: desktop! }),
		missing: (feature, count) => {
			const { vm, running } = machine$.get();
			const own = options.missing?.(feature, count, running ? vm : null);
			if (own !== undefined) return own;
			if (!vm || !running) return "The machine is not running";
			if (feature === "cpus" && count !== undefined) {
				const n = vm.stats?.().cpus ?? 1;
				return n >= count ? null : `This machine has ${n} CPU${n === 1 ? "" : "s"}; the app needs ${count}`;
			}
			return has(feature) ? null : `This machine has no ${feature}`;
		},
		onUnavailable: (app, reason) => options.onUnavailable?.(reason, { app }),
	});

	/** A pin can be shown: an app that is not hidden, a folder (not inline) with an app it shows. */
	const resolve = (key: string): Pin<A> | undefined => {
		if (key.startsWith("group:")) {
			const group = apps.group(key.slice(6));
			return group && !group.inline && group.apps.some((a) => !a.hidden) ? { key, group } : undefined;
		}
		const app = apps.get(key);
		return app && !app.hidden ? { key, app } : undefined;
	};
	if (options.apps?.length) apps.add(options.apps);
	const pins = createPins<A>({ storage, resolve, ...options.pins });
	const unApps = apps.state$.subscribe(() => pins.refresh());

	if (options.windowCommands !== false) {
		const keys = typeof options.windowCommands === "object" ? options.windowCommands : {};
		const win = (id: WindowCommandId, label: string, dir: "left" | "right" | "up" | "down"): Command =>
			({ id, group: "window", label, brief: "snap", ...keys[id], run: () => wm.snapKey(dir) });
		commands.register([
			win("snap-left", "Snap the window to the left half (from a right quarter, the left one)", "left"),
			win("snap-right", "Snap the window to the right half (from a left quarter, the right one)", "right"),
			win("snap-up", "Maximize the window (a half: its top quarter; a bottom quarter: its half)", "up"),
			win("snap-down", "Restore the window's own size (a half: its bottom quarter; a top quarter: its half)", "down"),
		]);
	}

	function setMachine(vm: M | null): void {
		machine$.set({ vm, running: !!vm, exit: null });
		vm?.exited.then((exit) => {
			if (machine$.get().vm === vm) machine$.set({ running: false, exit: exit as Awaited<M["exited"]> });
		}, () => {
			if (machine$.get().vm === vm) machine$.set({ running: false });
		});
	}
	if (options.vm) setMachine(options.vm);

	desktop = {
		wm, commands, shortcuts, apps, pins, machine$, setMachine, has,
		windowsOf(app) {
			const id = typeof app === "string" ? app : app.id, { windows, order } = wm.state$.get();
			return order.flatMap((o) => windows.find((w) => w.id === o && w.appId === id) ?? []);
		},
		get vm() { return machine$.get().vm; },
		dispose() { unApps(); pins.dispose(); setMachine(null); },
	};
	return desktop;
}
