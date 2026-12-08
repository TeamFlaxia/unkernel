// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The iOS theme's Control Center (#tb-cc, mobile/PanelShell.tsx: pulled
// down from the status bar, or a tap on its icons), with what the page's
// Control Center has (mobile/system.tsx): glass modules on a four-column
// grid over the blurred page.
// - The machine (2 x 2): its state and uptime, and its power button
//   (Suspend or Resume) as a round control.
// - The toggles (2 x 2): Dark Mode, Full Screen, Wallpaper, Display, round
//   buttons filled in the accent colour while on.
// - The apps (1 x 1 each): Settings, System, Kernel Log, Keyboard Shortcuts.
// - The applets (1 x 1 each): the page's own item in a module (its icon and
//   meter, #tb-<id>); a press opens its panel in this one's place.
// - Last, About, Reboot (to apply the options) and Leave Safe Mode as wide
//   modules.
// Under 640 px it fills the page; wider (a tablet) it is a column at the
// right, as iPadOS has it.
import type { ReactNode } from "react";
import { useStore } from "../../store.ts";
import { PanelShell } from "../mobile/PanelShell.tsx";
import type { PanelProps } from "../mobile/StatusBar.tsx";
import { APPLETS, useSystem, type Action, type Toggle } from "../mobile/system.tsx";
import { Expand, Gear, Info, Keyboard, Lines, Moon, Pause, Picture, Play, Pulse, Restart, Screen, Shield } from "./icons.tsx";

const TOGGLE_ICON: Record<Toggle["icon"], () => ReactNode> = {
	dark: () => <Moon size={22} />, fullscreen: () => <Expand size={22} />, wallpaper: () => <Picture size={22} />, display: () => <Screen size={22} />,
};
const ACTION_ICON: Record<Action["icon"], () => ReactNode> = {
	settings: () => <Gear size={24} />, system: () => <Pulse size={24} />, log: () => <Lines size={24} />, keys: () => <Keyboard size={24} />,
	about: () => <Info size={22} />, suspend: () => <Pause size={22} />, resume: () => <Play size={22} />, reboot: () => <Restart size={22} />, safe: () => <Shield size={22} />,
};

export function ControlCenter({ onApplet, inside: _inside, ...props }: PanelProps) {
	const sys = useSystem();
	const errors = useStore((s) => s.errors.length);
	const sleep = sys.power.find((a) => a.icon === "suspend" || a.icon === "resume");
	const rest = sys.power.filter((a) => a !== sleep);
	return (
		<PanelShell id="tb-cc" label="Control Center" className="ios-cc" {...props}>
			{(pick) => (
				<div className="ios-cc-scroll" data-m-empty="">
					<div className="ios-cc-grid" data-m-empty="">
						<section className="ios-mod ios-mod-2x2 ios-machine" aria-label="Machine" data-phase={sys.phase}>
							<span className="ios-machine-dot" aria-hidden="true" />
							<span className="ios-machine-label">{sys.label}</span>
							<span className="ios-machine-sub">{sys.uptime ? `up ${sys.uptime}` : errors ? `${errors} error${errors > 1 ? "s" : ""}` : "unkernel"}</span>
							{sleep && (
								<button id={sleep.id} type="button" className="ios-round ios-round-lg" aria-label={sleep.label} title={sleep.keys ? `${sleep.label} (${sleep.keys})` : sleep.label}
									data-on={sleep.icon === "resume" || undefined} onClick={() => pick(sleep)}>
									{ACTION_ICON[sleep.icon]()}
								</button>
							)}
						</section>
						<section className="ios-mod ios-mod-2x2 ios-toggles" aria-label="Toggles">
							{sys.toggles.map((t) => (
								<button key={t.id} id={t.id} type="button" className="ios-round" aria-pressed={t.on} aria-busy={t.busy || undefined} aria-label={`${t.title}: ${t.sub ?? (t.on ? "On" : "Off")}`}
									title={t.title} onClick={() => { if (t.busy) return; if (t.closes) pick(t); else t.run(); }}>
									{TOGGLE_ICON[t.icon]()}
								</button>
							))}
						</section>
						{sys.apps.slice(0, 4).map((a) => (
							<button key={a.id} id={a.id} type="button" className="ios-mod ios-mod-1x1 ios-tile" aria-label={a.label} title={a.keys ? `${a.label} (${a.keys})` : a.label} onClick={() => pick(a)}>
								{ACTION_ICON[a.icon]()}
							</button>
						))}
						{APPLETS.map(({ id, name, Item }) => (
							<div key={id} className="ios-mod ios-mod-1x1 ios-applet" data-name={name}>
								<Item open={false} onToggle={(kb) => onApplet(id, kb)} />
							</div>
						))}
						{[...sys.apps.slice(4), ...rest].map((a) => (
							<button key={a.id} id={a.id} type="button" className="ios-mod ios-mod-2x1 ios-wide" data-danger={a.danger || undefined}
								title={a.keys ? `${a.label} (${a.keys})` : a.label} onClick={() => pick(a)}>
								<span className="ios-wide-icon">{ACTION_ICON[a.icon]()}</span>
								<span className="ios-wide-label">{a.label}</span>
							</button>
						))}
					</div>
				</div>
			)}
		</PanelShell>
	);
}
