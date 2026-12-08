<!-- SPDX-License-Identifier: MIT -->
<!-- Copyright (C) 2026 Pooya Parsa <pooya@pi0.io> -->

# Third-party material in the ios theme

The theme vendors nothing. Nothing of Apple's is included: no SF fonts, no
SF Symbols, no Apple wallpapers, no Apple logo and no Apple images. Nothing
was downloaded from Apple to build it.

- Icons: every glyph in `icons.tsx` (chevrons, the close cross, plus,
  ellipsis, search, moon, the Control Center's sliders, the pause and power
  glyphs and the rest) is drawn for this theme as SVG paths, under this
  repository's MIT licence. App icons are the page's own
  (`components/icons.tsx`, MIT).
- Type: the system font stack (`-apple-system, BlinkMacSystemFont`, then the
  page's own font and `system-ui`). The device supplies the font; nothing
  is bundled.
- Wallpaper: the default is this theme's own gradient (`theme.css`).
- Metrics: point sizes follow the numbers Apple publishes in its Human
  Interface Guidelines (the 44 pt navigation bar, 44 pt rows, 51 x 31 pt
  switches, 32 pt segmented controls, 17/15/13 pt text, 270 pt alerts).
  Colours are the published system colour values. No assets were taken.
- Names: the visible text uses neutral names (Control Center, All Apps,
  Home indicator). The theme's name "iOS" is the one in the theme registry.
