// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The iOS theme's icons: drawn for this theme (NOTICE.md), as simple
// strokes and shapes on a 24 px grid in currentColor, in the manner of a
// phone's line icons; none is taken from any vendor's symbol set. The page's
// own icons (components/icons.tsx) fill in where they already fit.
import type { ReactNode } from "react";

const Svg = ({ size = 20, fill = false, children }: { size?: number; fill?: boolean; children: ReactNode }) => (
	<svg width={size} height={size} viewBox="0 0 24 24" aria-hidden="true" fill={fill ? "currentColor" : "none"} stroke={fill ? "none" : "currentColor"}
		strokeWidth={2} strokeLinecap="round" strokeLinejoin="round">{children}</svg>
);
type P = { size?: number };

export const ChevronLeft = (p: P) => <Svg {...p}><path d="M15 4.5 7.5 12l7.5 7.5" /></Svg>;
export const ChevronRight = (p: P) => <Svg {...p}><path d="m9 4.5 7.5 7.5L9 19.5" /></Svg>;
export const XMark = (p: P) => <Svg {...p}><path d="M6.5 6.5l11 11M17.5 6.5l-11 11" /></Svg>;
export const Plus = (p: P) => <Svg {...p}><path d="M12 5v14M5 12h14" /></Svg>;
export const Ellipsis = (p: P) => <Svg {...p} fill><circle cx="5.5" cy="12" r="1.9" /><circle cx="12" cy="12" r="1.9" /><circle cx="18.5" cy="12" r="1.9" /></Svg>;
export const Search = (p: P) => <Svg {...p}><circle cx="10.5" cy="10.5" r="6.5" /><path d="m15.5 15.5 5 5" /></Svg>;
export const Moon = (p: P) => <Svg {...p} fill><path d="M20.3 14.6A8.6 8.6 0 0 1 9.4 3.7 8.8 8.8 0 1 0 20.3 14.6Z" /></Svg>;
export const Expand = (p: P) => <Svg {...p}><path d="M4 9V4h5M20 9V4h-5M4 15v5h5M20 15v5h-5" /></Svg>;
export const Picture = (p: P) => <Svg {...p}><rect x="3" y="4.5" width="18" height="15" rx="3" /><path d="m3.5 17 5-5 4 4 2.5-2.5 5.5 5" /><circle cx="15.5" cy="9" r="1.6" /></Svg>;
export const Screen = (p: P) => <Svg {...p}><rect x="2.5" y="4" width="19" height="12.5" rx="2.5" /><path d="M8.5 20.5h7M12 16.5v4" /></Svg>;
export const Gear = (p: P) => (
	<Svg {...p}>
		<circle cx="12" cy="12" r="3.2" />
		<path d="M12 2.8v2.4M12 18.8v2.4M2.8 12h2.4M18.8 12h2.4M5.5 5.5l1.7 1.7M16.8 16.8l1.7 1.7M5.5 18.5l1.7-1.7M16.8 7.2l1.7-1.7" />
		<circle cx="12" cy="12" r="6.6" />
	</Svg>
);
export const Pulse = (p: P) => <Svg {...p}><path d="M2.5 12.5h4l2.5-6.5 5 13 2.5-6.5h5" /></Svg>;
export const Lines = (p: P) => <Svg {...p}><path d="M5 6h14M5 10.5h14M5 15h9M5 19.5h6" /></Svg>;
export const Keyboard = (p: P) => <Svg {...p}><rect x="2.5" y="5.5" width="19" height="13" rx="3" /><path d="M6.5 9.5h.01M10 9.5h.01M14 9.5h.01M17.5 9.5h.01M6.5 13h.01M17.5 13h.01M9.5 15h5" /></Svg>;
export const Info = (p: P) => <Svg {...p}><circle cx="12" cy="12" r="9" /><path d="M12 11v5.5M12 7.6h.01" /></Svg>;
export const Power = (p: P) => <Svg {...p}><path d="M12 3v8" /><path d="M6.4 6.6a8 8 0 1 0 11.2 0" /></Svg>;
export const Restart = (p: P) => <Svg {...p}><path d="M19.5 12a7.5 7.5 0 1 1-2.2-5.3" /><path d="M19.5 4v4.5H15" /></Svg>;
export const Pause = (p: P) => <Svg {...p} fill><rect x="6.5" y="5" width="3.6" height="14" rx="1.2" /><rect x="13.9" y="5" width="3.6" height="14" rx="1.2" /></Svg>;
export const Play = (p: P) => <Svg {...p} fill><path d="M8 5.2v13.6a1 1 0 0 0 1.5.86l11-6.8a1 1 0 0 0 0-1.72l-11-6.8A1 1 0 0 0 8 5.2Z" /></Svg>;
export const Shield = (p: P) => <Svg {...p}><path d="M12 3 4.5 6v5.5c0 4.6 3.2 8.2 7.5 9.5 4.3-1.3 7.5-4.9 7.5-9.5V6L12 3Z" /><path d="m9 12 2.2 2.2L15.5 10" /></Svg>;
export const Tabs = (p: P) => <Svg {...p}><rect x="3" y="7" width="14" height="13" rx="2.5" /><path d="M7 7V6a2.5 2.5 0 0 1 2.5-2.5h9A2.5 2.5 0 0 1 21 6v9a2.5 2.5 0 0 1-2.5 2.5H17" /></Svg>;
export const Minus = (p: P) => <Svg {...p}><path d="M6 12h12" /></Svg>;
export const Grow = (p: P) => <Svg {...p}><path d="M14 4h6v6M10 20H4v-6M20 4l-6.5 6.5M4 20l6.5-6.5" /></Svg>;
export const Shrink = (p: P) => <Svg {...p}><path d="M20 10h-6V4M4 14h6v6M14 10l6.5-6.5M10 14l-6.5 6.5" /></Svg>;

/** The status bar's network: a fan of three arcs over a dot; off: faint, struck through. */
/** The Control Center's button face: two sliders (this theme's own drawing). */
export function CcGlyph() {
	return (
		<svg width="15" height="14" viewBox="0 0 15 14" aria-hidden="true" className="m-cc-glyph">
			<rect x=".8" y="1.6" width="13.4" height="4.4" rx="2.2" fill="none" stroke="currentColor" strokeWidth="1.3" />
			<circle cx="10.4" cy="3.8" r="1.5" fill="currentColor" />
			<rect x=".8" y="8" width="13.4" height="4.4" rx="2.2" fill="none" stroke="currentColor" strokeWidth="1.3" />
			<circle cx="4.6" cy="10.2" r="1.5" fill="currentColor" />
		</svg>
	);
}
