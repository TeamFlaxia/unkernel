// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// Breeze's symbolic icons (assets/icons/, breeze-icons: NOTICE.md), drawn in
// currentColor: each SVG is the mask of a span filled with the text's
// colour, as Plasma recolours a symbolic icon to its ColorScheme-Text. The
// files are Vite assets of this theme's chunk, loaded with it. Also the
// app icons the panel and Kickoff draw (AppIcon): an app's own colours as a
// rounded square under its glyph, else the chrome's stroke icon.
import type { CSSProperties } from "react";
import type { AppIcon as AppIconT, AppMeta } from "../../apps/types.ts";
import { AppGlyph, MetaIcon } from "../../components/icons.tsx";
import allApps from "./assets/icons/applications-all-symbolic.svg";
import development from "./assets/icons/applications-development-symbolic.svg";
import games from "./assets/icons/applications-games-symbolic.svg";
import graphics from "./assets/icons/applications-graphics-symbolic.svg";
import internet from "./assets/icons/applications-internet-symbolic.svg";
import multimedia from "./assets/icons/applications-multimedia-symbolic.svg";
import other from "./assets/icons/applications-other-symbolic.svg";
import science from "./assets/icons/applications-science-symbolic.svg";
import system from "./assets/icons/applications-system-symbolic.svg";
import utilities from "./assets/icons/applications-utilities-symbolic.svg";
import arrowUp from "./assets/icons/arrow-up-symbolic.svg";
import bookmarks from "./assets/icons/bookmarks-symbolic.svg";
import compass from "./assets/icons/compass-symbolic.svg";
import computer from "./assets/icons/computer-symbolic.svg";
import configure from "./assets/icons/configure-symbolic.svg";
import goPrevious from "./assets/icons/go-previous-symbolic.svg";
import helpAbout from "./assets/icons/help-about-symbolic.svg";
import server from "./assets/icons/network-server-symbolic.svg";
import search from "./assets/icons/search-symbolic.svg";
import startHere from "./assets/icons/start-here-kde-symbolic.svg";
import reboot from "./assets/icons/system-reboot-symbolic.svg";
import suspend from "./assets/icons/system-suspend-symbolic.svg";
import tabNew from "./assets/icons/tab-new-symbolic.svg";
import userDesktop from "./assets/icons/user-desktop-symbolic.svg";
import terminal from "./assets/icons/utilities-terminal-symbolic.svg";
import pinIcon from "./assets/icons/window-pin-symbolic.svg";

export const ICONS = {
	allApps, development, games, graphics, internet, multimedia, other, science, system, utilities, arrowUp, bookmarks, compass,
	computer, configure, goPrevious, helpAbout, server, search, startHere, reboot, suspend, userDesktop, terminal, pin: pinIcon, tabNew,
} as const;
export type IconName = keyof typeof ICONS;

/** A Breeze symbolic icon, `size` px, in currentColor. */
export function BIcon({ name, size = 16, className = "" }: { name: IconName; size?: number; className?: string }) {
	const url = `url("${ICONS[name]}")`;
	const style: CSSProperties = { width: size, height: size, maskImage: url, WebkitMaskImage: url };
	return <span aria-hidden="true" className={`kde-icon ${className}`} style={style} />;
}

/** Kickoff's category icons by launcher group (apps/index.ts GROUPS). */
export const GROUP_ICON: Record<string, IconName> = {
	system: "system", agents: "science", tools: "utilities", runtimes: "development", servers: "server", linux: "terminal",
	browsers: "internet", desktop: "computer", games: "games", media: "multimedia", gl: "graphics",
};

/**
 * An app's icon at `size` px: its own colours as a rounded square under its
 * glyph (as the launcher's tile, smaller), else the chrome's icon in the
 * text's colour (a stroke icon, an image, the title's letter).
 */
export function AppIcon({ meta, size }: { meta: AppMeta; size: number }) {
	const c = meta.colors;
	if (!c) return <span aria-hidden="true" className="kde-appicon kde-appicon-bare" style={{ width: size, height: size }}><MetaIcon meta={meta} size={Math.round(size * 0.75)} /></span>;
	return (
		<span aria-hidden="true" className="kde-appicon" style={{ width: size, height: size, backgroundImage: `linear-gradient(135deg, ${c[0]}, ${c[1]})` }}>
			<MetaIcon meta={meta} size={Math.round(size * 0.6)} />
		</span>
	);
}

/** An app's icon from its definition (Kickoff): its colours (a neutral grey without) under its glyph or pictogram. */
export function DefIcon({ icon, colors, title, size }: { icon?: string | AppIconT; colors?: [string, string]; title: string; size: number }) {
	const c = colors ?? ["#5d6670", "#31363b"];
	const g = icon ?? title[0]!.toUpperCase();
	return (
		<span aria-hidden="true" className="kde-appicon" style={{ width: size, height: size, backgroundImage: `linear-gradient(135deg, ${c[0]}, ${c[1]})`, fontSize: Math.round(size * 0.5) }}>
			<AppGlyph icon={g} className="size-[60%]" textClassName="leading-none font-semibold" />
		</span>
	);
}
