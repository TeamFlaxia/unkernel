// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The KDE Plasma desktop theme (themes/types.ts): Plasma 6's default
// desktop in Breeze, light or dark after the colour theme (theme.css: the
// Breeze colour schemes, Noto Sans, the Plasma style's surfaces, Breeze's
// window decorations, the Next wallpaper). Its parts:
// - no top bar: the workspace reaches the page's top;
// - the panel at the bottom in the Dock's place (Panel.tsx: Kickoff's
//   button, the Task Manager, the System Tray, the clock, Peek at Desktop);
// - Kickoff in the launcher's place (Kickoff.tsx);
// - Breeze's title bar (Titlebar.tsx).
// Compact mode (phones, narrow viewports) has the page's own top bar, Dock,
// launcher and title strips, in Breeze's colours and font.
import "./theme.css";
import { Dock } from "../../components/Dock.tsx";
import { Launchpad } from "../../components/Launcher.tsx";
import { TopBar } from "../../components/TopBar.tsx";
import { useWm } from "../../wm.ts";
import type { ThemeModule } from "../types.ts";
import { Kickoff } from "./Kickoff.tsx";
import { Panel } from "./Panel.tsx";
import { BreezeTitle } from "./Titlebar.tsx";

const useCompact = () => useWm((s) => s.compact);

function Top() {
	return useCompact() ? <TopBar /> : null;
}

function Bottom() {
	return useCompact() ? <Dock /> : <Panel />;
}

function Launcher() {
	return useCompact() ? <Launchpad /> : <Kickoff />;
}

export const theme: ThemeModule = {
	parts: { TopBar: Top, Dock: Bottom, Launcher, WindowTitle: BreezeTitle },
};
