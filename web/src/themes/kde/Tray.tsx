// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The System Tray (Plasma's org.kde.plasma.systemtray): the page's status
// items (components/applets/, the top bar's) as tray icons, 22 px, left to
// right: Errors with their count (#tb-errors, only while there are any),
// the transfers (while one runs), CPU and Memory with their meters, the
// network, sound and media, then the expander arrow (#kde-tray-expander)
// whose popup ("Status and Notifications") has the other items with their
// names (the data disk, the listening servers, the display, Bluetooth, the
// serial ports, USB: those that show something), then the Control Center
// (#tb-status: the machine's state, Settings, System, power; ControlCenter.tsx).
// A click on an item opens its popup above it (ControlCenter.tsx BarPopover,
// the applets' panels: ids and contents as in the top bar); an item hidden
// in the expander opens its popup from the arrow. One popup at a time
// (state.ts); its item is highlighted on the panel's top edge while it is
// open (aria-expanded). A press keeps the keyboard focus where it is.
import type { ComponentType } from "react";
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
import { BarPopover, ControlCenter, type CcClose, type PopoverProps } from "../../components/ControlCenter.tsx";
import { ControlIcon, ErrIcon } from "../../components/icons.tsx";
import { useStore } from "../../store.ts";
import { toggleSection, useFocusedSection } from "../../sysapps.ts";
import { BIcon } from "./icons.tsx";
import { popNow, setPop, togglePop, usePop } from "./state.ts";

interface Applet { id: string; name: string; Item: ComponentType<AppletItemProps>; Panel: ComponentType<PopoverProps> }

/** Shown in the panel, left to right. */
const SHOWN: Applet[] = [
	{ id: "transfers", name: "Transfers", Item: TransfersItem, Panel: TransfersPanel },
	{ id: "cpu", name: "CPU", Item: CpuItem, Panel: CpuPanel },
	{ id: "mem", name: "Memory", Item: MemoryItem, Panel: MemoryPanel },
	{ id: "net", name: "Network", Item: NetworkItem, Panel: NetworkPanel },
	{ id: "media", name: "Audio", Item: MediaItem, Panel: MediaPanel },
];
/** In the expander's popup. */
const HIDDEN: Applet[] = [
	{ id: "disk", name: "Data disk", Item: DiskItem, Panel: DiskPanel },
	{ id: "ports", name: "Servers", Item: PortsItem, Panel: PortsPanel },
	{ id: "display", name: "Display", Item: DisplayItem, Panel: DisplayPanel },
	{ id: "bt", name: "Bluetooth", Item: BluetoothItem, Panel: BluetoothPanel },
	{ id: "serial", name: "Serial ports", Item: SerialItem, Panel: SerialPanel },
	{ id: "usb", name: "USB", Item: UsbItem, Panel: UsbPanel },
];
const EXPANDER = "kde-tray-expander";

/** The popups' controls: a press on one does not close the open popup (its click toggles or switches). */
const onControl = (t: EventTarget | null) => !!(t as Element | null)?.closest?.("[data-pop]");

/** Closed by Esc after a keyboard open: back to its control. */
function closer(anchor: string) {
	return (how: CcClose) => {
		const kb = popNow()?.kb;
		setPop(null);
		if (how === "key" && kb) document.getElementById(anchor)?.focus({ preventScroll: true });
	};
}

export function Tray() {
	const pop = usePop();
	const errors = useStore((s) => s.errors.length);
	const label = useStore((s) => s.label);
	const suspended = useStore((s) => s.suspended);
	const section = useFocusedSection();
	const hiddenOpen = HIDDEN.find((a) => a.id === pop?.view);
	const applet = SHOWN.find((a) => a.id === pop?.view) ?? hiddenOpen;
	const anchor = hiddenOpen ? EXPANDER : applet ? `tb-${applet.id}` : "";
	const ccOn = pop?.view === "cc";
	const trayOn = pop?.view === "tray";
	return (
		<div id="kde-tray" role="group" aria-label="System Tray" className="kde-tray">
			{(errors > 0 || section === "errors") && (
				<button id="tb-errors" type="button" className="tb-btn kde-tray-err" aria-label={`Errors: ${errors}`} aria-pressed={section === "errors"}
					data-tip="Errors" data-tip-sub={`${errors} error${errors === 1 ? "" : "s"}: System, Errors`} onMouseDown={(e) => e.preventDefault()} onClick={() => toggleSection("errors")}>
					<ErrIcon size={16} />{errors > 0 && <span className="kde-tray-count">{errors}</span>}
				</button>
			)}
			{SHOWN.map(({ id, Item }) => <Item key={id} open={pop?.view === id} onToggle={(kb) => togglePop(id, kb)} />)}
			<button id={EXPANDER} type="button" className="tb-btn kde-tray-arrow" data-pop="" aria-label="Show hidden icons" aria-haspopup="dialog"
				aria-expanded={trayOn || !!hiddenOpen} data-tip={trayOn ? undefined : "Show hidden icons"} onMouseDown={(e) => e.preventDefault()}
				onClick={(e) => togglePop(hiddenOpen ? hiddenOpen.id : "tray", e.detail === 0)}>
				<BIcon name="arrowUp" size={16} />
			</button>
			<button id="tb-status" type="button" className={`tb-btn kde-tray-cc ${suspended ? "text-ok!" : ""}`} data-pop="" aria-label={`Control Center: ${label}`}
				aria-haspopup="dialog" aria-expanded={ccOn} aria-controls={ccOn ? "tb-cc" : undefined} data-tip={ccOn ? undefined : "Control Center"} data-tip-sub={label}
				onMouseDown={(e) => e.preventDefault()} onClick={(e) => togglePop("cc", e.detail === 0)}>
				<ControlIcon size={16} /><span id="tb-status-label" className="sr-only">{label}</span>
			</button>
			{ccOn && <ControlCenter anchorId="tb-status" kb={pop.kb} inside={onControl} onClose={closer("tb-status")} />}
			{applet && pop && <applet.Panel key={applet.id} anchorId={anchor} kb={pop.kb} inside={onControl} onClose={closer(anchor)} />}
			{trayOn && (
				<BarPopover id="kde-tray-popup" label="Status and Notifications" width={360} anchorId={EXPANDER} kb={pop.kb} inside={onControl} onClose={closer(EXPANDER)}>
					{() => (
						<>
							<div className="kde-pop-head"><span>Status and Notifications</span></div>
							<div className="kde-tray-grid">
								{HIDDEN.map(({ id, name, Item }) => (
									<div key={id} className="kde-tray-cell">
										<Item open={false} onToggle={(kb) => setPop({ view: id, kb })} />
										<span aria-hidden="true">{name}</span>
									</div>
								))}
							</div>
							<p className="kde-tray-none">No other items</p>
						</>
					)}
				</BarPopover>
			)}
		</div>
	);
}
