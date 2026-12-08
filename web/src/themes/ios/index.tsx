// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The ios desktop theme (themes/types.ts): the page as a phone in the
// current iOS look, and as a tablet on a wide viewport. Nothing of Apple's is
// in it (NOTICE.md): the system font stack, icons and wallpaper drawn for it.
// - TopBar: the status bar (Status.tsx; mobile/StatusBar.tsx) and the
//   Control Center it pulls down (ControlCenter.tsx);
// - Dock: the home indicator (mobile/HomeBar.tsx): home, the app switcher,
//   the previous and next app;
// - Launcher: the App Library with its search (mobile/AppList.tsx);
// - WindowTitle: navigation bars, and window controls on a tablet
//   (NavBar.tsx);
// - Extras: the home screen (mobile/Home.tsx) under the windows and the app
//   switcher over them (mobile/Switcher.tsx).
// The page's own dialogs, menus, sheets, toast, key bar and system apps are
// restyled (theme.css). The shared parts' state is the window manager's
// (mobile/state.ts: home is every window minimized), so a switch to another
// theme leaves the windows as they are; the overlays close with the parts.
import "./theme.css";
import { useEffect } from "react";
import type { ThemeModule } from "../types.ts";
import { AppList } from "../mobile/AppList.tsx";
import { Home } from "../mobile/Home.tsx";
import { HomeBar } from "../mobile/HomeBar.tsx";
import { useOpenZoom } from "../mobile/motion.ts";
import { setOverlay } from "../mobile/state.ts";
import { Switcher } from "../mobile/Switcher.tsx";
import { setLauncher } from "../../launcher.ts";
import { ChevronLeft, Search, XMark } from "./icons.tsx";
import { NavBar } from "./NavBar.tsx";
import { IosStatusBar } from "./Status.tsx";

function Extras() {
	useOpenZoom();
	useEffect(() => () => setOverlay(null), []);
	return (
		<>
			<Home variant="ios" dock="Dock" searchAt="above" cellH={96} cellW={84}
				search={<><Search size={15} /><span>Search</span></>}
				onPullDown={() => setLauncher(true)} />
			<Switcher variant="ios" scale={0.62} step={0.78} radius={34} empty="No apps open" closeFace={<XMark size={12} />} />
		</>
	);
}

const Dock = () => <HomeBar label="Home indicator" />;
const Launcher = () => <AppList variant="library" dock="Dock" placeholder="All Apps" searchIcon={<Search size={17} />} clearIcon={<XMark size={13} />} backIcon={<ChevronLeft size={20} />} />;

export const theme: ThemeModule = {
	parts: { TopBar: IosStatusBar, Dock, Launcher, WindowTitle: NavBar, Extras },
};
