// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The iOS theme's status bar (mobile/StatusBar.tsx). Right of the island,
// where a phone has its signal and battery: the guest machine's resources,
// the page's own applet items (Network, CPU, Memory, Data Disk: their live
// meters; a press opens the applet's panel), restyled small; then, in the
// Control Center's button, what else the page knows, each only while it holds:
// - the microphone's and the camera's use (media.ts) as the orange and green
//   dots iOS shows for them;
// - the machine paused (suspended or halted; store.ts phase()); its boot and
//   its failures are the island's (BootSlot) and the errors badge;
// - the sound muted (media.ts), Bluetooth on (bluetooth.ts);
// - and always the Control Center's own glyph, so the button has a face.
// No battery, signal bars or Wi-Fi fan: the page knows none of them.
// On a tablet the date follows the time.
import { useBluetooth } from "../../bluetooth.ts";
import { useMedia } from "../../media.ts";
import { phase, useStore } from "../../store.ts";
import { StatusBar } from "../mobile/StatusBar.tsx";
import { useWm } from "../../wm.ts";
import { ControlCenter } from "./ControlCenter.tsx";
import { CcGlyph, Pause } from "./icons.tsx";

const opened = (s: string | null) => s !== null && s !== "idle" && s !== "closed";

function Glyphs() {
	const ph = useStore(phase);
	const m = useMedia();
	const bt = useBluetooth();
	const btOn = !bt.why && !bt.unavailable && bt.running && bt.adapter !== "off";
	return (
		<span className="m-glyphs">
			{(opened(m.mic) || opened(m.cam)) && <span className="m-privacy" data-kind={opened(m.cam) ? "cam" : "mic"} aria-label={opened(m.cam) ? "Camera in use" : "Microphone in use"} />}
			{(ph === "suspended" || ph === "halted") && <Pause size={13} />}
			{m.sound !== null && m.muted && (
				<svg width="14" height="13" viewBox="0 0 14 13" aria-hidden="true"><path d="M1 4.5h2.5L7 1.5v10l-3.5-3H1Z" fill="currentColor" /><path d="m9 4.5 4 4m0-4-4 4" stroke="currentColor" strokeWidth="1.4" strokeLinecap="round" /></svg>
			)}
			{btOn && <svg width="9" height="14" viewBox="0 0 9 14" aria-hidden="true"><path d="m1 4 6.5 5.5L4.5 12V2l3 2.5L1 10" fill="none" stroke="currentColor" strokeWidth="1.4" strokeLinejoin="round" /></svg>}
			<CcGlyph />
		</span>
	);
}

export function IosStatusBar() {
	const compact = useWm((s) => s.compact);
	const date = new Date().toLocaleDateString(undefined, { weekday: "short", month: "short", day: "numeric" });
	return <StatusBar variant="ios" glyphs={<Glyphs />} Panel={ControlCenter} wide={compact ? undefined : date} />;
}
