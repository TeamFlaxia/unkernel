// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The Android theme's icons: Material Symbols (Rounded, weight 400, not
// filled, 24 px; assets/symbols/, copied unmodified: NOTICE.md), drawn as CSS
// masks in the text colour, so they take the colour roles of where they are.
// The files are bundled by Vite with the theme and load only with it.
import type { CSSProperties } from "react";

const files = import.meta.glob<string>("./assets/symbols/*.svg", { eager: true, query: "?url", import: "default" });
const URLS: Record<string, string> = {};
for (const [path, url] of Object.entries(files)) URLS[path.slice(path.lastIndexOf("/") + 1, -".svg".length)] = url;

export type SymName =
	| "vpn_key" | "bluetooth" | "volume_off" | "mic" | "videocam" | "dark_mode" | "fullscreen" | "wallpaper" | "desktop_windows"
	| "settings" | "monitor_heart" | "article" | "keyboard" | "info" | "power_settings_new" | "restart_alt" | "pause" | "play_arrow" | "lock"
	| "arrow_back" | "close" | "add" | "more_vert" | "minimize" | "open_in_full" | "filter_none" | "search" | "error" | "expand_more";

export function Sym({ name, size = 24, className = "" }: { name: SymName; size?: number; className?: string }) {
	return <span aria-hidden="true" className={`md-sym ${className}`} style={{ "--sym": `url("${URLS[name]}")`, "--sym-size": `${size}px` } as CSSProperties} />;
}
