// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The dash (themes/types.ts Dock): the page's Dock (components/Dock.tsx:
// the pins, the running windows, their menus and labels, the group stacks,
// Show Apps), drawn as GNOME's dash (theme.css): only while the overview
// shows (state.ts phase), at the bottom of it, Show Apps last. In compact
// mode it is the page's lower bar, always, as the switcher.
import { Dock } from "../../components/Dock.tsx";
import { useWm } from "../../wm.ts";
import { usePhase } from "./state.ts";

export function Dash() {
	const compact = useWm((s) => s.compact);
	const phase = usePhase();
	return compact || phase !== "closed" ? <Dock /> : null;
}
