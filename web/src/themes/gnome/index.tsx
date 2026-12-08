// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The gnome desktop theme (themes/types.ts): GNOME Shell 50 with libadwaita
// 1.9 (NOTICE.md): the top panel (Panel.tsx), the Activities overview with
// its window picker and app grid (Overview.tsx), the dash (Dash.tsx), header
// bars on the windows (HeaderBar.tsx), Adwaita's colours, type, icons and
// default wallpaper, and the page's own parts restyled (theme.css). The
// app grid is the page's launcher, restyled, so the Launcher part stays.
import "./theme.css";
import type { ThemeModule } from "../types.ts";
import { Dash } from "./Dash.tsx";
import { HeaderBar } from "./HeaderBar.tsx";
import { Overview } from "./Overview.tsx";
import { Panel } from "./Panel.tsx";

export const theme: ThemeModule = {
	parts: { TopBar: Panel, Dock: Dash, WindowTitle: HeaderBar, Extras: Overview },
};
