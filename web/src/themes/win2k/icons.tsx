// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The classic theme's icons, drawn here as pixel art (nothing of Microsoft's:
// NOTICE.md): SVGs on a 16- or 32-unit grid of whole-pixel rectangles,
// rendered crisp (shape-rendering crispEdges) at their size or a whole
// multiple of it. The caption buttons' glyphs, the menu's arrow, the
// check box's tick and the radio's dot are in theme.css as data URIs.
// - Glyph: a named icon (the Start button's mark, the Start menu's items,
//   the desktop's icons, the tray's machine, Quick Launch's Show Desktop).
// - AppIcon / DefIcon: an app's own icon in the classic manner: its colours
//   as a square tile with a dark 1 px edge under its glyph (the page's app
//   icons: apps/, components/icons.tsx), else the chrome's stroke icon.
import type { ReactNode } from "react";
import type { AppIcon as AppIconT, AppMeta } from "../../apps/types.ts";
import { AppGlyph, MetaIcon } from "../../components/icons.tsx";

/** A rectangle as path data (whole units). */
const r = (x: number, y: number, w: number, h: number) => `M${x} ${y}h${w}v${h}h${-w}z`;
/** Several rectangles. */
const rs = (...q: [number, number, number, number][]) => q.map((a) => r(...a)).join("");

type Layer = [fill: string, d: string];
interface Art { grid: 16 | 32; layers: Layer[]; extra?: ReactNode }

const K = "#000", W = "#fff", G = "#808080", S = "#c0c0c0", F = "#d4d0c8", N = "#0a246a", T = "#008080";

/** The page's mark (a prompt on a black tile), redrawn on the pixel grid. */
const MARK: Art = {
	grid: 16,
	layers: [
		["#3a3a3a", rs([2, 0, 12, 16], [0, 2, 16, 12], [1, 1, 14, 14])],
		[K, rs([2, 1, 12, 14], [1, 2, 14, 12])],
		["#ededed", rs([4, 4, 2, 1], [5, 5, 2, 1], [6, 6, 2, 1], [7, 7, 2, 1], [6, 8, 2, 1], [5, 9, 2, 1], [4, 10, 2, 1], [9, 10, 4, 2])],
	],
};

const FOLDER16: Art = {
	grid: 16,
	layers: [
		["#806000", rs([1, 2, 6, 2], [0, 3, 1, 11], [1, 14, 14, 1], [15, 4, 1, 10], [7, 3, 8, 1])],
		["#e0b000", rs([1, 3, 6, 1])],
		["#ffe680", rs([1, 4, 14, 1], [1, 5, 1, 9])],
		["#ffd23c", rs([2, 5, 13, 9])],
		["#c89800", rs([2, 13, 13, 1], [14, 5, 1, 8])],
	],
};

const FOLDER32: Art = {
	grid: 32,
	layers: [
		["#806000", rs([3, 5, 11, 1], [2, 6, 1, 21], [3, 27, 25, 1], [28, 9, 1, 18], [14, 6, 1, 2], [15, 8, 13, 1])],
		["#e0b000", rs([3, 6, 11, 3])],
		["#ffe680", rs([3, 9, 25, 1], [3, 10, 1, 17])],
		["#ffd23c", rs([4, 10, 24, 17])],
		["#c89800", rs([4, 26, 24, 1], [27, 10, 1, 16])],
	],
};

/** Programs: a folder with a small window on it. */
const PROGRAMS32: Art = {
	grid: 32,
	layers: [
		...FOLDER32.layers,
		[K, rs([13, 13, 17, 1], [13, 14, 1, 14], [13, 28, 17, 1], [29, 14, 1, 14])],
		[N, rs([14, 14, 15, 3])],
		[W, rs([14, 17, 15, 11], [26, 15, 2, 1])],
		[S, rs([16, 19, 11, 1], [16, 21, 9, 1], [16, 23, 10, 1], [16, 25, 7, 1])],
	],
};

/** A window frame on the 32 grid: its title bar in navy, its body `body`. */
const frame32 = (x: number, y: number, w: number, h: number, body: string): Layer[] => [
	[K, rs([x, y, w, 1], [x, y + 1, 1, h - 1], [x + 1, y + h - 1, w - 1, 1], [x + w - 1, y + 1, 1, h - 2])],
	[F, rs([x + 1, y + 1, w - 2, h - 2])],
	[N, rs([x + 2, y + 2, w - 4, 3])],
	[W, rs([x + w - 5, y + 3, 2, 1])],
	[body, rs([x + 2, y + 6, w - 4, h - 8])],
];

/** Settings: a panel with three sliders. */
const SETTINGS32: Art = {
	grid: 32,
	layers: [
		...frame32(3, 4, 26, 24, F),
		[G, rs([7, 13, 18, 1], [7, 18, 18, 1], [7, 23, 18, 1])],
		[W, rs([7, 14, 18, 1], [7, 19, 18, 1], [7, 24, 18, 1])],
		[K, rs([11, 11, 3, 5], [19, 16, 3, 5], [14, 21, 3, 5])],
		["#2a6fd6", rs([12, 12, 1, 3], [20, 17, 1, 3], [15, 22, 1, 3])],
	],
};

/** Search: a sheet under a magnifier. */
const SEARCH32: Art = {
	grid: 32,
	layers: [
		[G, rs([4, 3, 17, 1], [4, 4, 1, 23], [5, 26, 16, 1], [20, 4, 1, 22])],
		[W, rs([5, 4, 15, 22])],
		[S, rs([7, 7, 10, 1], [7, 10, 11, 1], [7, 13, 9, 1], [7, 16, 6, 1], [7, 19, 5, 1])],
		[K, rs([22, 22, 3, 2], [24, 24, 3, 2], [26, 26, 3, 2], [27, 28, 3, 2])],
	],
	extra: <circle cx="17" cy="17" r="6" fill="#a6caf0" fillOpacity=".55" stroke="#000" strokeWidth="2" shapeRendering="auto" />,
};

/** Help: a blue book with a yellow question mark. */
const BOOK32: Art = {
	grid: 32,
	layers: [
		[K, rs([6, 3, 21, 1], [5, 4, 1, 24], [6, 28, 21, 1], [27, 4, 1, 24])],
		["#1c4fa0", rs([6, 4, 18, 22])],
		["#3a74d0", rs([6, 4, 2, 22])],
		[W, rs([24, 5, 3, 22], [7, 26, 17, 2])],
		[S, rs([25, 6, 1, 20], [8, 27, 16, 1])],
		["#ffe000", rs([12, 8, 6, 2], [11, 10, 2, 2], [17, 10, 2, 3], [15, 13, 3, 2], [14, 15, 2, 3], [14, 20, 2, 2])],
	],
};

/** Run: a window with a prompt. */
const RUN32: Art = {
	grid: 32,
	layers: [
		...frame32(2, 5, 28, 22, K),
		["#c0c0c0", rs([7, 13, 2, 1], [8, 14, 2, 1], [9, 15, 2, 1], [10, 16, 2, 1], [9, 17, 2, 1], [8, 18, 2, 1], [7, 19, 2, 1], [13, 19, 6, 2])],
	],
};

/** The terminal: a black window with a prompt (the desktop's Terminal). */
const TERMINAL32: Art = {
	grid: 32,
	layers: [
		...frame32(2, 4, 28, 24, K),
		[W, rs([6, 12, 2, 1], [7, 13, 2, 1], [8, 14, 2, 1], [9, 15, 2, 1], [8, 16, 2, 1], [7, 17, 2, 1], [6, 18, 2, 1], [12, 18, 6, 2])],
	],
};

/** The machine: a monitor on its base, a teal screen (System, the tray's machine state). */
const COMPUTER32: Art = {
	grid: 32,
	layers: [
		[K, rs([4, 2, 24, 1], [3, 3, 1, 18], [4, 21, 24, 1], [28, 3, 1, 18], [10, 25, 12, 1], [8, 26, 1, 3], [9, 29, 15, 1], [24, 26, 1, 3])],
		[F, rs([4, 3, 24, 18], [12, 22, 8, 3], [9, 26, 15, 3])],
		[W, rs([4, 3, 23, 1], [4, 4, 1, 16], [9, 26, 14, 1])],
		[G, rs([7, 6, 18, 1], [7, 7, 1, 11], [12, 22, 1, 3], [20, 22, 1, 3], [9, 28, 15, 1])],
		[T, rs([8, 7, 17, 11])],
		["#40c0c0", rs([10, 9, 5, 1], [10, 11, 3, 1])],
		["#00c000", rs([22, 18, 2, 1])],
	],
};

const COMPUTER16: Art = {
	grid: 16,
	layers: [
		[K, rs([1, 1, 14, 1], [1, 2, 1, 9], [1, 11, 14, 1], [14, 2, 1, 9], [3, 14, 10, 1])],
		[F, rs([2, 2, 12, 9], [6, 12, 4, 1], [3, 13, 10, 1])],
		[G, rs([3, 3, 10, 1], [3, 4, 1, 6])],
		[T, rs([4, 4, 9, 6])],
		["var(--w-led, #00c000)", rs([11, 10, 2, 1])],
	],
};

/** Show Desktop: the desktop's colour in a frame, a small window on it. */
const DESKTOP16: Art = {
	grid: 16,
	layers: [
		[K, rs([0, 2, 16, 1], [0, 3, 1, 10], [0, 13, 16, 1], [15, 3, 1, 10])],
		["#3a6ea5", rs([1, 3, 14, 10])],
		[W, rs([3, 5, 2, 2], [3, 9, 2, 2])],
		[K, rs([8, 6, 6, 1], [8, 7, 1, 5], [8, 11, 6, 1], [13, 7, 1, 4])],
		[F, rs([9, 7, 4, 4])],
		[N, rs([9, 7, 4, 1])],
	],
};

/** Suspend: a yellow crescent moon. */
const MOON32: Art = {
	grid: 32,
	layers: [],
	extra: <path d="M20 4a12 12 0 1 0 8 19A10 10 0 0 1 20 4Z" fill="#ffe000" stroke="#806000" strokeWidth="1.5" shapeRendering="auto" />,
};

/** Resume: a green play triangle. */
const PLAY32: Art = {
	grid: 32,
	layers: [],
	extra: <path d="M9 5v22l17-11Z" fill="#00a000" stroke="#004000" strokeWidth="1.5" strokeLinejoin="round" shapeRendering="auto" />,
};

/** Reboot: a green circular arrow. */
const REBOOT32: Art = {
	grid: 32,
	layers: [],
	extra: <>
		<path d="M24.5 11.5A10 10 0 1 0 26 17" fill="none" stroke="#004000" strokeWidth="5" shapeRendering="auto" />
		<path d="M24.5 11.5A10 10 0 1 0 26 17" fill="none" stroke="#00b000" strokeWidth="3" shapeRendering="auto" />
		<path d="M19 11h9V2Z" fill="#00b000" stroke="#004000" strokeWidth="1" strokeLinejoin="round" shapeRendering="auto" />
	</>,
};

/** Leave safe mode: stacked layers. */
const LAYERS32: Art = {
	grid: 32,
	layers: [],
	extra: <g stroke="#000" strokeWidth="1.2" strokeLinejoin="round" shapeRendering="auto">
		<path d="M16 19 3 13l13-6 13 6Z" fill="#a6caf0" transform="translate(0 8)" />
		<path d="M16 19 3 13l13-6 13 6Z" fill="#3a6ea5" transform="translate(0 3)" />
		<path d="M16 19 3 13l13-6 13 6Z" fill="#0a246a" transform="translate(0 -2)" />
	</g>,
};

export const ART = {
	mark: MARK, folder: FOLDER16, folder32: FOLDER32, programs: PROGRAMS32, settings: SETTINGS32, search: SEARCH32, help: BOOK32, run: RUN32,
	terminal: TERMINAL32, computer: COMPUTER32, computer16: COMPUTER16, desktop: DESKTOP16, suspend: MOON32, resume: PLAY32, reboot: REBOOT32,
	layers: LAYERS32,
} satisfies Record<string, Art>;
export type GlyphName = keyof typeof ART;

/** Icon `name` drawn `size` px (a whole multiple or fraction of its grid keeps it crisp). */
export function Glyph({ name, size, className = "" }: { name: GlyphName; size: number; className?: string }) {
	const a: Art = ART[name];
	return (
		<svg aria-hidden="true" width={size} height={size} viewBox={`0 0 ${a.grid} ${a.grid}`} shapeRendering="crispEdges" className={`w2k-glyph ${className}`}>
			{a.layers.map(([fill, d], i) => <path key={i} fill={fill} d={d} />)}
			{a.extra}
		</svg>
	);
}

/**
 * An app's icon, `size` px: its colours as a square tile (a dark 1 px edge,
 * a light inner one) under its glyph, else the chrome's icon in the text's
 * colour (a stroke icon, an image, the title's letter).
 */
export function AppIcon({ meta, size }: { meta: AppMeta; size: number }) {
	const c = meta.colors;
	if (!c) return <span aria-hidden="true" className="w2k-appicon w2k-appicon-bare" style={{ width: size, height: size }}><MetaIcon meta={meta} size={Math.round(size * 0.85)} /></span>;
	return (
		<span aria-hidden="true" className="w2k-appicon" style={{ width: size, height: size, backgroundImage: `linear-gradient(135deg, ${c[0]}, ${c[1]})` }}>
			<MetaIcon meta={meta} size={Math.round(size * 0.7)} />
		</span>
	);
}

/** An app's or group's icon from its definition (the Start menu, Quick Launch): its colours (a neutral grey without) under its glyph. */
export function DefIcon({ icon, colors, title, size }: { icon?: string | AppIconT; colors?: [string, string]; title: string; size: number }) {
	const c = colors ?? ["#6b6b6b", "#303030"];
	const g = icon ?? title[0]!.toUpperCase();
	return (
		<span aria-hidden="true" className="w2k-appicon" style={{ width: size, height: size, backgroundImage: `linear-gradient(135deg, ${c[0]}, ${c[1]})`, fontSize: Math.round(size * 0.62) }}>
			<AppGlyph icon={g} className="size-[72%]" textClassName="leading-none font-bold" />
		</span>
	);
}
