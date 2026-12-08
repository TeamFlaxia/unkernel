// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The win2k desktop theme (themes/types.ts): the classic look of the turn
// of the century's desktops ("Windows Classic"), an original re-drawing of
// it (NOTICE.md): grey 3D bevels in the Standard scheme's system colours,
// whatever the page's colour theme (scheme "light": Settings' Theme says so),
// the terminals black as a classic prompt's, 8-point Tahoma metrics
// (theme.css). Its parts:
// - no top bar: the workspace reaches the page's top;
// - the taskbar at the bottom in the Dock's place (Taskbar.tsx: the Start
//   button, Quick Launch, the task buttons, the notification area and the
//   clock, Tray.tsx);
// - the Start menu in the launcher's place (StartMenu.tsx, with Run…);
// - classic captions and frames on the windows, the Terminal windows' tabs
//   as a property sheet's (Caption.tsx);
// - icons on the desktop (DesktopIcons.tsx);
// - the browser's colour for the page (meta theme-color, color-scheme) in
//   this scheme while the theme is shown: the Desktop colour, the face in
//   compact mode; the page's (ui.ts) again once another theme is chosen.
// Compact mode (phones, narrow viewports) has the page's own top bar, Dock,
// launcher and title strips, in the classic colours and bevels.
import "./theme.css";
import { useEffect } from "react";
import { Dock } from "../../components/Dock.tsx";
import { Launchpad } from "../../components/Launcher.tsx";
import { TopBar } from "../../components/TopBar.tsx";
import { useWm } from "../../wm.ts";
import type { ThemeModule } from "../types.ts";
import { Caption } from "./Caption.tsx";
import { DesktopIcons } from "./DesktopIcons.tsx";
import { StartMenu } from "./StartMenu.tsx";
import { Taskbar } from "./Taskbar.tsx";

const useCompact = () => useWm((s) => s.compact);

function Top() {
	return useCompact() ? <TopBar /> : null;
}

function Bottom() {
	return useCompact() ? <Dock /> : <Taskbar />;
}

function Launcher() {
	return useCompact() ? <Launchpad /> : <StartMenu />;
}

const meta = (name: string) => document.querySelector<HTMLMetaElement>(`meta[name="${name}"]`);

/** The browser's colours for the page in this scheme; ui.ts sets them again on a change of the colour theme, so they are put back after it. */
function useMetaColours(compact: boolean) {
	useEffect(() => {
		const root = document.documentElement;
		const set = () => {
			meta("theme-color")?.setAttribute("content", compact ? "#d4d0c8" : "#3a6ea5");
			meta("color-scheme")?.setAttribute("content", "light");
		};
		set();
		const mo = new MutationObserver(set);
		mo.observe(root, { attributes: true, attributeFilter: ["data-theme"] });
		return () => {
			mo.disconnect();
			const light = root.dataset.theme === "light";
			meta("theme-color")?.setAttribute("content", light ? "#ffffff" : "#000000");
			meta("color-scheme")?.setAttribute("content", light ? "light" : "dark");
		};
	}, [compact]);
}

function Extras() {
	const compact = useCompact();
	useMetaColours(compact);
	return <DesktopIcons />;
}

export const theme: ThemeModule = {
	parts: { TopBar: Top, Dock: Bottom, Launcher, WindowTitle: Caption, Extras },
	scheme: "light",
};
