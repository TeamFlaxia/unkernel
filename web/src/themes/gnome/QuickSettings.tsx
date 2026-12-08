// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// GNOME's Quick Settings menu (#gn-qs, gnome-shell _quick-settings.scss),
// on the page's popover (ControlCenter.tsx BarPopover: its placement under
// the status button, Esc, a press elsewhere, the arrow keys; a sheet on
// phones), with what the page's Control Center has:
// - the top row: the machine's state (its dot, its name, the guest's
//   uptime), then round buttons: Settings, System, the kernel log, the
//   keyboard shortcuts, About, and Power, which opens a menu card in place
//   (GNOME's power menu) with Suspend or Resume, Reboot (to apply), Leave
//   safe mode;
// - the toggles, two columns of pills: Dark Style (the page's colour
//   theme), Full Screen, Wallpaper (another random photo), Display (the
//   guest's display window), then one per applet the page has now
//   (components/applets/: Network, Sound, Bluetooth...): the applet's own
//   item (its icon, its meter) in a pill with its name; a press opens its
//   panel (the page's) under the status button in place of this menu.
import type { ComponentType, CSSProperties, ReactNode } from "react";
import { useState } from "react";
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
import { BarPopover, type PopoverProps } from "../../components/ControlCenter.tsx";
import { menuKeys } from "../../components/KeyHint.tsx";
import type { MenuItem } from "../../components/Menu.tsx";
import { nextRandom, setWallpaper, useDesktop } from "../../desktop.ts";
import { DISPLAY_WIN, offerFullscreen, toggleDisplay, toggleFullscreen, useFullscreen } from "../../display.ts";
import { fmtUptime } from "../../format.ts";
import { KW } from "../../kw.ts";
import { useStats } from "../../stats.ts";
import { isRunning, phase, useStore, type Phase } from "../../store.ts";
import { openSection, openSettings } from "../../sysapps.ts";
import { isVisible, useWm } from "../../wm.ts";
import { Sym, type SymName } from "./icons.tsx";

/** The applets, as the page's top bar has them: each its id (its item is #tb-<id>), its name here, its item and its panel. */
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

/** The quick settings menu's width: two 12em toggles, the grid's spacing, the menu's padding. */
const QS_W = 2 * 176 + 12 + 2 * 18;

/** The state dot's colour by phase. */
const DOT: Record<Phase, string> = {
	running: "var(--gn-success)", starting: "var(--gn-warning)", suspending: "var(--gn-warning)", held: "var(--gn-warning)",
	suspended: "var(--gn-dim-fg)", halted: "var(--gn-dim-fg)", error: "var(--gn-error)",
};

/** A round icon button of the top row (.icon-button). */
function RoundButton({ id, label, icon, keys, on, onClick }: { id: string; label: string; icon: SymName; keys?: string; on?: boolean; onClick: () => void }) {
	return (
		<button id={id} type="button" className="gn-qs-round" title={keys ? `${label} (${keys})` : label} aria-label={label} aria-expanded={on} onClick={onClick}>
			<Sym name={icon} />
		</button>
	);
}

/** A quick toggle (.quick-toggle): a pill with its icon, its title and a subtitle; checked in the accent colour. */
function Toggle({ id, title, subtitle, icon, on, busy, onClick }: {
	id: string; title: string; subtitle?: string; icon: SymName; on?: boolean; busy?: boolean; onClick: () => void;
}) {
	return (
		<button id={id} type="button" className="gn-qs-toggle" aria-pressed={on} aria-busy={busy || undefined} onClick={() => { if (!busy) onClick(); }}>
			<Sym name={icon} />
			<span className="gn-qs-toggle-text">
				<span className="gn-qs-toggle-title">{title}</span>
				{subtitle && <span className="gn-qs-toggle-sub">{subtitle}</span>}
			</span>
		</button>
	);
}

/** A row of the power menu card (a popup menu item). */
function PowerItem({ it, pick }: { it: MenuItem; pick: (it: MenuItem) => void }) {
	return (
		<button id={it.id} type="button" className="gn-menu-item" onClick={() => pick(it)}>
			<span className="gn-menu-label">{it.label}</span>
			{it.keys && <span className="gn-menu-accel">{it.keys}</span>}
		</button>
	);
}

export function QuickSettings({ onApplet, ...props }: PopoverProps & { onApplet: (id: string, kb: boolean) => void }) {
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
	const [power, setPower] = useState(false);

	const up = ph === "running" || ph === "held" || ph === "suspending" ? st.guest?.raw.uptime ?? null : null;
	const changed = ui.optionsChanged();
	const powerItems: MenuItem[] = [
		...(suspended ? [{ id: "tb-resume", label: "Resume", run: ui.resume }]
			: running && KW.suspend ? [{ id: "tb-suspend", label: "Suspend", keys: menuKeys("suspend"), run: () => ui.suspend() }] : []),
		{ id: "tb-reboot", label: changed ? "Restart to Apply…" : "Restart…", keys: menuKeys("reboot"), run: () => void ui.confirmReboot() },
		...(cfg.root === "initramfs" && cfg.distro ? [{ id: "tb-safe-leave", label: "Leave Safe Mode…", run: () => void ui.safeModeToggle() }] : []),
	];

	return (
		<BarPopover id="gn-qs" label="Quick Settings" width={QS_W} {...props}>
			{(pick) => {
				const go = (labelText: string, run: () => void) => () => pick({ label: labelText, run });
				const tiles: ReactNode[] = [
					<Toggle key="dark" id="gn-qs-dark" title="Dark Style" icon="weather-clear-night" on={dark} onClick={() => ui.setTheme(dark ? "light" : "dark")} />,
				];
				if (offerFullscreen())
					tiles.push(<Toggle key="fs" id="tb-cc-fullscreen" title="Full Screen" icon="view-fullscreen" on={fs}
						onClick={() => void toggleFullscreen().then((msg) => { if (msg) ui.toast(msg); })} />);
				tiles.push(<Toggle key="wp" id="tb-cc-wallpaper" title="Wallpaper" subtitle={random ? "Random" : "Fixed"} icon="media-playlist-shuffle" busy={rolling}
					onClick={() => void (random ? nextRandom() : setWallpaper({ kind: "random" }))} />);
				if (displayOn)
					tiles.push(<Toggle key="dpy" id="tb-cc-display" title="Display" subtitle={displayShown ? "Shown" : "Hidden"} icon="video-display" on={displayShown}
						onClick={go("Display", toggleDisplay)} />);
				return (
					<>
						<div className="gn-qs-top">
							<p className="gn-qs-state" title={up != null ? `${label}, up ${fmtUptime(up)}` : label}>
								<span aria-hidden="true" className="gn-qs-dot" style={{ background: DOT[ph] }} />
								<span className="gn-qs-state-text">
									<span className="gn-qs-state-label">{label}</span>
									{up != null && <span className="gn-qs-uptime">up {fmtUptime(up)}</span>}
								</span>
							</p>
							<RoundButton id="tb-cc-settings" label="Settings" icon="emblem-system" onClick={go("Settings", openSettings)} />
							<RoundButton id="tb-cc-system" label="System" icon="computer" onClick={go("System", () => openSection("status"))} />
							<RoundButton id="tb-cc-log" label="Kernel Log" icon="text-x-generic" keys={menuKeys("log")} onClick={go("Kernel log", () => openSection("log"))} />
							<RoundButton id="tb-cc-keys" label="Keyboard Shortcuts" icon="preferences-desktop-keyboard-shortcuts" keys={menuKeys("keys")} onClick={go("Keyboard shortcuts", () => openSection("keys"))} />
							<RoundButton id="tb-cc-about" label="About unkernel" icon="help-about" keys={menuKeys("about")} onClick={go("About", openAbout)} />
							<RoundButton id="gn-qs-power" label="Power Off / Restart" icon="system-shutdown" on={power} onClick={() => setPower((p) => !p)} />
						</div>
						{power && (
							<div className="gn-qs-card" role="group" aria-label="Power">
								<div className="gn-qs-card-head">
									<span className="gn-qs-card-icon"><Sym name="system-shutdown" /></span>
									<span>Power Off</span>
								</div>
								{powerItems.map((it) => <PowerItem key={it.id} it={it} pick={pick} />)}
							</div>
						)}
						<div className="gn-qs-grid" role="group" aria-label="Quick settings">
							{tiles}
							{APPLETS.map(({ id, name, Item }) => (
								<div key={id} className="gn-qs-applet" style={{ "--gn-name": JSON.stringify(name) } as CSSProperties}>
									<Item open={false} onToggle={(kb) => onApplet(id, kb)} />
								</div>
							))}
						</div>
					</>
				);
			}}
		</BarPopover>
	);
}
