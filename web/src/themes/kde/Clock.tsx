// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The Digital Clock (Plasma's org.kde.plasma.digitalclock): the time over
// the date, in the browser's locale, at the panel's right. A click opens its
// calendar popup above it (ControlCenter.tsx BarPopover, #kde-calendar): the
// day's long date as its title, then the month's grid (weeks from the
// locale's first day; today in a highlight frame, other months' days faint)
// with the previous and next month and Today, as Plasma's calendar view.
import { useEffect, useState } from "react";
import { BarPopover } from "../../components/ControlCenter.tsx";
import { BIcon } from "./icons.tsx";
import { popNow, setPop, togglePop, usePop } from "./state.ts";

/** Now, again at each minute's start. */
function useMinute(): Date {
	const [now, setNow] = useState(() => new Date());
	useEffect(() => {
		let t: ReturnType<typeof setTimeout>;
		const next = () => { const d = new Date(); setNow(d); t = setTimeout(next, 60_000 - (d.getSeconds() * 1000 + d.getMilliseconds()) + 50); };
		t = setTimeout(next, 60_000 - (now.getSeconds() * 1000 + now.getMilliseconds()) + 50);
		return () => clearTimeout(t);
	}, []);
	return now;
}

/** The locale's first day of the week, 0 Sunday to 6 Saturday (Intl.Locale weekInfo where the engine has it, else Monday). */
function firstDay(): number {
	try {
		const loc = new Intl.Locale(navigator.language) as Intl.Locale & { weekInfo?: { firstDay: number }; getWeekInfo?: () => { firstDay: number } };
		const f = loc.getWeekInfo?.().firstDay ?? loc.weekInfo?.firstDay;
		if (f) return f % 7;
	} catch { /* an engine without it */ }
	return 1;
}

function Calendar({ now, kb }: { now: Date; kb: boolean }) {
	const [shown, setShown] = useState(() => new Date(now.getFullYear(), now.getMonth(), 1));
	const first = firstDay();
	const start = new Date(shown);
	start.setDate(1 - ((shown.getDay() - first + 7) % 7));
	const days = Array.from({ length: 42 }, (_, i) => new Date(start.getFullYear(), start.getMonth(), start.getDate() + i));
	const names = days.slice(0, 7).map((d) => d.toLocaleDateString(undefined, { weekday: "short" }));
	const same = (a: Date, b: Date) => a.getFullYear() === b.getFullYear() && a.getMonth() === b.getMonth() && a.getDate() === b.getDate();
	const step = (n: number) => setShown(new Date(shown.getFullYear(), shown.getMonth() + n, 1));
	return (
		<BarPopover id="kde-calendar" label="Calendar" width={384} anchorId="kde-clock" kb={kb} inside={(t) => !!(t as Element | null)?.closest?.("[data-pop]")}
			onClose={(how) => { const k = popNow()?.kb; setPop(null); if (how === "key" && k) document.getElementById("kde-clock")?.focus({ preventScroll: true }); }}>
			{() => (
				<>
					<div className="kde-pop-head">
						<span>{now.toLocaleDateString(undefined, { weekday: "long", day: "numeric", month: "long", year: "numeric" })}</span>
					</div>
					<div className="kde-cal-bar">
						<span className="kde-cal-month">{shown.toLocaleDateString(undefined, { month: "long", year: shown.getFullYear() === now.getFullYear() ? undefined : "numeric" })}</span>
						<button type="button" className="kde-tool" aria-label="Previous month" onClick={() => step(-1)}><BIcon name="goPrevious" size={16} /></button>
						<button type="button" className="kde-tool kde-cal-today" onClick={() => setShown(new Date(now.getFullYear(), now.getMonth(), 1))}>Today</button>
						<button type="button" className="kde-tool kde-cal-next" aria-label="Next month" onClick={() => step(1)}><BIcon name="goPrevious" size={16} /></button>
					</div>
					<div className="kde-cal-grid" role="grid" aria-label={shown.toLocaleDateString(undefined, { month: "long", year: "numeric" })}>
						{names.map((n, i) => <span key={`h${i}`} className="kde-cal-head" role="columnheader">{n}</span>)}
						{days.map((d) => (
							<span key={d.toDateString()} role="gridcell" className="kde-cal-day" data-today={same(d, now) || undefined}
								data-other={d.getMonth() !== shown.getMonth() || undefined}>{d.getDate()}</span>
						))}
					</div>
				</>
			)}
		</BarPopover>
	);
}

export function Clock() {
	const now = useMinute();
	const pop = usePop();
	const open = pop?.view === "clock";
	const time = now.toLocaleTimeString(undefined, { hour: "numeric", minute: "2-digit" });
	const date = now.toLocaleDateString(undefined, { day: "numeric", month: "numeric", year: "numeric" });
	const long = now.toLocaleDateString(undefined, { weekday: "long", day: "numeric", month: "long", year: "numeric" });
	return (
		<>
			<button id="kde-clock" type="button" className="kde-applet kde-clock" data-pop="" aria-haspopup="dialog" aria-expanded={open} data-expanded={open || undefined}
				aria-label={`${time}, ${long}`} data-tip={open ? undefined : long} data-tip-sub={open ? undefined : time}
				onMouseDown={(e) => e.preventDefault()} onClick={(e) => togglePop("clock", e.detail === 0)}>
				<span className="kde-clock-time">{time}</span>
				<span className="kde-clock-date">{date}</span>
			</button>
			{open && <Calendar now={now} kb={pop.kb} />}
		</>
	);
}
