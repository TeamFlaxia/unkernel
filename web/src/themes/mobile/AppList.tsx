// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The mobile themes' Launcher part (#launcher, while ui$().launcher is set:
// launcher.ts): every app with a search field, under the status bar.
// - iOS ("library"): the page's own apps as suggestions, then a box per
//   group (its first apps' icons; a tap opens the group); typing lists the
//   matches as rows (icon, name, group, what it is).
// - Android ("drawer"): the app drawer: a search bar, a row of chips (All,
//   then a chip per group: a tap shows that group's apps alone), and the
//   apps in a grid, by name; typing filters them.
// The page's launcher ids stay (#launcher-grid: the groups, by
// [data-folder]; #launcher-folder: an open group's apps, by [data-app]), so
// the page's tests and docs find them under these themes too. A tap opens an
// app (apps.ts openApp()) and closes the list; Esc closes the open group,
// else clears the search, else closes the list; so does a swipe down at its
// top or a tap on the empty space. The field is focused when opened from a
// keyboard, not on touch (it would raise the on-screen keyboard).
import { useEffect, useMemo, useRef, useState, type ReactNode } from "react";
import { KW } from "../../kw.ts";
import { setLauncher } from "../../launcher.ts";
import { useStore } from "../../store.ts";
import { openApp, search, useHomeApps, type HomeApp, type HomeFolder } from "./apps.ts";
import { attachPullDown } from "./gestures.ts";
import { AppTile, Face } from "./Tiles.tsx";

export interface AppListProps {
	variant: "library" | "drawer";
	dock: string;
	placeholder: string;
	searchIcon: ReactNode;
	clearIcon: ReactNode;
	backIcon: ReactNode;
}

export function AppList(props: AppListProps) {
	const open = useStore((s) => s.launcher);
	return open ? <AppListView {...props} /> : null;
}

const byName = (a: HomeApp, b: HomeApp) => a.title.localeCompare(b.title);

function AppListView({ variant, dock, placeholder, searchIcon, clearIcon, backIcon }: AppListProps) {
	const { apps, folders, all } = useHomeApps();
	const [q, setQ] = useState("");
	const [group, setGroup] = useState<string | null>(null);
	const field = useRef<HTMLInputElement>(null);
	const root = useRef<HTMLDivElement>(null);
	const scroller = useRef<HTMLDivElement>(null);
	const found = useMemo(() => search(all, q), [all, q]);
	const sorted = useMemo(() => [...all].sort(byName), [all]);
	const open = folders.find((f) => f.id === group) ?? null;
	const close = () => setLauncher(false);

	useEffect(() => {
		if (!KW.config.coarse) field.current?.focus({ preventScroll: true });
		else root.current?.focus({ preventScroll: true });
	}, []);
	// Esc: the group, the search, the list.
	useEffect(() => {
		const key = (e: KeyboardEvent) => {
			if (e.key !== "Escape") return;
			e.preventDefault();
			e.stopImmediatePropagation();
			if (group) setGroup(null);
			else if (q) setQ("");
			else close();
		};
		addEventListener("keydown", key, true);
		return () => removeEventListener("keydown", key, true);
	});
	// A swipe down from the list's top closes it.
	useEffect(() => {
		const el = root.current;
		if (!el) return;
		return attachPullDown(el, {
			may: (e) => (scroller.current?.scrollTop ?? 0) <= 0 && !(e.target as Element).closest("input"),
			follow: (dy) => el.style.setProperty("--m-lift", dy == null ? "0px" : `${dy}px`),
			end: (o) => { el.style.removeProperty("--m-lift"); if (o) close(); },
		});
	}, []);

	const onEnter = () => { const t = found[0]; if (t) openApp(t, document.querySelector(`#launcher [data-app="${CSS.escape(t.id)}"] .m-icon`)); };

	const searchBar = (
		<div className="m-al-search" role="search">
			<span className="m-al-search-icon" aria-hidden="true">{group && variant === "library" ? null : searchIcon}</span>
			{group && variant === "library" && (
				<button type="button" className="m-al-back" aria-label="Back" onClick={() => setGroup(null)}>{backIcon}</button>
			)}
			<input ref={field} type="search" enterKeyHint="go" autoComplete="off" spellCheck={false} aria-label="Search apps" placeholder={open && variant === "library" ? open.title : placeholder}
				value={q} onChange={(e) => setQ(e.target.value)} onKeyDown={(e) => { if (e.key === "Enter") { e.preventDefault(); onEnter(); } }} />
			{q && <button type="button" className="m-al-clear" aria-label="Clear" onClick={() => { setQ(""); field.current?.focus(); }}>{clearIcon}</button>}
		</div>
	);

	let body: ReactNode;
	if (q.trim()) {
		body = found.length ? (
			<ul className="m-al-results" aria-label="Results">
				{found.map((t) => (
					<li key={t.id}>
						<button type="button" className="m-al-row" data-app={t.id} data-off={t.why ? "" : undefined} onClick={(e) => openApp(t, e.currentTarget.querySelector(".m-icon"))}>
							<Face icon={t.icon} colors={t.colors} />
							<span className="m-al-row-text">
								<span className="m-al-row-title">{t.title}</span>
								<span className="m-al-row-sub">{t.why ? `${t.group}: ${t.why}` : t.running ? `${t.group}: ${t.running}` : `${t.group}: ${t.desc}`}</span>
							</span>
						</button>
					</li>
				))}
			</ul>
		) : <p className="m-al-none">No results for “{q.trim()}”</p>;
	} else if (variant === "library") {
		body = open ? (
			<div id="launcher-folder" role="group" aria-label={open.title} className="m-al-folder">
				<h2 className="m-al-h">{open.title}</h2>
				<div className="m-al-grid">{open.apps.map((t) => <AppTile key={t.id} t={t} dock={dock} />)}</div>
			</div>
		) : (
			<>
				<h2 className="m-al-h">Suggestions</h2>
				<div className="m-al-grid m-al-suggest">{apps.map((t) => <AppTile key={t.id} t={t} dock={dock} />)}</div>
				<div id="launcher-grid" className="m-al-boxes">
					{folders.map((f) => <LibraryBox key={f.id} f={f} onOpen={() => setGroup(f.id)} />)}
				</div>
			</>
		);
	} else {
		const list = open ? [...open.apps].sort(byName) : sorted;
		body = (
			<>
				<div id="launcher-grid" className="m-al-chips m-scroll" role="toolbar" aria-label="Groups">
					<button type="button" className="m-chip" aria-pressed={!open} onClick={() => setGroup(null)}>All apps</button>
					{folders.map((f) => (
						<button key={f.id} type="button" className="m-chip" data-folder={f.id} aria-pressed={open?.id === f.id} data-off={f.off ? "" : undefined}
							onClick={() => setGroup(open?.id === f.id ? null : f.id)}>{f.title}</button>
					))}
				</div>
				<div id={open ? "launcher-folder" : undefined} role="group" aria-label={open ? open.title : "All apps"} className="m-al-grid">
					{list.map((t) => <AppTile key={t.id} t={t} dock={dock} />)}
				</div>
			</>
		);
	}

	return (
		<div ref={root} id="launcher" className="m-applist" data-variant={variant} role="dialog" aria-modal="true" aria-label="All apps" tabIndex={-1}>
			<div className="m-al-sheet">
				{variant === "drawer" && <span className="m-grabber" aria-hidden="true" />}
				{searchBar}
				<div ref={scroller} className="m-al-body" onClick={(e) => { if (e.target === e.currentTarget) close(); }}>{body}</div>
			</div>
		</div>
	);
}

/** A group in the App Library: its first three apps' icons, then the rest in small; a tap on the small ones opens the group. */
function LibraryBox({ f, onOpen }: { f: HomeFolder; onOpen: () => void }) {
	const big = f.apps.length > 4 ? f.apps.slice(0, 3) : f.apps.slice(0, 4);
	const rest = f.apps.length > 4 ? f.apps.slice(3, 7) : [];
	return (
		<section className="m-al-box" aria-label={f.title}>
			<div className="m-al-box-grid">
				{big.map((t) => (
					<button key={t.id} type="button" className="m-al-big" data-app={t.id} data-off={t.why ? "" : undefined} aria-label={t.title}
						onClick={(e) => openApp(t, e.currentTarget.querySelector(".m-icon"))}>
						<Face icon={t.icon} colors={t.colors} />
					</button>
				))}
				{rest.length > 0 && (
					<button type="button" className="m-al-more" data-folder={f.id} aria-label={`${f.title}: all ${f.apps.length} apps`} onClick={onOpen}>
						{rest.map((t) => <Face key={t.id} icon={t.icon} colors={t.colors} />)}
					</button>
				)}
			</div>
			<button type="button" className="m-al-box-name" data-folder={rest.length ? undefined : f.id} onClick={onOpen}>{f.title}</button>
		</section>
	);
}
