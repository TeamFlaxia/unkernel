// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The apps installed in the guest, read from its own desktop entries: the
// .desktop files of the XDG data dirs, in their order (the user's, then
// /usr/local/share, then /usr/share), skipping an entry whose TryExec is not
// installed. apps/index.ts lists them after the page's own apps, and the
// launcher, the Dock's pins and the windows' app mapping all follow it.
//
// - One vm.exec() of APPS_SH reads them (desktop-file.ts parses them,
//   desktop-apps.ts groups them), guarded like wayland/icons.ts: never
//   before the machine runs, never while it is held; a failure keeps the
//   last list and is retried later.
// - A read is cheap (a directory listing and some small files), so the
//   launcher asks for a fresh one each time it opens: a package installed
//   in a terminal shows up then.
// - Each entry is a TerminalApp with `desktop` set: launching runs its Exec
//   (launcher.ts launchDesktop()), and the install machinery does not apply.
import { useSyncExternalStore } from "react";
import type { KernelHandle } from "./sdk.ts";
import { KW } from "./kw.ts";
import { createStore, isHeld, isRunning, ui$ } from "./store.ts";
import { desktopGroups } from "./apps/desktop-apps.ts";
import { FILE_SEP, parseDesktopFiles } from "./apps/desktop-file.ts";
import type { App, Group } from "./apps/types.ts";

/** The desktop files, with the path and contents desktop-file.ts parses. */
const APPS_SH = `for d in "\${XDG_DATA_HOME:-$HOME/.local/share}/applications" /usr/local/share/applications /usr/share/applications; do
	[ -d "$d" ] || continue
	for f in "$d"/*.desktop; do
		[ -f "$f" ] || continue
		t=$(sed -n 's/^TryExec=//p' "$f" | head -n 1)
		[ -z "$t" ] || command -v "$t" >/dev/null 2>&1 || continue
		printf '${FILE_SEP}%s\\n' "$f"
		cat "$f"
	done
done`;

/** The largest listing taken (the desktop files of a full image are a few hundred KiB). */
const MAX = 8 * 1024 * 1024;

interface InstalledState {
	/** The installed apps' groups, or null before the first read. */
	groups: Group[] | null;
	reading: boolean;
	/** Why the last read failed (shown by the launcher), or null. */
	error: string | null;
}

export const installed$ = createStore<InstalledState>({ groups: null, reading: false, error: null });

const EMPTY: Group[] = [];

/** The installed apps' groups (empty before the first read). */
export const installedGroups = (): Group[] => installed$.get().groups ?? EMPTY;

/** The installed apps' groups; a component re-renders when they change. */
export function useInstalledGroups(): Group[] {
	return useSyncExternalStore(installed$.subscribe, installedGroups);
}

/** The installed apps, every group's, flat. */
export const installedApps = (): App[] => installedGroups().flatMap((g) => g.apps);

/**
 * Read the guest's desktop entries, unless a read runs already, one was made
 * (and refresh is false), or the machine cannot answer now (not running,
 * held). A failure is kept in the store and retried by the next call.
 */
export function ensureInstalledApps(refresh = false): void {
	const s = installed$.get(), ui = ui$().get(), vm = KW.vm as KernelHandle | undefined;
	if (s.reading || (s.groups && !refresh) || !vm || !isRunning(ui) || isHeld(ui)) return;
	installed$.set({ reading: true, error: null });
	void read(vm).catch((e: unknown) => {
		installed$.set({ error: (e as Error)?.message ?? String(e) });
	}).finally(() => {
		installed$.set({ reading: false });
	});
}

async function read(vm: KernelHandle): Promise<void> {
	const r = await vm.exec("/bin/sh", ["-c", APPS_SH], { timeout: 15_000, signal: AbortSignal.timeout(30_000), maxBuffer: MAX });
	installed$.set({ groups: desktopGroups(parseDesktopFiles(r.stdout)) });
}
