// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The launcher's apps (components/Launcher.tsx), in groups: the page's own
// apps (apps/system, inline, at the top level) and the apps installed in the
// guest, read at runtime from its desktop entries (installed.ts, bucketed by
// their Categories). A component that lists them subscribes to installed$
// (useInstalledGroups()) and calls groups().
import system from "./system/index.ts";
import { installed$, installedGroups } from "../installed.ts";
import type { App, Group } from "./types.ts";
import { desktop as pageDesktop } from "../wm.ts";

/** The page's own apps: its inline group, always listed. */
export const PAGE_GROUPS: Group[] = [system];
/** Every group listed now: the page's, then the guest's installed apps'. */
export const groups = (): Group[] => [...PAGE_GROUPS, ...installedGroups()];
/** Every app, hidden ones too, in the groups' order. */
export const apps = (): App[] => groups().flatMap((g) => g.apps);
/** The app with this id, if it is listed now. */
export const appById = (id: string): App | undefined => apps().find((a) => a.id === id);
/** The group with this id, if it is listed now. */
export const groupById = (id: string): Group | undefined => groups().find((g) => g.id === id);

// The desktop's registry holds the groups its pins resolve against
// (wm.ts desktop.apps): it follows the guest's installed list, page apps
// first (an installed app with a page app's id is left to the page).
let unregister: (() => void) | undefined;
function sync(): void {
	unregister?.();
	const taken = new Set(PAGE_GROUPS.flatMap((g) => g.apps.map((a) => a.id)));
	const guest = installedGroups().map((g) => ({ ...g, apps: g.apps.filter((a) => !taken.has(a.id)) }));
	unregister = pageDesktop.apps.add([...PAGE_GROUPS, ...guest]);
}
sync();
installed$.subscribe(sync);
