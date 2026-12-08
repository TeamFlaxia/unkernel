// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// Where the Activities overview puts things, after GNOME Shell 50's own
// arithmetic (js/ui/overviewControls.js ControlsManagerLayout, and
// js/ui/workspace.js UnalignedLayoutStrategy: the window picker's rows).
// Values only; no code of GNOME's runs here.

export interface Box { x: number; y: number; w: number; h: number }
/** A window to lay out: its id and its frame in page px (where it is drawn on the page). */
export interface Item { id: string; box: Box }

/** overviewControls.js. */
export const VERTICAL_SPACING_RATIO = 0.02;
export const SMALL_WORKSPACE_RATIO = 0.15;
const THUMBNAILS_SPACING_ADJUSTMENT_TOP = 0.6;
/** workspace.js. */
const WINDOW_PREVIEW_MAXIMUM_SCALE = 0.95;
const LAYOUT_SCALE_WEIGHT = 1;
const LAYOUT_SPACE_WEIGHT = 0.1;
/** windowPreview.js: the app icon's size, how much of it overlaps the preview, the close button's size. */
export const PREVIEW_ICON = 64;
export const ICON_OVERLAP = 0.7;
export const CLOSE_SIZE = 32;
/** workspace.js's spacing between previews, then what each preview's chrome (icon, close button) adds. */
const WINDOW_SPACING = 20;
const OVERSIZE = Math.max(CLOSE_SIZE / 2, PREVIEW_ICON * (1 - ICON_OVERLAP));

/** The search entry's height with its margins (12 + 36 + 6 px: _search.scss). */
export const SEARCH_H = 54;

export interface Frame {
	/** The overview's box: below the panel, to the bottom of the page (or the page's Dock in compact mode). */
	top: number; bottom: number; width: number;
	/** The dash's height with its margin (0: none). */
	dash: number;
	/** The monitor the windows are drawn on (the page). */
	monitor: { w: number; h: number };
}

/** The current workspace's card for a state: the window picker's, or the app grid's small one at the top. */
export function workspaceCard(f: Frame, state: "windows" | "apps"): Box {
	const height = f.bottom - f.top;
	const spacing = Math.round(height * VERTICAL_SPACING_RATIO);
	const box: Box = state === "windows"
		? { x: 0, y: f.top + SEARCH_H + Math.round(spacing * THUMBNAILS_SPACING_ADJUSTMENT_TOP), w: f.width, h: height - f.dash - spacing - SEARCH_H - Math.round(spacing * THUMBNAILS_SPACING_ADJUSTMENT_TOP) }
		: { x: 0, y: f.top + SEARCH_H + spacing, w: f.width, h: Math.round(height * SMALL_WORKSPACE_RATIO) };
	// The workspace keeps the monitor's shape, fitted in the box with the spacing at its sides (workspacesView.js).
	const s = Math.min((box.w - 2 * spacing) / f.monitor.w, box.h / f.monitor.h);
	const w = f.monitor.w * s, h = f.monitor.h * s;
	return { x: box.x + (box.w - w) / 2, y: box.y + (box.h - h) / 2, w, h };
}
export const spacingOf = (f: Frame): number => Math.round((f.bottom - f.top) * VERTICAL_SPACING_RATIO);

interface Row { x: number; y: number; width: number; height: number; fullWidth: number; fullHeight: number; items: Item[]; extra: number }
interface Layout { numRows: number; rows: Row[]; maxColumns: number; gridWidth: number; gridHeight: number; scale: number }

const lerp = (a: number, b: number, t: number) => a + (b - a) * t;

/**
 * The window picker's slots for `items` in `area` (its card, less its padding), in page px. `monitorH` is
 * the monitor's height (a short window gets up to 1.5 times its share, so a small one stays legible).
 */
export function windowSlots(items: Item[], area: Box, monitorH: number): Map<string, Box> {
	const out = new Map<string, Box>();
	if (!items.length || area.w <= 0 || area.h <= 0) return out;
	const spacing = WINDOW_SPACING + OVERSIZE;
	const winScale = (it: Item) => lerp(1.5, 1, Math.min(1, it.box.h / monitorH));
	const center = (it: Item) => ({ x: it.box.x + it.box.w / 2, y: it.box.y + it.box.h / 2 });

	const computeLayout = (numRows: number): Layout => {
		let total = 0;
		for (const it of items) total += it.box.w * winScale(it);
		const ideal = total / numRows;
		const sorted = items.slice().sort((a, b) => center(a).y - center(b).y);
		const rows: Row[] = [];
		let i = 0;
		for (let r = 0; r < numRows; r++) {
			const row: Row = { x: 0, y: 0, width: 0, height: 0, fullWidth: 0, fullHeight: 0, items: [], extra: 1 };
			rows.push(row);
			for (; i < sorted.length; i++) {
				const it = sorted[i]!, s = winScale(it), w = it.box.w * s, h = it.box.h * s;
				row.fullHeight = Math.max(row.fullHeight, h);
				const keep = row.fullWidth + w <= ideal || Math.abs(1 - (row.fullWidth + w) / ideal) < Math.abs(1 - row.fullWidth / ideal);
				if (keep || r === numRows - 1) { row.items.push(it); row.fullWidth += w; }
				else break;
			}
		}
		let gridHeight = 0, maxRow: Row | undefined;
		for (const row of rows) {
			row.items.sort((a, b) => center(a).x - center(b).x);
			if (!maxRow || row.fullWidth > maxRow.fullWidth) maxRow = row;
			gridHeight += row.fullHeight;
		}
		return { numRows, rows, maxColumns: maxRow!.items.length, gridWidth: maxRow!.fullWidth, gridHeight, scale: 1 };
	};
	const scaleAndSpace = (l: Layout): [number, number] => {
		const hs = (l.maxColumns - 1) * spacing, vs = (l.numRows - 1) * spacing;
		const scale = Math.min((area.w - hs) / l.gridWidth, (area.h - vs) / l.gridHeight, WINDOW_PREVIEW_MAXIMUM_SCALE);
		const space = ((l.gridWidth * scale + hs) * (l.gridHeight * scale + vs)) / (area.w * area.h);
		l.scale = scale;
		return [scale, space];
	};
	const better = (oldScale: number, oldSpace: number, scale: number, space: number) => {
		const spacePower = (space - oldSpace) * LAYOUT_SPACE_WEIGHT, scalePower = (scale - oldScale) * LAYOUT_SCALE_WEIGHT;
		if (scale > oldScale && space > oldSpace) return true;
		if (scale > oldScale && space <= oldSpace) return scalePower > spacePower;
		if (scale <= oldScale && space > oldSpace) return spacePower > scalePower;
		return false;
	};

	let best: Layout | null = null, lastCols = -1, lastScale = 0, lastSpace = 0;
	for (let numRows = 1; ; numRows++) {
		const cols = Math.ceil(items.length / numRows);
		if (cols === lastCols) break;
		const l = computeLayout(numRows);
		const [scale, space] = scaleAndSpace(l);
		if (best && !better(lastScale, lastSpace, scale, space)) break;
		best = l; lastCols = cols; lastScale = scale; lastSpace = space;
	}
	const l = best!;
	scaleAndSpace(l);

	// computeWindowSlots(): rows that do not fit shrink again; rows centred; one row centred vertically, more bottom-aligned.
	for (const row of l.rows) {
		row.width = row.fullWidth * l.scale + (row.items.length - 1) * spacing;
		row.height = row.fullHeight * l.scale;
	}
	let heightNoSpacing = 0;
	for (const row of l.rows) heightNoSpacing += row.height;
	const vSpacing = (l.rows.length - 1) * spacing;
	const extraV = Math.min(1, (area.h - vSpacing) / heightNoSpacing);
	let compensation = 0, y = 0;
	for (const row of l.rows) {
		const hSpacing = (row.items.length - 1) * spacing;
		const widthNoSpacing = row.width - hSpacing;
		const extraH = Math.min(1, (area.w - hSpacing) / widthNoSpacing);
		if (extraH < extraV) { row.extra = extraH; compensation += (extraV - extraH) * row.height; }
		else row.extra = extraV;
		row.x = area.x + Math.max(area.w - (widthNoSpacing * row.extra + hSpacing), 0) / 2;
		row.y = area.y + Math.max(area.h - (heightNoSpacing + vSpacing), 0) / 2 + y;
		y += row.height * row.extra + spacing;
	}
	compensation /= 2;
	for (const row of l.rows) {
		const rowY = row.y + compensation, rowH = row.height * row.extra;
		let x = row.x;
		for (const it of row.items) {
			let s = l.scale * winScale(it) * row.extra;
			const cellW = it.box.w * s, cellH = it.box.h * s;
			s = Math.min(s, WINDOW_PREVIEW_MAXIMUM_SCALE);
			const w = it.box.w * s, h = it.box.h * s;
			const cx = Math.floor(x + (cellW - w) / 2);
			const cy = Math.floor(l.rows.length === 1 ? rowY + (rowH - h) / 2 : rowY + rowH - cellH);
			out.set(it.id, { x: cx, y: cy, w, h });
			x += cellW + spacing;
		}
	}
	return out;
}

/** The padding inside a card the previews keep clear of (their icons and captions hang out of them). */
export const cardPadding = (card: Box): number => Math.max(8, Math.round(Math.min(card.w, card.h) * 0.035));
