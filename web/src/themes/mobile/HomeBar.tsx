// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The mobile themes' Dock part (#dock, the strip that ends the workspace):
// the home bar, iOS's home indicator or Android's gesture handle, and its
// gestures (gestures.ts attachHomeBar):
// - a tap or a swipe up: home (motion.ts goHomeAnimated(): the app shrinks
//   into its icon; while the app follows the swipe: followBar());
// - a swipe up that rests, a long swipe, or a double tap: the switcher;
// - a swipe along it: the previous app (right) or the next (left);
// - at home, a swipe up opens `onHomeSwipe` (Android: the app list).
// For the keyboard, the bar is a button (Enter: home) and an Apps button
// beside it opens the switcher; both read only to assistive technology and
// the keyboard (.sr-only until focused). Hidden with the rest of the chrome
// while the on-screen keyboard is up (style.css :root.kb #dock).
import { useEffect, useRef } from "react";
import { attachHomeBar, type BarEnd } from "./gestures.ts";
import { followBar, goHomeAnimated, releaseBar } from "./motion.ts";
import { goHome, mobile$, neighbour, setOverlay, switchTo, toggleOverlay, useHome, useMobile } from "./state.ts";

export function HomeBar({ label, onHomeSwipe }: { label: string; onHomeSwipe?: () => void }) {
	const bar = useRef<HTMLButtonElement>(null);
	const home = useHome();
	const sw = useMobile((s) => s.overlay === "switcher");
	const hs = useRef(onHomeSwipe);
	hs.current = onHomeSwipe;

	useEffect(() => {
		const el = bar.current;
		if (!el) return;
		const isSw = () => mobile$.get().overlay === "switcher";
		return attachHomeBar(el, {
			tap: () => { if (isSw()) { setOverlay(null); goHome(); } else if (!document.querySelector("[data-m-home][data-shown]")) goHomeAnimated(); else setOverlay(null); },
			doubleTap: () => toggleOverlay("switcher"),
			follow: (d) => { if (!isSw()) followBar(d); },
			end: (how: BarEnd) => {
				const atHome = !!document.querySelector("[data-m-home][data-shown]");
				if (isSw()) { if (how === "home" || how === "switcher") { setOverlay(null); goHome(); } return; }
				if (how === "back" || how === "forward") { const id = neighbour(how === "back"); if (id) switchTo(id); return; }
				if (how === "switcher") { releaseBar("switcher"); setOverlay("switcher"); return; }
				if (how === "home") {
					if (atHome) { releaseBar("cancel"); hs.current?.(); return; }
					releaseBar("home");
					return;
				}
				releaseBar("cancel");
			},
		});
	}, []);

	return (
		<footer id="dock" className="m-homebar" aria-label={label} data-home={home || undefined} data-switcher={sw || undefined}>
			<button ref={bar} type="button" className="m-handle-hit" aria-label="Home" title="Home (double tap: App Switcher)"
				onKeyDown={(e) => { if (e.key === "Enter" || e.key === " ") { e.preventDefault(); e.stopPropagation(); goHomeAnimated(); } }}>
				<span className="m-handle" aria-hidden="true" />
			</button>
			<button type="button" className="m-sr-btn" aria-label="App Switcher" aria-pressed={sw} onClick={() => toggleOverlay("switcher", true)}>App Switcher</button>
		</footer>
	);
}
