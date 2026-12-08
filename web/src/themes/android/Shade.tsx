// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The Android theme's notification shade with Quick Settings (#tb-cc,
// mobile/PanelShell.tsx: pulled down from the status bar or the home
// screen, or a tap on the status icons), as Android 16 on a Pixel draws it,
// with what the page's Control Center has (mobile/system.tsx):
// - the header: the time, the date, the machine's state and uptime;
// - large tiles (two columns): Dark theme, Full screen, Wallpaper, Display,
//   filled in the primary colour while on;
// - small tiles: the applets (components/applets/), each the page's own item
//   (its icon and meter) in a round tile; a press opens its panel in the
//   shade's place;
// - the footer: Kernel log, Keyboard shortcuts, About, Settings, and Power,
//   which opens the power menu in place (Suspend or Resume, Reboot, Leave
//   safe mode);
// - under it the notifications: the page's errors (System's Errors), else
//   "No notifications", and System to see the machine.
// The panel's surface is surface-container; it follows the pull down.
import { useState, type ReactNode } from "react";
import { useTick } from "../../hooks.ts";
import { useStore } from "../../store.ts";
import { openSection } from "../../sysapps.ts";
import { PanelShell } from "../mobile/PanelShell.tsx";
import { clock, type PanelProps } from "../mobile/StatusBar.tsx";
import { APPLETS, useSystem, type Action, type Toggle } from "../mobile/system.tsx";
import { Sym, type SymName } from "./icons.tsx";

const TOGGLE: Record<Toggle["icon"], SymName> = { dark: "dark_mode", fullscreen: "fullscreen", wallpaper: "wallpaper", display: "desktop_windows" };
const ACTION: Record<Action["icon"], SymName> = {
	settings: "settings", system: "monitor_heart", log: "article", keys: "keyboard", about: "info",
	suspend: "pause", resume: "play_arrow", reboot: "restart_alt", safe: "lock",
};
const TITLE: Record<string, string> = { "m-cc-dark": "Dark theme" };

function IconButton({ id, label, icon, keys, on, onClick }: { id?: string; label: string; icon: SymName; keys?: string; on?: boolean; onClick: () => void }) {
	return (
		<button id={id} type="button" className="md-qs-btn" aria-label={label} title={keys ? `${label} (${keys})` : label} aria-pressed={on} onClick={onClick}>
			<Sym name={icon} />
		</button>
	);
}

export function Shade({ onApplet, inside: _inside, ...props }: PanelProps) {
	useTick(10000);
	const sys = useSystem();
	const errors = useStore((s) => s.errors);
	const [power, setPower] = useState(false);
	const now = new Date();
	const byId = new Map(sys.apps.map((a) => [a.id, a]));
	const sysApp = byId.get("tb-cc-system")!;
	return (
		<PanelShell id="tb-cc" label="Quick Settings" className="md-shade" {...props}>
			{(pick) => {
				const tile = (t: Toggle): ReactNode => (
					<button key={t.id} id={t.id} type="button" className="md-tile" aria-pressed={t.on} aria-busy={t.busy || undefined}
						onClick={() => { if (t.busy) return; if (t.closes) pick(t); else t.run(); }}>
						<span className="md-tile-icon"><Sym name={TOGGLE[t.icon]} /></span>
						<span className="md-tile-text"><span className="md-tile-title">{TITLE[t.id] ?? t.title}</span><span className="md-tile-sub">{t.sub}</span></span>
					</button>
				);
				return (
					<div className="md-shade-scroll m-scroll" data-m-empty="">
						<section className="md-qs" aria-label="Quick Settings">
							<header className="md-qs-head">
								<span className="md-qs-clock">{clock(now)}</span>
								<span className="md-qs-date">{now.toLocaleDateString(undefined, { weekday: "short", month: "short", day: "numeric" })}</span>
								<span className="md-qs-state" data-phase={sys.phase}><i aria-hidden="true" />{sys.label}{sys.uptime ? ` · up ${sys.uptime}` : ""}</span>
							</header>
							<div className="md-qs-tiles" role="group" aria-label="Toggles">{sys.toggles.map(tile)}</div>
							<div className="md-qs-small" role="group" aria-label="Devices and resources">
								{APPLETS.map(({ id, name, Item }) => (
									<div key={id} className="md-qs-applet" title={name}>
										<Item open={false} onToggle={(kb) => onApplet(id, kb)} />
									</div>
								))}
							</div>
							{power && (
								<div className="md-power" role="group" aria-label="Power">
									{sys.power.map((a) => (
										<button key={a.id} id={a.id} type="button" className="md-power-item" data-danger={a.danger || undefined} onClick={() => pick(a)}>
											<span className="md-power-icon"><Sym name={ACTION[a.icon]} /></span>
											<span>{a.label}</span>
											{a.keys && <span className="md-power-keys">{a.keys}</span>}
										</button>
									))}
								</div>
							)}
							<footer className="md-qs-foot">
								<IconButton id="tb-cc-log" label="Kernel log" icon="article" keys={byId.get("tb-cc-log")?.keys} onClick={() => pick(byId.get("tb-cc-log")!)} />
								<IconButton id="tb-cc-keys" label="Keyboard shortcuts" icon="keyboard" keys={byId.get("tb-cc-keys")?.keys} onClick={() => pick(byId.get("tb-cc-keys")!)} />
								<IconButton id="tb-cc-about" label="About unkernel" icon="info" onClick={() => pick(byId.get("tb-cc-about")!)} />
								<span className="md-qs-gap" data-m-empty="" />
								<IconButton id="tb-cc-settings" label="Settings" icon="settings" keys={byId.get("tb-cc-settings")?.keys} onClick={() => pick(byId.get("tb-cc-settings")!)} />
								<IconButton id="md-qs-power" label="Power menu" icon="power_settings_new" on={power} onClick={() => setPower((p) => !p)} />
							</footer>
							<span className="md-qs-handle" aria-hidden="true" />
						</section>
						<section className="md-notes" aria-label="Notifications" data-m-empty="">
							{errors.length ? errors.slice(-5).reverse().map((e, i) => (
								<button key={`${e.t}-${i}`} type="button" className="md-note" onClick={() => pick({ run: () => openSection("errors") })}>
									<span className="md-note-icon"><Sym name="error" size={20} /></span>
									<span className="md-note-text">
										<span className="md-note-head">System{e.fatal ? " · failure" : ""}</span>
										<span className="md-note-title">{e.title ?? e.kind}</span>
										<span className="md-note-body">{e.message}</span>
									</span>
								</button>
							)) : <p className="md-notes-empty">No notifications</p>}
							<button id={sysApp.id} type="button" className="md-pill" onClick={() => pick(sysApp)}><Sym name="monitor_heart" size={18} />System</button>
						</section>
					</div>
				);
			}}
		</PanelShell>
	);
}
