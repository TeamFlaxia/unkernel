// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The android desktop theme (themes/types.ts): the page as a Pixel phone in
// Material 3 Expressive, and as a large-screen device (desktop windowing) on
// a wide viewport. Metrics, colours, shapes, motion and icons come from the
// open sources listed in NOTICE.md (Material 3 tokens, AOSP SystemUI and
// Launcher3 resources, Material Symbols, a subset of an OFL font).
// - TopBar: the status bar (Status.tsx; mobile/StatusBar.tsx) and the
//   notification shade with Quick Settings it pulls down (Shade.tsx);
// - Dock: the gesture navigation handle (mobile/HomeBar.tsx): home, recents,
//   the previous and next app; at home a swipe up opens the app drawer;
// - Launcher: the app drawer with its search (mobile/AppList.tsx);
// - WindowTitle: top app bars, and caption bars on a tablet (AppBar.tsx);
// - Extras: the home screen (mobile/Home.tsx: At a Glance, the grid, the
//   favourites row and the search bar) under the windows, and recents over
//   them (mobile/Switcher.tsx).
// The page's own dialogs, menus, sheets, toast, key bar and system apps are
// restyled as Material 3 (theme.css).
import "./theme.css";
import { useEffect } from "react";
import { useTick } from "../../hooks.ts";
import { setLauncher } from "../../launcher.ts";
import { useStore } from "../../store.ts";
import type { ThemeModule } from "../types.ts";
import { AppList } from "../mobile/AppList.tsx";
import { Home } from "../mobile/Home.tsx";
import { HomeBar } from "../mobile/HomeBar.tsx";
import { useOpenZoom } from "../mobile/motion.ts";
import { closeAll, setOverlay } from "../mobile/state.ts";
import { Switcher } from "../mobile/Switcher.tsx";
import { AppBar } from "./AppBar.tsx";
import { Sym } from "./icons.tsx";
import { AndroidStatusBar } from "./Status.tsx";

/** At a Glance: the date, and the machine's state in place of the weather. */
function Glance() {
	useTick(30000);
	const label = useStore((s) => s.label);
	const errors = useStore((s) => s.errors.length);
	const d = new Date();
	return (
		<div className="md-glance" aria-label="At a glance">
			<p className="md-glance-date">{d.toLocaleDateString(undefined, { weekday: "short", month: "short", day: "numeric" })}</p>
			<p className="md-glance-sub">{label}{errors ? ` · ${errors} error${errors > 1 ? "s" : ""}` : ""}</p>
		</div>
	);
}

const openDrawer = () => setLauncher(true);
const openShade = () => setOverlay("panel");

function Extras() {
	useOpenZoom();
	useEffect(() => () => setOverlay(null), []);
	return (
		<>
			<Home variant="android" dock="Favourites" searchAt="below" cellH={104} cellW={86} top={<Glance />}
				search={<><Sym name="search" /><span>Search apps</span></>}
				onPullDown={openShade} onSwipeUp={openDrawer} />
			<Switcher variant="android" scale={0.6} step={1.07} radius={28} empty="No recent items" closeFace={<Sym name="close" size={18} />}
				clearAll={<button type="button" className="md-clear-all" onClick={closeAll}>Clear all</button>} />
		</>
	);
}

const Dock = () => <HomeBar label="Navigation bar" onHomeSwipe={openDrawer} />;
const Launcher = () => <AppList variant="drawer" dock="Favourites" placeholder="Search apps" searchIcon={<Sym name="search" />} clearIcon={<Sym name="close" size={20} />} backIcon={<Sym name="arrow_back" />} />;

export const theme: ThemeModule = {
	parts: { TopBar: AndroidStatusBar, Dock, Launcher, WindowTitle: AppBar, Extras },
};
