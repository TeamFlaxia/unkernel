// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The frame of a system app's window (sysapps.ts: Settings and System): a
// section list and one section shown at a time, with a footer of actions,
// in SplitView.tsx's frame:
// - Wide windows (from WIDE px, measured on the window, not the viewport) get
//   the list as a sidebar on the left; narrow ones (phones, a small or
//   snapped window) a header with a menu button and the section's name, the
//   list in a drawer over the window (SplitView.tsx: Esc, the scrim, a swipe
//   or a choice closes it). The section's own heading is then for screen
//   readers only (the header shows its name).
// - The list is ARIA tabs (vertical): one tab stop, the arrow keys (either
//   axis), Home and End move between sections. In the sidebar the selection
//   follows the focus; in the drawer they move the focus only, and Enter,
//   Space or a click picks the section (and closes the drawer). Each section
//   is a tabpanel with a real heading. The list has class `tabs` and each tab
//   data-tab (its section, the old dialog's tab names where it had them),
//   which the browser tests click (in a narrow window, after the menu
//   button, #<app>-menu, opens the drawer).
// - One scroll container for the sections (a new section starts at its top;
//   System's kernel log keeps itself at its end), passed to the sections that
//   follow it.
// - A section with changes not applied yet has a dot after its name; in a
//   narrow window the menu button has one while another section has such a
//   dot or an error count.
// - Coarse pointers get taller tabs (and style.css taller buttons and fields).
import { useEffect, useLayoutEffect, useRef, useSyncExternalStore, type KeyboardEvent, type ReactNode, type RefObject } from "react";
import { apps$, selectSection, type AppId } from "../sysapps.ts";
import type { Tab } from "../store.ts";
import { SplitView } from "./SplitView.tsx";

/** From this width (px) the section list is a sidebar. */
const WIDE = 600;

export interface SectionDef {
	id: Tab;
	name: string;
	icon: ReactNode;
	/** A count after the name (System's errors), with its element id. */
	badge?: { text: string; id?: string; tone?: "err" };
	/** A line under the heading. */
	desc?: ReactNode;
	/** It has changes not applied yet (Settings: options that take a reboot): a dot after the name. */
	changed?: boolean;
}

/** A sub-heading in a section: ── Title ─────── */
export const H3 = ({ children }: { children: ReactNode }) => (
	<h3 className="mt-6 mb-3 flex items-center gap-2 font-sans text-[12px] font-medium text-faint first:mt-1">
		{children}<span className="flex-1 border-t border-line" />
	</h3>
);

/** A key, as the sections show them. */
export const K = ({ children }: { children: ReactNode }) => <kbd className="mx-0.5 font-mono text-muted">{children}</kbd>;

/** The app's current section (re-renders when it changes). */
export function useSection(app: AppId): Tab {
	return useSyncExternalStore(apps$.subscribe, () => apps$.get()[app]);
}

export function AppShell({ app, label, sections, render, footer }: {
	app: AppId;
	label: string;
	sections: SectionDef[];
	/** A section's content; `body` is the scroll container. */
	render: (id: Tab, body: RefObject<HTMLDivElement | null>) => ReactNode;
	footer?: ReactNode;
}) {
	const section = useSection(app);
	const list = useRef<HTMLDivElement>(null);
	const body = useRef<HTMLDivElement>(null);
	/** The list is in the drawer (SplitView collapsed), and whether the drawer is open. */
	const drawer = useRef({ collapsed: false, open: false });
	// A new section starts at its top: in a layout effect, so before the sections' own effects (System's kernel log
	// puts itself at its end in one, which a reset after it would undo).
	useLayoutEffect(() => {
		if (body.current) body.current.scrollTop = 0;
	}, [section]);
	// Focus on a tab follows the selection (arrows, shortcuts), as tabs do; a closed drawer is left alone.
	useEffect(() => {
		if (drawer.current.collapsed && !drawer.current.open) return;
		const tab = list.current?.querySelector<HTMLElement>(`[data-tab="${section}"]`);
		if (list.current?.contains(document.activeElement)) tab?.focus({ preventScroll: true });
		tab?.scrollIntoView?.({ block: "nearest", inline: "nearest" });
	}, [section]);

	const onKey = (e: KeyboardEvent<HTMLDivElement>) => {
		if (e.ctrlKey || e.altKey || e.metaKey) return;
		const tabs = [...list.current!.querySelectorAll<HTMLElement>('[role="tab"]')], n = tabs.length;
		// In the drawer the keys move the focus (a pick closes it); in the sidebar the selection with it.
		const inDrawer = drawer.current.collapsed;
		const i = Math.max(0, inDrawer ? tabs.indexOf(document.activeElement as HTMLElement) : sections.findIndex((s) => s.id === section));
		const to = ({ ArrowUp: i - 1, ArrowLeft: i - 1, ArrowDown: i + 1, ArrowRight: i + 1, Home: 0, End: n - 1 } as Record<string, number>)[e.key];
		if (to === undefined) return;
		e.preventDefault();
		if (inDrawer) tabs[(to + n) % n]?.focus();
		else selectSection(sections[(to + n) % n]!.id);
	};

	const current = sections.find((s) => s.id === section) ?? sections[0]!;
	const others = sections.filter((s) => s.id !== section);
	const attention = others.some((s) => s.badge?.tone === "err") ? "err" : others.some((s) => s.changed) ? "warn" : undefined;

	return (
		<SplitView id={app} name={label} label={`${label} sections`} title={current.name} current={section} minWide={WIDE} attention={attention}
			sidebar={({ collapsed, close }) => {
				drawer.current.collapsed = collapsed;
				return (
					<div ref={list} role="tablist" aria-label={`${label} sections`} aria-orientation="vertical" onKeyDown={onKey}
						className={`tabs flex min-h-0 flex-col gap-1 overflow-y-auto p-2 select-none ${collapsed ? "flex-1" : "w-48 flex-none border-r border-line bg-surface"}`}>
						{sections.map((s) => {
							const on = s.id === section;
							return (
								<button key={s.id} id={`tab-${s.id}`} type="button" role="tab" data-tab={s.id} aria-selected={on} aria-controls={`pane-${s.id}`}
									tabIndex={on ? 0 : -1} onClick={() => { selectSection(s.id); close(); }}
									className={`flex flex-none items-center gap-2.5 rounded-md px-2.5 text-left text-[13px] text-muted transition-colors hover:bg-hover hover:text-fg aria-selected:bg-ink/10 aria-selected:text-fg pointer-coarse:h-11 ${collapsed ? "h-9" : "h-8"}`}>
									<span className="flex flex-none opacity-80">{s.icon}</span>
									<span className="min-w-0 flex-1 truncate">{s.name}</span>
									{s.changed && <><span aria-hidden="true" className="size-1.5 flex-none rounded-full bg-warn" /><span className="sr-only">, changed</span></>}
									{s.badge && <span id={s.badge.id} className={`font-mono text-[11.5px] tabular-nums ${s.badge.tone === "err" ? "text-err" : ""}`}>{s.badge.text}</span>}
								</button>
							);
						})}
					</div>
				);
			}}
			footer={footer}>
			{({ collapsed, open }) => {
				drawer.current.open = open;
				return (
					<div ref={body} className="min-h-0 min-w-0 flex-1 overflow-auto overscroll-contain">
						{sections.map((s) => (
							<section key={s.id} id={`pane-${s.id}`} data-pane={s.id} role="tabpanel" aria-labelledby={`pane-${s.id}-title`} hidden={s.id !== section}
								className={`font-mono text-[12.5px] ${collapsed ? "px-4 pt-4 pb-5" : "px-6 pt-5 pb-6"}`}>
								<h2 id={`pane-${s.id}-title`} className={collapsed ? "sr-only" : "font-sans text-[17px] font-semibold tracking-tight text-fg"}>{s.name}</h2>
								{s.desc && <p className={`font-sans text-[12.5px] text-faint ${collapsed ? "" : "mt-1"}`}>{s.desc}</p>}
								<div className={s.desc || !collapsed ? "mt-4" : ""}>{render(s.id, body)}</div>
							</section>
						))}
					</div>
				);
			}}
		</SplitView>
	);
}
