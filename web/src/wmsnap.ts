// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// Window snapping's geometry: the core's (core/snap.ts, whose top
// describes the tiles, the zones and the keys), for the page's modules
// (components/SnapPreview.tsx, wayland/host.ts).
export { SNAP_CORNER, SNAP_EDGE, SNAP_GAP, anchorTile, nextTile, tileRect, zoneAt } from "./core/index.ts";
export type { Arrow, Rect, Size, Snap, Zone } from "./core/index.ts";
