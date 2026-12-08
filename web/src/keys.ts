// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// Keyboard shortcuts: the page's commands (each with a stable id and a
// group), registered in the page's desktop (wm.ts desktop.commands: the
// core's, core/commands.ts, whose dispatch, desktop.shortcuts, runs
// them: installShortcuts(), runKey()), and what the chrome needs to show
// the keys (keyFor(): a command's key, by id, for the hints on
// the Dock, the top bar, the tabs and the menus, KeyHint.tsx;
// prefixBindings(): every bound key, for the shortcuts HUD, KeysHud.tsx;
// Settings' Keyboard section lists the table). What the terminal commands do
// is terminals.ts's.
// - the prefix: Ctrl-A as in GNU screen, then a key (COMMANDS). Ctrl-A
//   twice sends one Ctrl-A on to the guest (readline's start of line, or a
//   screen or tmux in the guest); in a text field of the page's with text
//   in it, it is select all. On Apple devices the prefix is ⌘J
//   instead (twice only disarms it), so Ctrl-A always goes to the guest
//   (readline, screen, the Wayland apps, the display) and to the page's
//   fields, and ⌘A is select all; another ⌘ key or Ctrl-A while it is
//   armed disarms it and does what it does otherwise. Below, Ctrl-A stands for either
//   prefix. While it is armed, the Dock and the top
//   bar show each item's key on it, and the HUD (KeysHud.tsx) draws the
//   keyboard with what each key does (a click on a key runs it: runKey());
//   the key bar on phones has a key that arms it (Keys.tsx, ui.ts pressKey);
// - digits are terminals, as windows are in screen and tmux: Ctrl-A 0 or
//   Ctrl-Shift-0 is the console, terminal 0; 1 to 9 (after Ctrl-A, and with
//   Ctrl-Shift) are the other terminals (wterms.ts), each a tab of a
//   Terminal window (termtabs.ts): a digit shows its tab and focuses its
//   window. Ctrl-A n or c (as in tmux and screen) opens a new terminal as a
//   tab of the Terminal window that last had the focus, Ctrl-A N one in a
//   new Terminal window, and Ctrl-A x closes the current one; Ctrl-A y
//   copies diagnostics. Terminals send nothing for Ctrl-Shift-digit, and
//   browsers do not use it;
// - Ctrl-A o opens the app launcher (launcher.ts), or closes it; so do
//   ⌘K on Apple devices (free there: the terminal sends nothing for ⌘) and
//   Ctrl-Shift-O everywhere (Ctrl-K is readline's kill-line, so not that);
// - Ctrl-A p opens the guest preview's Browser window (preview.ts), brings
//   it to the front, or minimizes it when it is in front;
//   Ctrl-A d brings the guest's Display window to the front (display.ts
//   toggleDisplay), or minimizes it when it is in front;
//   Ctrl-A w brings the top Wayland app's window to the front (wayland.ts),
//   or, when one has the focus, the window under the Wayland windows
//   (winmenu.tsx toggleWayland);
//   Ctrl-A z suspends at once (session.ts: Resume, or the next load, resumes it);
// - Ctrl-A and an arrow key snaps the focused window (wm.ts snapKey,
//   wmsnap.ts nextTile): left and right to that half, up and down between
//   a half and its quarters, up maximizes, down restores (not in compact
//   mode). These are the desktop's own window commands (snap-*), named by
//   their arrows.
// Ctrl-A s, g, i, l, e, ? and , open the system apps (sysapps.ts: System and
// Settings) on a section; in their windows Esc closes the window (DIALOG_KEYS).
//
// The digits 1 to 9 are hidden commands (terminal-1 to terminal-9), so they
// take their keys and chords but are listed apart (prefixBindings(), Settings).
// The prefix's armed state is the dispatch's (desktop.shortcuts.armed$), which
// ui.ts mirrors into the UI store (prefix) for the chrome.
// The listener is on window in the capture phase and is added before
// display.ts adds its own, so the shortcuts work while a program holds the
// evdev keyboard (X, games) too.
import type { Command as DesktopCommand } from "./core/index.ts";
import { openAbout } from "./components/About.tsx";
import { toggleDisplay } from "./display.ts";
import { KW } from "./kw.ts";
import { toggleLauncher } from "./launcher.ts";
import { togglePreview } from "./preview.ts";
import { appOf, closeApp, openSection, openSettings } from "./sysapps.ts";
import { ui$ } from "./store.ts";
import { closeTerminal, newTerminal, newTerminalWindow, selectTerminal } from "./terminals.ts";
import { waylandFocused } from "./wayland.ts";
import { toggleWayland } from "./winmenu.tsx";
import { APPLE, desktop } from "./wm.ts";

const shortcuts = desktop.shortcuts, registry = desktop.commands;

/** macOS, iOS, iPadOS: ⌘J is the prefix and ⌘ keys run commands (wm.ts gives the desktop its keys). */
export { APPLE };
export const PREFIX = shortcuts.prefix!;
/** The prefix as the armed indicator shows it. */
export const PREFIX_SHORT = APPLE ? "⌘J" : "^A";
/** The modifiers of the commands' chords (Command.combos: Ctrl+Shift and a key). */
export const CHORD = "Ctrl-Shift";

/** A command's stable name: the chrome finds its key by it (keyFor()). */
export type CommandId =
	| "console" | "new-tab" | "new-window" | "close-tab"
	| "system" | "settings" | "storage" | "env" | "log" | "errors" | "keys"
	| "display" | "wayland" | "launcher" | "preview" | "copy" | "reboot" | "suspend" | "about"
	| "snap-left" | "snap-right" | "snap-up" | "snap-down";

/**
 * What a command acts on, for the shortcuts HUD's tints (KeysHud.tsx): the
 * terminals, the windows (snap, bring to the front), the apps and the
 * system's views, the machine itself (suspend, reboot).
 */
export type CommandGroup = "term" | "window" | "app" | "machine";

/** A command as the page lists it: the desktop's (core/commands.ts), with its id, group, keys and brief always given. */
export interface Command extends DesktopCommand {
	id: CommandId;
	group: CommandGroup;
	/** After the prefix; the first is the one the chrome shows. */
	keys: readonly string[];
	/** Its word on its key in the shortcuts HUD while the prefix is armed (KeysHud.tsx; a short one: it is drawn on a key cap). */
	brief: string;
}

/**
 * The page's commands, after the prefix, and the chords. The runs call
 * through arrows: the modules they call may import this one (KeyHint.tsx),
 * so their bindings are read when a key is pressed, not when this table is
 * made. The window commands (snap-*) are the desktop's.
 */
const PAGE: Command[] = [
	{ id: "console", group: "term", keys: ["0", "t"], combos: ["Ctrl+Shift+Digit0"], label: "Terminal 0: the console", brief: "console", run: () => selectTerminal(0) },
	{ id: "new-tab", group: "term", keys: ["n", "c"], label: "New terminal tab (1 to 9: its own shell) in the current Terminal window", brief: "new tab", run: () => newTerminal() },
	{ id: "new-window", group: "term", keys: ["N"], label: "New Terminal window, with a new terminal in it", brief: "new window", run: () => newTerminalWindow() },
	{ id: "close-tab", group: "term", keys: ["x"], label: "Close the current terminal tab (asks first)", brief: "close", run: () => void closeTerminal() },
	{ id: "system", group: "app", keys: ["s"], label: "System: the state, the boot, the environment", brief: "system", run: () => openSection("status") },
	{ id: "settings", group: "app", keys: [","], label: "Settings: the machine, distro, storage, network, display, session", brief: "settings", run: () => openSettings() },
	{ id: "storage", group: "app", keys: ["g"], label: "Settings, Storage: the data disk", brief: "disk", run: () => openSection("storage") },
	{ id: "env", group: "app", keys: ["i"], label: "System, Environment: browser, memory, storage, JIT", brief: "memory", run: () => openSection("env") },
	{ id: "log", group: "app", keys: ["l"], label: "System, Kernel log", brief: "log", run: () => openSection("log") },
	{ id: "errors", group: "app", keys: ["e"], label: "System, Errors", brief: "errors", run: () => openSection("errors") },
	{ id: "keys", group: "app", keys: ["?"], combos: ["Ctrl+Shift+Slash"], label: "Settings, Keyboard: this list", brief: "keys", run: () => openSection("keys") },
	{ id: "display", group: "window", keys: ["d"], label: "The display: bring its window to the front, or minimize it", brief: "display", run: () => {
		if (ui$().get().display.attached) toggleDisplay();
		else KW.ui!.toast("No program has the display open");
	} },
	{ id: "wayland", group: "window", keys: ["w"], label: "Switch between the Wayland apps' windows and the other windows", brief: "wayland", run: () => {
		if (ui$().get().wayland.attached || waylandFocused()) toggleWayland();
		else KW.ui!.toast("No Wayland app runs: wland CMD in a terminal starts one (the launcher's foot)");
	} },
	{ id: "launcher", group: "app", keys: ["o"], combos: APPLE ? ["Meta+KeyK", "Ctrl+Shift+KeyO"] : ["Ctrl+Shift+KeyO"], label: "Apps: the launcher (again closes it)", brief: "apps", run: () => toggleLauncher() },
	{ id: "preview", group: "app", keys: ["p"], label: "Browser: a web server in the guest (the last port, or 8000; in front, minimizes it)", brief: "browser", run: () => togglePreview() },
	{ id: "copy", group: "app", keys: ["y"], label: "Copy diagnostics", brief: "copy", run: () => KW.ui!.copyDiagnostics() },
	{ id: "reboot", group: "machine", keys: ["r"], label: "Reboot (asks first)", brief: "reboot", run: () => KW.ui!.confirmReboot() },
	{ id: "suspend", group: "machine", keys: ["z"], label: "Suspend: save the system in this browser and stop (Resume, or the next load, resumes it)", brief: "suspend", run: () => KW.ui!.suspend() },
	{ id: "about", group: "app", keys: ["a"], label: "About: credits and the build (in Settings)", brief: "about", run: () => openAbout() },
];

/** Terminals 1 to 9: a digit after the prefix, or Ctrl-Shift and the digit (hidden: listed apart). */
const TERMINALS: DesktopCommand[] = Array.from({ length: 9 }, (_, i) => ({
	id: `terminal-${i + 1}`, group: "term", keys: [String(i + 1)], combos: [`Ctrl+Shift+Digit${i + 1}`], hidden: true,
	label: `Terminal ${i + 1}`, brief: `terminal ${i + 1}`, run: () => selectTerminal(i + 1),
}));

const unregister = registry.register([...PAGE, ...TERMINALS]);
import.meta.hot?.dispose(unregister);

/**
 * The commands the page lists (Settings' Keyboard section), in order: its
 * own, then the desktop's other shown commands (the window commands).
 */
export const COMMANDS: readonly Command[] = [
	...PAGE,
	...(registry.list().filter((c) => !c.hidden && !PAGE.includes(c as Command) && !TERMINALS.includes(c)) as Command[]),
];
const order = (c: DesktopCommand): number => COMMANDS.indexOf(c as Command);

/** The command with this id. */
export const command = (id: CommandId): Command => registry.get(id) as Command;
/** A command's key after the prefix, as the chrome shows it (its first). */
export const keyFor = (id: CommandId): string => registry.keyFor(id)!;
/** Terminal n's key after the prefix: its digit (0 is the console's command). */
export const terminalKey = (n: number): string => (n === 0 ? keyFor("console") : String(n));
/** The command's keys without the prefix, as shown: ⌘ and a key on Apple devices, the Ctrl-Shift chord. */
export const directKeys = (c: Command): string[] => shortcuts.directKeys(c);

/**
 * A key bound after the prefix: a command's (`alias`: not its first key),
 * or a digit 1 to 9, terminal `term`.
 */
export type Binding =
	| { key: string; group: CommandGroup; cmd: Command; alias: boolean; term?: undefined }
	| { key: string; group: "term"; term: number; cmd?: undefined; alias?: undefined };

/**
 * Every key bound after the prefix, as the dispatch reads them (the
 * desktop's bindings(), in COMMANDS' order: a key a command before it took
 * is left out, hidden commands too), then the digits 1 to 9 that the
 * terminals' commands have. The shortcuts HUD draws these (components/KeysHud.tsx).
 */
export function prefixBindings(): Binding[] {
	const out: Binding[] = registry.bindings()
		.sort((a, b) => order(a.command) - order(b.command))
		.map((b) => { const cmd = b.command as Command; return { key: b.key, group: cmd.group, cmd, alias: b.alias }; });
	for (let n = 1; n <= 9; n++) if (registry.byKey(String(n)) === TERMINALS[n - 1]) out.push({ key: String(n), group: "term", term: n });
	return out;
}

/**
 * Disarm the prefix and run what `key` does after it (a command's key, as
 * the table names it: ← for ArrowLeft; a digit 1 to 9: that terminal);
 * false when nothing is bound to it. The key after the prefix and a click
 * on a key of the shortcuts HUD (KeysHud.tsx) both come here (the desktop's
 * shortcuts.runKey()).
 */
export const runKey = (key: string): boolean => shortcuts.runKey(key);

/** In the system apps' windows (Settings, System), without the prefix. */
export const DIALOG_KEYS: Array<[string, string]> = [
	["↑ ↓  ← →", "Previous, next section (on the section list; in a narrow window's menu, then Enter)"],
	["Home  End", "First, last section"],
	["Tab  ⇧Tab", "Move between the list and the controls"],
	["Esc", "Close the section menu, else the window (focus goes back where it was)"],
];

/** A key code as the Keys tab shows it: KeyO is O, Digit0 is 0, Slash is /. */
export { codeLabel } from "./core/index.ts";
const swallow = (e: KeyboardEvent) => { e.preventDefault(); e.stopImmediatePropagation(); };
const plain = (e: KeyboardEvent) => !e.ctrlKey && !e.altKey && !e.metaKey;

/**
 * Install the desktop's dispatch (wm.ts: its options leave the confirm
 * dialog's keys alone, make Ctrl-A select all in a field with text, and
 * toast an unbound key), with the page's keys that are no shortcut after it:
 * Esc closes the paste dialog, and a system app's window.
 */
export function installShortcuts(): () => void {
	const ui = KW.ui!, $ = ui$();
	return shortcuts.install({
		fallback(e) {
			if ($.get().pasteOpen) {
				if (e.key === "Escape") { swallow(e); ui.closePaste(); }
				return;
			}
			// In a system app's window (not a terminal's): Esc closes it. Other keys work as usual there
			// (display.ts and boot.ts leave keys typed in .kw-app to it, not to the guest: focus.ts ownsKeys).
			const app = appOf(e.target as Element | null);
			// Not during a window move: its Esc puts the window back (wm.ts); nor in a modal part of the window
			// (a narrow window's section drawer, SplitView.tsx), whose own Esc closes it.
			if (app && e.key === "Escape" && plain(e) && !e.shiftKey && !(e.target as Element).closest('select, [aria-modal="true"]') && !document.documentElement.classList.contains("wm-dragging")) { swallow(e); closeApp(app); }
		},
	});
}
