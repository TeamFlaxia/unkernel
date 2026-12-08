// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The GNOME theme's symbolic icons: Adwaita's own SVGs (assets/icons/,
// adwaita-icon-theme, NOTICE.md), drawn as a CSS mask over the text colour,
// as GTK and St recolour symbolic icons. Vite inlines the small files into
// this module, so they come with the theme's chunk and nothing else.
import type { CSSProperties } from "react";

const files = import.meta.glob<string>("./assets/icons/*-symbolic.svg", { eager: true, query: "?url", import: "default" });
const URLS: Record<string, string> = {};
for (const [path, url] of Object.entries(files)) URLS[path.slice(path.lastIndexOf("/") + 1, -"-symbolic.svg".length)] = url;

/** An Adwaita icon's name, without "-symbolic". */
export type SymName =
	| "view-app-grid" | "system-search" | "system-shutdown" | "system-reboot" | "go-next" | "go-previous"
	| "media-playback-pause" | "media-playback-start" | "view-fullscreen" | "view-restore" | "edit-clear" | "help-about"
	| "list-add" | "open-menu" | "window-close" | "window-maximize" | "window-minimize" | "window-restore" | "pan-end" | "pan-down"
	| "computer" | "network-wired" | "video-display" | "input-keyboard" | "drive-harddisk" | "audio-speakers" | "camera-web"
	| "audio-input-microphone" | "media-removable" | "audio-volume-high" | "audio-volume-muted" | "network-offline" | "network-vpn"
	| "network-wired-disconnected" | "bluetooth-active" | "dialog-error" | "dialog-warning" | "weather-clear-night"
	| "media-playlist-shuffle" | "emblem-system" | "preferences-desktop-wallpaper" | "utilities-terminal" | "text-x-generic"
	| "folder-download" | "applications-system" | "object-select" | "preferences-system-network" | "network-transmit-receive"
	| "notifications-disabled" | "preferences-desktop-keyboard-shortcuts" | "edit-clear-all" | "view-more" | "tab-new";

/** A symbolic icon, `size` px (16 by default, Adwaita's grid), in the text's colour. */
export function Sym({ name, size = 16, className = "", style }: { name: SymName; size?: number; className?: string; style?: CSSProperties }) {
	const url = URLS[name];
	return (
		<span aria-hidden="true" className={`gn-sym ${className}`}
			style={{ width: size, height: size, maskImage: url && `url("${url}")`, WebkitMaskImage: url && `url("${url}")`, ...style }} />
	);
}
