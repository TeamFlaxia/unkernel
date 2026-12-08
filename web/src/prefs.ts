// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The page's small preferences in localStorage, each under `kw.<name>` (the
// font size, the Display's touch options, the preview's port, the Dock's
// pins...): the core's webStorage() (core/storage.ts), which the page's
// desktop keeps its pins in too (wm.ts). A module that only keeps a
// preference imports this, not ui.ts. Storage may be refused (a private
// window, blocked site data): reads then give null and writes do nothing.
import { webStorage } from "./core/index.ts";

/** The preferences as a desktop storage (kw.<name> in localStorage, following other tabs). */
export const prefs = webStorage({ prefix: "kw." });

/** Read preference k (null: unset or no storage), or with v, write it (returns null). */
export function store(k: string, v?: string): string | null {
	if (v === undefined) return prefs.get(k);
	prefs.set(k, v);
	return null;
}
