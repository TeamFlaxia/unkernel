// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The taskbar's notification area: a sunken box at its right end holding the
// page's status items (components/applets/, the top bar's: ids and panels as
// there) as tray icons, left to right: the boot indicator until the boot is
// over (BootIndicator.tsx: its ring and step), Errors with their count (#tb-errors,
// only while there are any), the transfers, CPU and Memory with their
// meters, the data disk, the network, the listening servers, the display,
// sound and media, Bluetooth, the serial ports, USB (each only while it has
// something to show), then the machine (#tb-status: a computer whose screen
// light has the machine's state; the Control Center: the state, Settings,
// System, the log, power; ControlCenter.tsx) and the clock (the time; the
// long date in its tooltip). A click on an icon opens its panel above it
// (ControlCenter.tsx BarPopover); one at a time; a second click closes it,
// Esc after a keyboard open gives the focus back to its icon. A press keeps
// the keyboard focus where it is.
import { useEffect, useState, type ComponentType } from "react";
import type { AppletItemProps } from "../../components/applets/Applet.tsx";
import { BootSlot } from "../../components/BootIndicator.tsx";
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
import { ControlCenter, type CcClose, type PopoverProps } from "../../components/ControlCenter.tsx";
import { ErrIcon } from "../../components/icons.tsx";
import { useStore } from "../../store.ts";
import { toggleSection, useFocusedSection } from "../../sysapps.ts";
import { Glyph } from "./icons.tsx";

interface Applet { id: string; Item: ComponentType<AppletItemProps>; Panel: ComponentType<PopoverProps> }

const APPLETS: Applet[] = [
	{ id: "transfers", Item: TransfersItem, Panel: TransfersPanel },
	{ id: "cpu", Item: CpuItem, Panel: CpuPanel },
	{ id: "mem", Item: MemoryItem, Panel: MemoryPanel },
	{ id: "disk", Item: DiskItem, Panel: DiskPanel },
	{ id: "net", Item: NetworkItem, Panel: NetworkPanel },
	{ id: "ports", Item: PortsItem, Panel: PortsPanel },
	{ id: "display", Item: DisplayItem, Panel: DisplayPanel },
	{ id: "media", Item: MediaItem, Panel: MediaPanel },
	{ id: "bt", Item: BluetoothItem, Panel: BluetoothPanel },
	{ id: "serial", Item: SerialItem, Panel: SerialPanel },
	{ id: "usb", Item: UsbItem, Panel: UsbPanel },
];
const CC = "cc";

/** The tray's controls that open a panel: a press on one does not close the open one (its click toggles or switches). */
const onControl = (t: EventTarget | null) => !!(t as Element | null)?.closest?.("[data-pop]");

/** Now, again at each minute's start. */
function useMinute(): Date {
	const [now, setNow] = useState(() => new Date());
	useEffect(() => {
		let t: ReturnType<typeof setTimeout>;
		const next = () => { const d = new Date(); setNow(d); t = setTimeout(next, 60_000 - (d.getSeconds() * 1000 + d.getMilliseconds()) + 50); };
		const d = new Date();
		t = setTimeout(next, 60_000 - (d.getSeconds() * 1000 + d.getMilliseconds()) + 50);
		return () => clearTimeout(t);
	}, []);
	return now;
}

function Clock() {
	const now = useMinute();
	const time = now.toLocaleTimeString(undefined, { hour: "numeric", minute: "2-digit" });
	const long = now.toLocaleDateString(undefined, { weekday: "long", day: "numeric", month: "long", year: "numeric" });
	return <span id="w2k-clock" className="w2k-clock" role="timer" aria-label={`${time}, ${long}`} data-tip={long}>{time}</span>;
}

export function Tray() {
	const [pop, setPop] = useState<{ view: string; kb: boolean } | null>(null);
	const errors = useStore((s) => s.errors.length);
	const label = useStore((s) => s.label);
	const section = useFocusedSection();
	const toggle = (view: string, kb: boolean) => setPop((p) => (p?.view === view ? null : { view, kb }));
	const anchor = (view: string) => (view === CC ? "tb-status" : `tb-${view}`);
	// An applet's icon that goes while its panel is open (the data disk or a device gone): the panel goes too.
	const view = pop?.view;
	useEffect(() => {
		if (!view || view === CC) return;
		const tray = document.getElementById("w2k-tray");
		if (!tray) return;
		const check = () => { if (!document.getElementById(anchor(view))) setPop((p) => (p?.view === view ? null : p)); };
		const mo = new MutationObserver(check);
		mo.observe(tray, { childList: true, subtree: true });
		return () => mo.disconnect();
	}, [view]);
	const close = (how: CcClose) => {
		const p = pop;
		setPop(null);
		if (how === "key" && p?.kb) document.getElementById(anchor(p.view))?.focus({ preventScroll: true });
	};
	const applet = pop && pop.view !== CC ? APPLETS.find((a) => a.id === pop.view) : undefined;
	return (
		<div id="w2k-tray" role="group" aria-label="Notification area" className="w2k-tray">
			<BootSlot>{null}</BootSlot>
			{(errors > 0 || section === "errors") && (
				<button id="tb-errors" type="button" className="tb-btn w2k-tray-err" aria-label={`Errors: ${errors}`} aria-pressed={section === "errors"}
					data-tip="Errors" data-tip-sub={`${errors} error${errors === 1 ? "" : "s"}: System, Errors`} onMouseDown={(e) => e.preventDefault()} onClick={() => toggleSection("errors")}>
					<ErrIcon size={16} />{errors > 0 && <span className="w2k-tray-count">{errors}</span>}
				</button>
			)}
			{APPLETS.map(({ id, Item }) => <Item key={id} open={pop?.view === id} onToggle={(kb) => toggle(id, kb)} />)}
			<button id="tb-status" type="button" className="tb-btn w2k-tray-cc" data-pop="" aria-label={`Control Center: ${label}`} aria-haspopup="dialog"
				aria-expanded={pop?.view === CC} aria-controls={pop?.view === CC ? "tb-cc" : undefined} data-tip={pop?.view === CC ? undefined : "Control Center"} data-tip-sub={label}
				onMouseDown={(e) => e.preventDefault()} onClick={(e) => toggle(CC, e.detail === 0)}>
				<Glyph name="computer16" size={16} /><span id="tb-status-label" className="sr-only">{label}</span>
			</button>
			<Clock />
			{pop?.view === CC && <ControlCenter anchorId="tb-status" kb={pop.kb} inside={onControl} onClose={close} />}
			{applet && pop && <applet.Panel key={applet.id} anchorId={anchor(applet.id)} kb={pop.kb} inside={onControl} onClose={close} />}
		</div>
	);
}
