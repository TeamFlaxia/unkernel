<!-- SPDX-License-Identifier: MIT -->
<!-- Copyright (C) 2026 Pooya Parsa <pooya@pi0.io> -->

# Third-party files in the KDE Plasma theme

The theme's code (`*.tsx`, `*.ts`, `theme.css`) is MIT, as the rest of
`web/`. Its colours and sizes follow KDE's Breeze colour schemes, Breeze's
window decoration metrics and Plasma's Breeze style; none of those files are
copied. The Terminal windows' toolbar and tab bar follow Konsole's defaults
(`konsole` master `3552115`: `src/settings/konsole.kcfg`,
`desktop/konsoleui.rc`, `src/widgets/ViewContainer.cpp`) and Breeze's widget
style (`breeze` master `5948fd7`: `kstyle/breezemetrics.h`,
`breezestyle.cpp`, `breezehelper.cpp`); nothing of them is copied either. A
narrow window's section drawer follows Kirigami's modal global drawer
(`kirigami` master `93e4921`: `src/templates/OverlayDrawer.qml`,
`src/controls/OverlayDrawer.qml`, `GlobalDrawer.qml`,
`private/EdgeShadow.qml`, `src/platform/units.cpp`: its width, motion, dim
and shadow); nothing of it is copied. The files in `assets/` come from these sources, unchanged unless
noted.

## `assets/icons/`: Breeze icons

- Source: KDE breeze-icons, tag `v6.32.0`
  (<https://invent.kde.org/frameworks/breeze-icons>, GitHub mirror
  `KDE/breeze-icons`), from `icons/` (22 px `*-symbolic` icons; 16 px for
  `arrow-up`, `go-previous` and `search`). Symlinks resolved to their target
  files, renamed to the names used here.
- Licence: LGPL-3.0-or-later, with the clarification in breeze-icons'
  `COPYING-ICONS` that the exception in section 5 covers using the icons in
  a GUI. Copyright (C) 2014 Uri Herrera and others.
- Files:
  - `applications-{all,development,games,graphics,internet,multimedia,other,science,system,utilities}-symbolic.svg`
  - `arrow-up-symbolic.svg`, `bookmarks-symbolic.svg`, `compass-symbolic.svg`,
    `computer-symbolic.svg`, `configure-symbolic.svg`,
    `go-previous-symbolic.svg`, `help-about-symbolic.svg`,
    `network-server-symbolic.svg`, `search-symbolic.svg`,
    `system-reboot-symbolic.svg`, `system-suspend-symbolic.svg`,
    `user-desktop-symbolic.svg`, `utilities-terminal-symbolic.svg`,
    `window-pin-symbolic.svg`
  - `tab-new-symbolic.svg`: `icons/actions/22/tab-new.svg` (Konsole's New
    Tab button)
  - `start-here-kde-symbolic.svg`: breeze-icons'
    `places/22/folder-activities.svg` (the KDE "dots and chevron" glyph
    that `start-here-kde-symbolic` shows in Plasma 6).

## `assets/fonts/noto-sans-latin-wght-normal.woff2`: Noto Sans

- Source: `@fontsource-variable/noto-sans` 5.3.0 (npm, via jsDelivr), the
  Latin subset of the variable weight axis, upright.
- Licence: SIL Open Font License 1.1. Copyright 2022 The Noto Project
  Authors (<https://github.com/notofonts/latin-greek-cyrillic>).

## `assets/wallpaper/hanabi-{light,dark}.webp`: "Hanabi"

- Source: KDE breeze, tag `v6.8.4` (<https://invent.kde.org/plasma/breeze>),
  `wallpapers/Next/contents/images/5120x2880.png` (light) and
  `wallpapers/Next/contents/images_dark/5120x2880.png` (dark): Plasma 6.8's
  default wallpaper.
- Changed: scaled to 2560x1440 and encoded as WebP (quality 78).
- Licence: CC-BY-SA-4.0 (the wallpaper's `metadata.json`). "Hanabi" by
  Krystian Zajdel. These two WebP files, as adaptations, are under
  CC-BY-SA-4.0 as well.
