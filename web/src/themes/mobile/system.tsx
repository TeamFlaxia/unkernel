// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// What the mobile themes' system panel (iOS's Control Center, Android's
// Quick Settings) has, as the page's Control Center (components/
// ControlCenter.tsx) has it: the machine's state and the guest's uptime, the
// toggles (the colour theme, full screen, the wallpaper, the guest's
// display), the applets the page has (components/applets/: each its own
// item, whose press opens its panel), the system apps and About, and power:
// Suspend or Resume, Reboot (to apply the options), Leave safe mode. The
// element ids are the page's (#tb-cc-system, #tb-suspend...), so the page's
// tests and docs find them under any theme.
import type { ComponentType } from "react";
import { openAbout } from "../../components/About.tsx";
import type { AppletItemProps } from "../../components/applets/Applet.tsx";
import { BluetoothItem, BluetoothPanel } from "../../components/applets/Bluetooth.tsx";
import { CpuItem, CpuPanel } from "../../components/applets/Cpu.tsx";
import { DiskItem, DiskPanel } from "../../components/applets/Disk.tsx";
import { DisplayItem, DisplayPanel } from "../../components/applets/Display.tsx";
import { MediaItem, MediaPanel } from "../../components/applets/Media.tsx";
import { MemoryItem, MemoryPanel } from "../../components/applets/Memory.tsx";
import { NetworkItem, NetworkPanel } from "../../components/applets/Network.tsx";
import { PortsItem, PortsPanel } from "../../components/applets/Ports.tsx";
import { SerialItem, SerialPanel } from "../../components/applets/Serial.tsx";
import { TransfersItem, TransfersPanel } from "../../components/applets/Transfers.tsx";
import { UsbItem, UsbPanel } from "../../components/applets/Usb.tsx";
import type { PopoverProps } from "../../components/ControlCenter.tsx";
import { menuKeys } from "../../components/KeyHint.tsx";
import { nextRandom, setWallpaper, useDesktop } from "../../desktop.ts";
import { DISPLAY_WIN, offerFullscreen, toggleDisplay, toggleFullscreen, useFullscreen } from "../../display.ts";
import { fmtUptime } from "../../format.ts";
import { KW } from "../../kw.ts";
import { useStats } from "../../stats.ts";
import { isRunning, phase, useStore, type Phase } from "../../store.ts";
import { openSection, openSettings } from "../../sysapps.ts";
import { isVisible, useWm } from "../../wm.ts";

/** The applets, as the page's top bar has them: each its id (its item is #tb-<id>), its name, its item and its panel. */
export const APPLETS: { id: string; name: string; Item: ComponentType<AppletItemProps>; Panel: ComponentType<PopoverProps> }[] = [
	{ id: "net", name: "Network", Item: NetworkItem, Panel: NetworkPanel },
	{ id: "media", name: "Sound", Item: MediaItem, Panel: MediaPanel },
	{ id: "bt", name: "Bluetooth", Item: BluetoothItem, Panel: BluetoothPanel },
	{ id: "display", name: "Display", Item: DisplayItem, Panel: DisplayPanel },
	{ id: "cpu", name: "Processor", Item: CpuItem, Panel: CpuPanel },
	{ id: "mem", name: "Memory", Item: MemoryItem, Panel: MemoryPanel },
	{ id: "disk", name: "Data Disk", Item: DiskItem, Panel: DiskPanel },
	{ id: "ports", name: "Servers", Item: PortsItem, Panel: PortsPanel },
	{ id: "serial", name: "Serial", Item: SerialItem, Panel: SerialPanel },
	{ id: "usb", name: "USB", Item: UsbItem, Panel: UsbPanel },
	{ id: "transfers", name: "Transfers", Item: TransfersItem, Panel: TransfersPanel },
];

/** A toggle of the panel: on or off (or busy), what a press does. */
export interface Toggle {
	id: string;
	title: string;
	/** Its state in words ("On", "Random", "Shown"). */
	sub?: string;
	icon: "dark" | "fullscreen" | "wallpaper" | "display";
	on: boolean;
	busy?: boolean;
	run: () => void;
	/** Closes the panel (it shows something: a window). */
	closes?: boolean;
}
/** An action: a system app, About, a power item. */
export interface Action {
	id: string;
	label: string;
	icon: "settings" | "system" | "log" | "keys" | "about" | "suspend" | "resume" | "reboot" | "safe";
	keys?: string;
	run: () => void;
	danger?: boolean;
}

export interface SystemView {
	label: string;
	phase: Phase;
	/** The guest's uptime ("3 min"), or null when it is not running. */
	uptime: string | null;
	toggles: Toggle[];
	apps: Action[];
	power: Action[];
	/** The options changed since the boot: Reboot applies them. */
	changed: boolean;
}

export function useSystem(): SystemView {
	const ui = KW.ui!;
	const cfg = KW.config;
	const st = useStats("lite");
	const label = useStore((s) => s.label);
	const ph = useStore(phase);
	const running = useStore(isRunning);
	const suspended = useStore((s) => s.suspended);
	const dark = useStore((s) => s.shownTheme === "dark");
	useStore((s) => s.options); // "Reboot to apply" follows the options
	const displayOn = useStore((s) => s.display.attached);
	const displayShown = useWm((s) => { const w = s.windows.find((x) => x.id === DISPLAY_WIN); return !!w && isVisible(w, s); });
	const fs = useFullscreen();
	const random = useDesktop((s) => s.prefs.wallpaper.kind === "random");
	const rolling = useDesktop((s) => s.pending === "random");

	const up = ph === "running" || ph === "held" || ph === "suspending" ? st.guest?.raw.uptime ?? null : null;
	const changed = ui.optionsChanged();
	const toggles: Toggle[] = [
		{ id: "m-cc-dark", title: "Dark Mode", sub: dark ? "On" : "Off", icon: "dark", on: dark, run: () => ui.setTheme(dark ? "light" : "dark") },
	];
	if (offerFullscreen())
		toggles.push({ id: "tb-cc-fullscreen", title: "Full Screen", sub: fs ? "On" : "Off", icon: "fullscreen", on: fs, run: () => void toggleFullscreen().then((msg) => { if (msg) ui.toast(msg); }) });
	toggles.push({ id: "tb-cc-wallpaper", title: "Wallpaper", sub: random ? "Random" : "Fixed", icon: "wallpaper", on: random, busy: rolling,
		run: () => void (random ? nextRandom() : setWallpaper({ kind: "random" })) });
	if (displayOn)
		toggles.push({ id: "tb-cc-display", title: "Display", sub: displayShown ? "Shown" : "Hidden", icon: "display", on: displayShown, run: toggleDisplay, closes: true });

	const apps: Action[] = [
		{ id: "tb-cc-settings", label: "Settings", icon: "settings", keys: menuKeys("settings"), run: openSettings },
		{ id: "tb-cc-system", label: "System", icon: "system", keys: menuKeys("system"), run: () => openSection("status") },
		{ id: "tb-cc-log", label: "Kernel Log", icon: "log", keys: menuKeys("log"), run: () => openSection("log") },
		{ id: "tb-cc-keys", label: "Keyboard Shortcuts", icon: "keys", keys: menuKeys("keys"), run: () => openSection("keys") },
		{ id: "tb-cc-about", label: "About unkernel", icon: "about", keys: menuKeys("about"), run: openAbout },
	];
	const power: Action[] = [
		...(suspended ? [{ id: "tb-resume", label: "Resume", icon: "resume" as const, run: ui.resume }]
			: running && KW.suspend ? [{ id: "tb-suspend", label: "Suspend", icon: "suspend" as const, keys: menuKeys("suspend"), run: () => ui.suspend() }] : []),
		{ id: "tb-reboot", label: changed ? "Reboot to Apply" : "Reboot", icon: "reboot", keys: menuKeys("reboot"), run: () => void ui.confirmReboot(), danger: true },
		...(cfg.root === "initramfs" && cfg.distro ? [{ id: "tb-safe-leave", label: "Leave Safe Mode", icon: "safe" as const, run: () => void ui.safeModeToggle() }] : []),
	];
	return { label, phase: ph, uptime: up != null ? fmtUptime(up) : null, toggles, apps, power, changed };
}
