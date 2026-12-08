// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// The page's desktop core: the headless parts of its desktop (window
// manager, commands and shortcuts, app registry, Dock pins, small stores),
// which wm.ts binds to React and the page's DOM. No UI, no CSS, no
// dependencies, nothing of the SDK (js/) but types; DOM only in dom.ts and
// webStorage(), and only when called, so test/desktop.test.ts runs it under
// plain Node.

export { createDesktop } from "./desktop.ts";
export type { Desktop, DesktopContext, DesktopOptions, Machine, MachineExit, MachineState, Unavailable, WindowCommandId } from "./desktop.ts";
export { DEFAULT_H, DEFAULT_W, DRAG_THRESHOLD, MIN_H, MIN_W, createWindowManager } from "./wm.ts";
export type { AnyWindowSpec, Drag, DragInfo, Edge, Frame, Geom, Point, SnapPreview, WindowManager, WindowManagerOptions, WindowMeta, WindowPatch, WindowSpec, WmState, WmWindow } from "./wm.ts";
export { SNAP_CORNER, SNAP_EDGE, SNAP_GAP, anchorTile, nextTile, tileRect, zoneAt } from "./snap.ts";
export type { Arrow, Rect, Size, Snap, Zone } from "./snap.ts";
export { attachWorkspace, followDrag, startMove, startResize } from "./dom.ts";
export type { FollowOptions, Press } from "./dom.ts";
export { codeLabel, comboLabel, createCommands, createShortcuts, isApple, matchCombo } from "./commands.ts";
export type { Binding, Combo, Command, CommandRegistry, CommandsOptions, KeyInput, KeyResult, Shortcuts, ShortcutsOptions } from "./commands.ts";
export { createAppRegistry, defineApp, defineGroup } from "./apps.ts";
export type { App, AppContext, AppDef, AppFeature, AppIcon, AppMeta, AppNeeds, AppRegistry, AppRegistryOptions, AppRunner, Group, GroupDef } from "./apps.ts";
export { createPins, pinKey, pinTarget } from "./pins.ts";
export type { Pin, PinTarget, Pins, PinsOptions, PinsState } from "./pins.ts";
export { memoryStorage, webStorage } from "./storage.ts";
export type { DesktopStorage, WebStorageOptions } from "./storage.ts";
export { createStore, select } from "./store.ts";
export type { Listener, ReadonlyStore, Store } from "./store.ts";
