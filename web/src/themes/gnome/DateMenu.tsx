// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// GNOME's date menu (#gn-date, gnome-shell _calendar.scss, _message-list.scss),
// under the clock, on the page's popover (ControlCenter.tsx BarPopover):
// on the left the notifications, which here are the machine's errors (the
// store's errors: each a card with its title, message and when; a press
// opens System's Errors), "No Notifications" without any; on the right
// today's weekday and date, then the month's calendar (the locale's first
// weekday, today in the accent colour, the arrows for the other months;
// the header goes back to this month). Phones: one column.
import { useState } from "react";
import type { PopoverProps } from "../../components/ControlCenter.tsx";
import { BarPopover } from "../../components/ControlCenter.tsx";
import { useStore } from "../../store.ts";
import { openSection } from "../../sysapps.ts";
import { Sym } from "./icons.tsx";

/** The menu's width: the message list (29em) and the calendar column, with the menu's padding. */
export const DATE_W = 760;

/** The locale's first day of the week (0: Sunday), from Intl's week info where there is one. */
function firstWeekday(): number {
	try {
		const loc = new Intl.Locale(navigator.language) as Intl.Locale & { getWeekInfo?: () => { firstDay: number }; weekInfo?: { firstDay: number } };
		const d = (loc.getWeekInfo?.() ?? loc.weekInfo)?.firstDay;
		return d ? d % 7 : 0;
	} catch { return 0; }
}

function Calendar() {
	const today = new Date();
	const [month, setMonth] = useState(() => new Date(today.getFullYear(), today.getMonth(), 1));
	const first = firstWeekday();
	const lead = (month.getDay() - first + 7) % 7;
	const start = new Date(month.getFullYear(), month.getMonth(), 1 - lead);
	const days = Array.from({ length: 42 }, (_, i) => new Date(start.getFullYear(), start.getMonth(), start.getDate() + i));
	const weekdays = Array.from({ length: 7 }, (_, i) => new Date(2024, 0, 7 + first + i).toLocaleDateString(undefined, { weekday: "narrow" }));
	const same = (a: Date, b: Date) => a.getFullYear() === b.getFullYear() && a.getMonth() === b.getMonth() && a.getDate() === b.getDate();
	const step = (n: number) => setMonth((m) => new Date(m.getFullYear(), m.getMonth() + n, 1));
	const thisYear = month.getFullYear() === today.getFullYear();
	return (
		<div className="gn-calendar">
			<div className="gn-cal-head">
				<button type="button" className="gn-cal-nav" aria-label="Previous month" onClick={() => step(-1)}><Sym name="go-previous" /></button>
				<button type="button" className="gn-cal-month" onClick={() => setMonth(new Date(today.getFullYear(), today.getMonth(), 1))}>
					{month.toLocaleDateString(undefined, thisYear ? { month: "long" } : { month: "long", year: "numeric" })}
				</button>
				<button type="button" className="gn-cal-nav" aria-label="Next month" onClick={() => step(1)}><Sym name="go-next" /></button>
			</div>
			<div className="gn-cal-grid" role="grid" aria-label={month.toLocaleDateString(undefined, { month: "long", year: "numeric" })}>
				{weekdays.map((w, i) => <span key={`w${i}`} className="gn-cal-weekday" aria-hidden="true">{w}</span>)}
				{days.map((d) => (
					<span key={d.toISOString()} role="gridcell" className="gn-cal-day"
						data-today={same(d, today) || undefined} data-other={d.getMonth() !== month.getMonth() || undefined}
						data-weekend={d.getDay() === 0 || d.getDay() === 6 || undefined}>{d.getDate()}</span>
				))}
			</div>
		</div>
	);
}

/** When it happened, as the message list says it: the time today, else the date. */
function when(t: number): string {
	const d = new Date(t > 1e12 ? t : performance.timeOrigin + t);
	const today = new Date();
	return d.toDateString() === today.toDateString()
		? d.toLocaleTimeString(undefined, { hour: "numeric", minute: "2-digit" })
		: d.toLocaleDateString(undefined, { month: "short", day: "numeric" });
}

export function DateMenu(props: PopoverProps) {
	const errors = useStore((s) => s.errors);
	const now = new Date();
	return (
		<BarPopover id="gn-date" label="Date and notifications" width={DATE_W} {...props}>
			{(pick) => (
				<div className="gn-date-body">
					<section className="gn-messages" aria-label="Notifications">
						{errors.length ? (
							<>
								<ul className="gn-message-list">
									{errors.slice(-6).reverse().map((e, i) => (
										<li key={`${e.t}-${i}`}>
											<button type="button" className="gn-message" onClick={() => pick({ label: "Errors", run: () => openSection("errors") })}>
												<span className="gn-message-icon"><Sym name={e.fatal ? "dialog-error" : "dialog-warning"} /></span>
												<span className="gn-message-text">
													<span className="gn-message-head">
														<span className="gn-message-title">{e.title ?? e.kind}</span>
														<span className="gn-message-time">{when(e.t)}</span>
													</span>
													<span className="gn-message-body">{e.message}</span>
												</span>
											</button>
										</li>
									))}
								</ul>
								<div className="gn-messages-foot">
									<button type="button" className="gn-pill-btn" onClick={() => pick({ label: "Errors", run: () => openSection("errors") })}>Show All</button>
								</div>
							</>
						) : (
							<div className="gn-messages-empty">
								<Sym name="notifications-disabled" size={64} />
								<span>No Notifications</span>
							</div>
						)}
					</section>
					<section className="gn-date-side" aria-label="Calendar">
						<div className="gn-date-today">
							<span className="gn-date-weekday">{now.toLocaleDateString(undefined, { weekday: "long" })}</span>
							<span className="gn-date-date">{now.toLocaleDateString(undefined, { month: "long", day: "numeric", year: "numeric" })}</span>
						</div>
						<Calendar />
					</section>
				</div>
			)}
		</BarPopover>
	);
}
