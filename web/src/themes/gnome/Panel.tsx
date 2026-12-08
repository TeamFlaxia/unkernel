// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// GNOME Shell's top panel (themes/types.ts TopBar), as #topbar (focus.ts and
// ControlCenter.tsx find the bar by it): 2.2em high, bold, black (Adwaita
// light: near white), transparent over the overview. Left to right:
// - Activities: the workspace dots (the current one wide, the next, empty,
//   one small and dim), which open and close the overview (state.ts);
//   then, until the boot is over, the page's boot indicator (BootSlot);
// - the clock in the middle ("Dec 2  17:46"), with a dot while there are
//   notifications: the date menu (DateMenu.tsx: the notifications, which
//   are the machine's errors, and the calendar);
// - the system status at the right: the network (wired, a VPN while
//   Tailscale runs, offline without one), the microphone's and the camera's
//   orange privacy icons while the guest uses them, the sound (muted or
//   not), Bluetooth while it is on, the power icon: one button that opens
//   Quick Settings (QuickSettings.tsx), whose applet toggles open the page's
//   applet panels (components/applets/) in its place, under the same button.
// One popover at a time; a press on another panel button switches to it.
// A press on the panel never moves the keyboard focus (the terminal keeps it).
import { useRef, useState, type ReactNode } from "react";
import { BootSlot } from "../../components/BootIndicator.tsx";
import type { CcClose } from "../../components/ControlCenter.tsx";
import { useTick } from "../../hooks.ts";
import { KW } from "../../kw.ts";
import { useMedia } from "../../media.ts";
import { useBluetooth } from "../../bluetooth.ts";
import { useStore } from "../../store.ts";
import { DateMenu, DATE_W } from "./DateMenu.tsx";
import { Sym } from "./icons.tsx";
import { APPLETS, QuickSettings } from "./QuickSettings.tsx";
import { toggleOverview, useOverview } from "./state.ts";

const keepFocus = (e: { preventDefault(): void }) => e.preventDefault();

/** A panel button (gnome-shell _panel.scss .panel-button): a pill that fills on hover and while its menu is open. */
function PanelButton({ id, label, open, pop, onClick, className = "", children }: {
	id: string; label: string; open?: boolean; pop?: "dialog" | "menu"; onClick: (kb: boolean) => void; className?: string; children: ReactNode;
}) {
	return (
		<button id={id} type="button" aria-label={label} title={open ? undefined : label} aria-haspopup={pop} aria-expanded={pop ? !!open : undefined}
			data-pop={pop ? "" : undefined} data-open={open || undefined} className={`gn-panel-btn ${className}`}
			onMouseDown={keepFocus} onClick={(e) => onClick(e.detail === 0)}>
			{children}
		</button>
	);
}

/** The clock as GNOME shows it by default: the month's short name and the day, two spaces, the time. */
function clockText(d: Date): string {
	const day = d.toLocaleDateString(undefined, { month: "short", day: "numeric" });
	const time = d.toLocaleTimeString(undefined, { hour: "numeric", minute: "2-digit" });
	return `${day} ${time}`;
}

const opened = (s: string | null) => s !== null && s !== "idle" && s !== "closed";

/** The status icons, as GNOME's system indicator draws them. */
function StatusIcons() {
	const ts = useStore((s) => s.tailscale.state);
	const m = useMedia();
	const bt = useBluetooth();
	const net = KW.config.net;
	const btOn = !bt.why && !bt.unavailable && bt.running && bt.adapter !== "off";
	return (
		<span className="gn-status-icons">
			{opened(m.mic) && <Sym name="audio-input-microphone" className="gn-privacy" />}
			{opened(m.cam) && <Sym name="camera-web" className="gn-privacy" />}
			{ts === "running" && <Sym name="network-vpn" />}
			<Sym name={net ? "network-wired" : "network-wired-disconnected"} />
			{m.sound !== null && <Sym name={m.muted ? "audio-volume-muted" : "audio-volume-high"} />}
			{btOn && <Sym name="bluetooth-active" />}
			<Sym name="system-shutdown" />
		</span>
	);
}

export function Panel() {
	const view = useOverview();
	const errors = useStore((s) => s.errors.length);
	const label = useStore((s) => s.label);
	useTick(5000);
	const now = new Date();
	/** The open popover: "qs" (Quick Settings), "date", or an applet's id; kb: opened from the keyboard. */
	const [pop, setPop] = useState<{ view: string; kb: boolean } | null>(null);
	const popRef = useRef(pop);
	popRef.current = pop;
	const toggle = (v: string, kb: boolean) => setPop((c) => (c?.view === v ? null : { view: v, kb }));
	/** The panel's buttons that open a popover: a press on one does not close the open one (its click switches). */
	const inside = (t: EventTarget | null) => !!(t as Element | null)?.closest?.("#topbar [data-pop], #gn-qs [data-pop]");
	const anchorOf = (v: string) => (v === "date" ? "gn-clock" : "gn-status");
	const close = (how: CcClose) => {
		const from = popRef.current;
		setPop(null);
		if (how === "key" && from?.kb) document.getElementById(anchorOf(from.view))?.focus({ preventScroll: true });
	};
	const applet = pop && pop.view !== "qs" && pop.view !== "date" ? APPLETS.find((a) => a.id === pop.view) : undefined;
	const overview = view !== "closed";

	return (
		<header id="topbar" aria-label="Top bar" className="gn-panel" data-overview={overview || undefined}>
			<div className="gn-panel-left">
				<PanelButton id="gn-activities" label="Activities" onClick={() => toggleOverview()} className="gn-activities" open={overview}>
					<span className="gn-ws-dots" aria-hidden="true"><i data-active="" /><i /></span>
				</PanelButton>
				<BootSlot>{null}</BootSlot>
			</div>
			<div className="gn-panel-center">
				<PanelButton id="gn-clock" label={`${now.toLocaleString()}${errors ? `, ${errors} notification${errors > 1 ? "s" : ""}` : ""}`} pop="dialog"
					open={pop?.view === "date"} onClick={(kb) => toggle("date", kb)} className="gn-clock">
					{errors > 0 && <span className="gn-message-dot" aria-hidden="true" />}
					<span className="gn-clock-text">{clockText(now)}</span>
				</PanelButton>
				<span id="gn-date-anchor" aria-hidden="true" style={{ width: DATE_W }} />
			</div>
			<div className="gn-panel-right">
				<PanelButton id="gn-status" label={`System: ${label}`} pop="dialog" open={!!pop && pop.view !== "date"} onClick={(kb) => toggle("qs", kb)} className="gn-status">
					<StatusIcons />
				</PanelButton>
			</div>
			{pop?.view === "date" && <DateMenu anchorId="gn-date-anchor" kb={pop.kb} inside={inside} onClose={close} />}
			{pop?.view === "qs" && <QuickSettings anchorId="gn-status" kb={pop.kb} inside={inside} onClose={close} onApplet={(id, kb) => setPop({ view: id, kb })} />}
			{applet && pop && <applet.Panel key={applet.id} anchorId="gn-status" kb={pop.kb} inside={inside} onClose={close} />}
		</header>
	);
}
