# Third-party material in the GNOME theme

The GNOME theme's code (`*.tsx`, `*.ts`, `theme.css`) is MIT, like the rest of
`web/`. It is written for this page. It uses no upstream code, only measurements
and colour values read from the GNOME sources listed below. The files in
`assets/` are copied from GNOME projects. They keep their own licences, and the
modifications made to them are listed here. All sources are at
`https://gitlab.gnome.org/GNOME/<project>`.

| Project | Version (commit) | Used for | Licence |
| --- | --- | --- | --- |
| gnome-shell | 50.6 (`f56828ce31c9c68a808ee63692368d36802c95dc`) | values from `data/theme/gnome-shell-sass` (colours, sizes, radii) and `js/ui` (overview, dash and window-picker layout constants and arithmetic, ported in `layout.ts`) | GPL-2.0-or-later (sass: LGPL-2.1-or-later) |
| libadwaita | 1.9.4 (`dfc1d654639d3160c3689597274cb537f164c25d`) | values from `src/stylesheet` (colours, header bar, window, button, dialog metrics) | LGPL-2.1-or-later |
| libadwaita | main, 1.11.alpha (`494d9fc`) | the tab bar: values from `src/stylesheet/widgets/_tab-view.scss`, `_toolbars.scss`, `adw-tab.c`, `adw-tab-box.c` (sizes, spacing, colours, the close button and separator rules) | LGPL-2.1-or-later |
| libadwaita | main, 1.11.alpha (`494d9fc`) | a narrow window's section drawer (AdwOverlaySplitView collapsed): values from `adw-overlay-split-view.c` (the sidebar's width, the spring), `src/stylesheet/_drawing.scss` (the dimming, the shadow) and `widgets/_sidebars.scss` (the overlay pane) | LGPL-2.1-or-later |
| ptyxis | main (`eea23bd`) | the layout of a Terminal window from `src/ptyxis-window.ui` and `ptyxis-window.c` (header bar buttons, when the tab bar shows) | GPL-3.0-or-later |
| adwaita-icon-theme | 50.0 (`551245ae75fdc42cde42a8cf24ca2ccab9d3a815`) | `assets/icons/*-symbolic.svg` | LGPL-3.0 or CC-BY-SA-3.0 US |
| adwaita-fonts | 50.0 (`bd828c71418f7ae3af76687d6ca2a809111770f2`) | `assets/fonts/AdwaitaSans-Regular.woff2`, `assets/fonts/AdwaitaMono-Regular.woff2` | SIL OFL 1.1 |
| gnome-backgrounds | 50.0 (`b688c27680e968afe0c314ff3fe45d0b39fb5e2f`) | `assets/backgrounds/adwaita-l.webp`, `assets/backgrounds/adwaita-d.webp` | CC-BY-SA-3.0 US |

## assets/icons

There are 54 symbolic icons from adwaita-icon-theme
(`Adwaita/symbolic/*/<name>-symbolic.svg`; `tab-new-symbolic.svg`, Ptyxis's
New Terminal button, and `sidebar-show-symbolic.svg`, the section drawer's
button, from `Adwaita/symbolic/actions/`), copied unmodified. Copyright: the
GNOME Project. The icon theme is dual-licensed under LGPL-3.0 or Creative
Commons Attribution-Share Alike 3.0 United States, and this page uses it under
CC-BY-SA-3.0 US. They are drawn as CSS masks in the text colour (`icons.tsx`; the drawer's button in `theme.css`).

## assets/fonts

- **Adwaita Sans** (`sans/AdwaitaSans-Regular.ttf`, a variable font): the
  optical-size axis is pinned to 14 with fontTools' instancer, and the weight
  axis (100-900) is kept.
- **Adwaita Mono** (`mono/AdwaitaMono-Regular.ttf`).

Both fonts are subset with fontTools to Latin, Latin Extended, Greek, Cyrillic,
general punctuation, currency, letterlike symbols, arrows, maths and technical
symbols, box drawing, blocks, geometric shapes, dingbats, Braille and the
Powerline range. The subset keeps the default layout features plus `tnum` and
`case`, and is saved as WOFF2.

Copyright: The Inter Project Authors and Renzhi Li (Belleve Invis) for the
upstream designs (Inter, Iosevka), and Jamie Gravendeel and Florian Müllner
for Adwaita Fonts. Licensed under the SIL Open Font License 1.1
(https://openfontlicense.org). The subsets are Modified Versions under the OFL.
Adwaita Fonts declares no Reserved Font Name, so the family names are kept.

## assets/backgrounds

These are GNOME's default wallpaper "Adwaita", the light (`adwaita-l.jxl`) and
dark (`adwaita-d.jxl`) versions, from `backgrounds/`. They are converted from
JPEG XL at 4096x4096 to WebP at 2560x2560, quality 78. Copyright: the GNOME
Project. Licensed under CC-BY-SA-3.0 US (the converted files are under the same
licence).
