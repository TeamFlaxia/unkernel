<!-- SPDX-License-Identifier: MIT -->
<!-- Copyright (C) 2026 Pooya Parsa <pooya@pi0.io> -->

# Third-party material in the android theme

The theme's code and stylesheet are MIT (this repository). It vendors two
groups of files, imported through Vite from this directory, so they load
only with the theme. It also takes design values (numbers and colours, not
files) from the sources in the second table.

## Vendored files

| Files | Project | Version | Licence | Size |
| --- | --- | --- | --- | --- |
| `assets/symbols/*.svg` (29 icons) | [Material Symbols](https://github.com/google/material-design-icons), Rounded, weight 400, not filled, 24 px (`symbols/web/<name>/materialsymbolsrounded/<name>_24px.svg`) | google/material-design-icons commit `6d7ca43bd6e6668531a00fcaca06d921b63dd716` | Apache-2.0 (`assets/symbols/LICENSE`) | 15,278 bytes |
| `assets/fonts/flex-sans-latin.woff2` | [Google Sans Flex](https://github.com/googlefonts/googlesans-flex) v5.000 (tag commit `cedf1e9cef08ddf33d711dd259601ea3017b7cd4`), as shipped in google/fonts `ofl/googlesansflex` at commit `fa826bb2a3e26df8c1bee99351fc0d039aeed7d2` | 5.000 | SIL OFL 1.1, no Reserved Font Name (`assets/fonts/OFL.txt`) | 47,028 bytes |

The icons are copied byte for byte. They are used as CSS masks (`icons.tsx`),
so they take the text colour.

The font is modified (OFL section 1, "Modified Version"):
- instanced with fontTools' `varLib.instancer`, pinning `slnt=0 wdth=100
  ROND=0 opsz=18` and keeping `wght` from 300 to 800;
- subset with `pyftsubset` to Basic Latin, Latin-1, Latin Extended-A, general
  punctuation and a few symbols (the euro, the trademark sign, arrows, the
  minus), keeping the `kern liga calt tnum case ccmp locl mark mkmk` features;
- saved as WOFF2.

The stylesheet names it `kw-android-sans`, not the upstream name. The
project's TRADEMARKS.md restricts use of the "Google" marks, so no visible
text calls it by that name. The font's own name table is left as upstream
wrote it.

The vendored files total 78,151 bytes, licence texts included.

## Design values (nothing copied)

| Values | Source | Version | Licence |
| --- | --- | --- | --- |
| The tonal colour scheme (seed `#6750A4`, the baseline dark and light roles), the type scale, shapes, motion durations and easings, the Expressive springs, and component sizes (app bars, tabs, menus, dialogs, sheets, the search bar, the snackbar, switches, radio buttons, lists, buttons) | Compose Material3 tokens, `compose/material3/material3/src/commonMain/kotlin/androidx/compose/material3/tokens/*.kt` | androidx/androidx commit `76990c62ac531d3642e624e35eeadfe2298505b7` | Apache-2.0 |
| The status bar, the gesture handle (108 x 4 dp, 10 dp from the bottom), Quick Settings tiles and corners, notification corners | AOSP `frameworks/base` `core/res/res/values/dimens.xml` and `packages/SystemUI/res/values/dimens.xml` | branch `main`, fetched 2026-12-02 (no commit pinned) | Apache-2.0 |
| The home screen and all-apps metrics (the search field, overview task margins) | AOSP `packages/apps/Launcher3` `res/values/dimens.xml` and `quickstep/res/values/dimens.xml` | branch `main`, fetched 2026-12-02 (no commit pinned) | Apache-2.0 |

The Expressive springs (damping 0.8, stiffness 380, and 0.6, 800) are
sampled into CSS `linear()` easings. The default wallpaper is this theme's
own: gradients drawn in the scheme's colours.

## Not included

There are no Google or Android logos, product icons, wallpapers or
trademarks. No visible text names Google products: the theme's name
"android" is the one in the theme registry. The app icons on the home
screen are the page's own (`components/icons.tsx`, MIT).
