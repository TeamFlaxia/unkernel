// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The Android theme's status bar (mobile/StatusBar.tsx): the time and the
// boot indicator at the left. At the right, where a phone has its signal and
// battery: the guest machine's resources, the page's own applet items
// (Network, CPU, Memory, Data Disk: their live meters; a press opens the
// applet's panel), restyled small; then, in Quick Settings' button, what else
// the page knows, each only while it holds:
// - the camera's and the microphone's use (media.ts) as Android's green chip;
// - the machine paused (suspended or halted; store.ts phase());
// - VPN while Tailscale runs (store.ts tailscale), Bluetooth on
//   (bluetooth.ts), the sound muted (media.ts);
// - and always a chevron, so the button has a face.
// No battery, signal or Wi-Fi strength: the page knows none of them.
// A pull down on the bar, or a tap on the button, opens the shade
// (Shade.tsx). On a tablet the date follows the time.
import { useBluetooth } from "../../bluetooth.ts";
import { useMedia } from "../../media.ts";
import { phase, useStore } from "../../store.ts";
import { useWm } from "../../wm.ts";
import { StatusBar } from "../mobile/StatusBar.tsx";
import { Sym } from "./icons.tsx";
import { Shade } from "./Shade.tsx";

const opened = (s: string | null) => s !== null && s !== "idle" && s !== "closed";

function Glyphs() {
	const ts = useStore((s) => s.tailscale.state);
	const ph = useStore(phase);
	const m = useMedia();
	const bt = useBluetooth();
	const btOn = !bt.why && !bt.unavailable && bt.running && bt.adapter !== "off";
	const cam = opened(m.cam), mic = opened(m.mic);
	return (
		<span className="m-glyphs">
			{(cam || mic) && <span className="md-privacy">{cam && <Sym name="videocam" size={14} />}{mic && <Sym name="mic" size={14} />}</span>}
			{(ph === "suspended" || ph === "halted") && <Sym name="pause" size={16} />}
			{ts === "running" && <Sym name="vpn_key" size={16} />}
			{btOn && <Sym name="bluetooth" size={16} />}
			{m.sound !== null && m.muted && <Sym name="volume_off" size={16} />}
			<Sym name="expand_more" size={18} className="md-qs-chevron" />
		</span>
	);
}

export function AndroidStatusBar() {
	const compact = useWm((s) => s.compact);
	const date = new Date().toLocaleDateString(undefined, { weekday: "short", month: "short", day: "numeric" });
	return <StatusBar variant="android" glyphs={<Glyphs />} Panel={Shade} wide={compact ? undefined : date} />;
}
