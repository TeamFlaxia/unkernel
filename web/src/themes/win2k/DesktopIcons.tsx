// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The desktop's icons (the theme's Extras): a column at the workspace's left,
// under every window (a portal into #workspace, Workspace.tsx, at the
// resource widget's layer), for the page's own places: System (the
// machine), the console's Terminal window, Settings and the Docs. A click
// selects one (its label in the highlight colour), a double click or Enter
// opens it, the arrow keys move the selection; a press on the bare desktop
// clears it. Each has a classic tooltip. None in compact mode (index.tsx).
import { useEffect, useLayoutEffect, useRef, useState, type KeyboardEvent as RKeyboardEvent } from "react";
import { createPortal } from "react-dom";
import { openDocs } from "../../docs.ts";
import { openSection, openSettings } from "../../sysapps.ts";
import { CONSOLE_WIN } from "../../termtabs.ts";
import { showWindow } from "../../winmenu.tsx";
import { useWm } from "../../wm.ts";
import { Glyph, type GlyphName } from "./icons.tsx";
import { useTips } from "./tip.ts";

interface Place { id: string; label: string; icon: GlyphName; tip: string; open: () => void }

const PLACES: Place[] = [
	{ id: "system", label: "System", icon: "computer", tip: "The machine: its state, resources, processes and the boot", open: () => openSection("status") },
	{ id: "console", label: "Console", icon: "terminal", tip: "The console's Terminal window", open: () => showWindow(CONSOLE_WIN) },
	{ id: "settings", label: "Settings", icon: "settings", tip: "The page's settings: boot options, storage, network, devices, the desktop", open: openSettings },
	{ id: "docs", label: "Docs", icon: "help", tip: "The unkernel documentation", open: openDocs },
];

export function DesktopIcons() {
	const compact = useWm((s) => s.compact);
	const [host, setHost] = useState<HTMLElement | null>(null);
	useLayoutEffect(() => setHost(document.getElementById("workspace")), []);
	if (compact || !host) return null;
	return createPortal(<Icons />, host);
}

function Icons() {
	const [sel, setSel] = useState<string | null>(null);
	const root = useRef<HTMLDivElement>(null);
	useTips(root);
	// A press on the bare desktop (the workspace itself) clears the selection.
	useEffect(() => {
		const ws = document.getElementById("workspace");
		if (!ws) return;
		const down = (e: PointerEvent) => { if (e.target === ws || e.target === ws.parentElement) setSel(null); };
		ws.parentElement?.addEventListener("pointerdown", down);
		return () => ws.parentElement?.removeEventListener("pointerdown", down);
	}, []);
	const onKey = (e: RKeyboardEvent<HTMLDivElement>) => {
		const i = PLACES.findIndex((p) => p.id === sel);
		const go = (n: number) => {
			const p = PLACES[(n + PLACES.length) % PLACES.length]!;
			setSel(p.id);
			root.current?.querySelector<HTMLElement>(`[data-place="${p.id}"]`)?.focus();
		};
		if (e.key === "ArrowDown") { e.preventDefault(); go(i + 1); }
		else if (e.key === "ArrowUp") { e.preventDefault(); go(i - 1); }
		else if (e.key === "Enter" && i >= 0) { e.preventDefault(); PLACES[i]!.open(); }
	};
	return (
		<div ref={root} className="w2k-desk" role="listbox" aria-label="Desktop" onKeyDown={onKey}>
			{PLACES.map((p) => (
				<button key={p.id} type="button" role="option" aria-selected={sel === p.id} data-place={p.id} className="w2k-desk-icon" data-tip={p.tip}
					tabIndex={sel === p.id || (!sel && p === PLACES[0]) ? 0 : -1}
					onPointerDown={() => setSel(p.id)} onFocus={() => setSel(p.id)} onDoubleClick={p.open}>
					<span className="w2k-desk-img"><Glyph name={p.icon} size={32} /></span>
					<span className="w2k-desk-label">{p.label}</span>
				</button>
			))}
		</div>
	);
}
