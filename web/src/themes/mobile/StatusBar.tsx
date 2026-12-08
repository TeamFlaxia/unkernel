// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The mobile themes' TopBar part (#topbar): a phone's status bar. The time
// at the left; the boot indicator (BootIndicator.tsx BootSlot: until user
// space prints, then nothing) in the middle on iOS (where the camera's
// island is) and after the time on Android; the errors' count (#tb-errors:
// System's Errors); at the right, where a phone has its signal and battery,
// the guest machine's resources: the page's own applet items (`items`, from
// components/applets/: Network, CPU, Memory, Data Disk; their live meters and
// tones, their ids #tb-<id>), a press opening the applet's panel under it;
// then the theme's status icons (`glyphs`) in one button, #tb-status (its
// label #tb-status-label is the machine's state, as the page's), which opens
// the system panel (`Panel`: iOS's Control Center, Android's Quick
// Settings). While that panel is open or pulled the items are left out: it
// has every applet's item itself (one element per id).
// The panel also comes down with the finger: a pull down anywhere on the bar
// (gestures.ts attachPullDown) draws it following the pull (`pull`, px) and
// opens it once released far enough. An applet's panel (components/
// applets/), opened from the system panel, opens under the bar in its place
// (mobile$ `applet`); Esc goes back to the system panel, or to the item when
// it was opened from the bar.
// Over the home screen the bar has no background; over an app it takes the
// app's bar colour (the theme's stylesheet, data-home).
import { useEffect, useRef, useState, type ComponentType, type ReactNode } from "react";
import { BootSlot } from "../../components/BootIndicator.tsx";
import type { CcClose } from "../../components/ControlCenter.tsx";
import { useTick } from "../../hooks.ts";
import { useStore } from "../../store.ts";
import { toggleSection } from "../../sysapps.ts";
import { attachPullDown } from "./gestures.ts";
import { mobile$, openApplet, setOverlay, useHome, useMobile } from "./state.ts";
import { APPLETS } from "./system.tsx";

export interface PanelProps {
	/** Being pulled down: how far (px); null once open (or closing). */
	pull: number | null;
	/** Opened from the keyboard: its first control takes the focus. */
	kb: boolean;
	/** Presses on these do not close it (the status bar's button). */
	inside: (t: EventTarget | null) => boolean;
	onClose: (how: CcClose) => void;
	/** Open applet id's panel in its place. */
	onApplet: (id: string, kb: boolean) => void;
}

/** The time as a phone's status bar shows it: hours and minutes, no day period. */
export function clock(d: Date, opts: Intl.DateTimeFormatOptions = {}): string {
	try {
		return new Intl.DateTimeFormat(undefined, { hour: "numeric", minute: "2-digit", ...opts }).formatToParts(d)
			.filter((p) => p.type !== "dayPeriod").map((p) => p.value).join("").trim();
	} catch { return d.toLocaleTimeString(); }
}

/** The applets the status bars show (the rest are in the system panel). */
export const STATUS_APPLETS = ["net", "cpu", "mem", "disk"];

export function StatusBar({ variant, glyphs, Panel, wide }: {
	variant: "ios" | "android";
	glyphs: ReactNode;
	Panel: ComponentType<PanelProps>;
	/** What the bar adds on a wide viewport (a tablet's date). */
	wide?: ReactNode;
}) {
	useTick(10000);
	const now = new Date();
	const home = useHome();
	const label = useStore((s) => s.label);
	const errors = useStore((s) => s.errors.length);
	const overlay = useMobile((s) => s.overlay);
	const kb = useMobile((s) => s.kb);
	const appletId = useMobile((s) => s.applet);
	const [pull, setPull] = useState<number | null>(null);
	const bar = useRef<HTMLElement>(null);
	/** The open applet's panel came from its item in the bar (Esc goes back to the item), not from the system panel. */
	const fromBar = useRef(false);
	const open = overlay === "panel";

	useEffect(() => {
		const el = bar.current;
		if (!el) return;
		return attachPullDown(el, {
			may: () => mobile$.get().overlay !== "panel",
			follow: (dy) => setPull(dy),
			end: (o) => { setPull(null); if (o) setOverlay("panel"); },
		});
	}, []);

	const inside = (t: EventTarget | null) => !!(t as Element | null)?.closest?.("#tb-status");
	const close = (how: CcClose) => {
		const was = mobile$.get();
		setOverlay(null);
		if (how === "key" && was.kb) document.getElementById("tb-status")?.focus({ preventScroll: true });
	};
	const applet = appletId ? APPLETS.find((a) => a.id === appletId) : undefined;
	const boot = <BootSlot>{null}</BootSlot>;

	return (
		<header ref={bar} id="topbar" aria-label="Status bar" className="m-status" data-variant={variant} data-home={home || undefined}
			data-open={open || pull != null || undefined}>
			<div className="m-st-left">
				<span className="m-clock" aria-label={now.toLocaleString()}>{clock(now)}</span>
				{wide && <span className="m-st-wide">{wide}</span>}
				{variant === "android" && boot}
				{errors > 0 && (
					<button id="tb-errors" type="button" className="m-st-errors" aria-label={`Errors: ${errors}`} title="Errors"
						onMouseDown={(e) => e.preventDefault()} onClick={() => toggleSection("errors")}>
						<span aria-hidden="true">!</span><span>{errors}</span>
					</button>
				)}
			</div>
			{variant === "ios" && <div className="m-st-center">{boot}</div>}
			<div className="m-st-tray">
			{!(open || pull != null) && APPLETS.filter((a) => STATUS_APPLETS.includes(a.id)).map(({ id, Item }) => (
				<Item key={id} open={appletId === id} onToggle={(k) => { fromBar.current = true; openApplet(appletId === id ? null : id, k); }} />
			))}
			<button id="tb-status" type="button" className="m-st-right" title={`${variant === "ios" ? "Control Center" : "Quick Settings"}: ${label}`}
				aria-label={`${variant === "ios" ? "Control Center" : "Quick Settings"}: ${label}`} aria-haspopup="dialog" aria-expanded={open}
				onMouseDown={(e) => e.preventDefault()} onClick={(e) => { if (open) setOverlay(null); else setOverlay("panel", e.detail === 0); }}>
				{glyphs}
				<span id="tb-status-label" className="sr-only">{label}</span>
			</button>
			</div>
			{(open || pull != null) && <Panel pull={open ? null : pull} kb={open && kb} inside={inside} onClose={close} onApplet={(id, k) => { fromBar.current = false; openApplet(id, k); }} />}
			{applet && (
				<applet.Panel key={applet.id} anchorId={STATUS_APPLETS.includes(applet.id) && !open ? `tb-${applet.id}` : "tb-status"} kb={kb} inside={inside}
					onClose={(how) => {
						if (how === "key" && !fromBar.current) return setOverlay("panel", mobile$.get().kb);
						openApplet(null);
						if (how === "key") document.getElementById(`tb-${applet.id}`)?.focus({ preventScroll: true });
					}} />
			)}
		</header>
	);
}
