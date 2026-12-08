// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// Opera: the Chromium-based browser (proprietary, freeware), from Opera's
// apt repository (deb.opera.com, which has arm64 builds of opera-stable),
// as a window on the page's Wayland desktop (wayland.ts). Debian only.
// The repository is set up here (with sudo) rather than by the package:
// its signing key, Opera's 2025 archive key (rsa3072, 6C86 BE21 4648 3766
// 80CA 957B 11EE 8C00 B693 A745, expires 2027-05-19, which signed the
// repository on 2026-12-04; the package's postinst carries it too), and a
// deb822 source under a name of our own. The package's postinst, which
// would add its own source (debconf asks, and the image answers its default,
// yes), sees ours as configured elsewhere and leaves it; it still writes
// its keys into /etc/apt/trusted.gpg.d and /usr/share/keyrings and its
// daily cron job that refreshes them. The repository is not mirrored
// (config.ts DEFAULT_ROUTES): apt fetches it over https through Wisp. The
// image's package lists do not know the package, so the installer's first
// apt-get install fails and its retry after apt-get update installs it
// (launcher.ts installScript()). About 160 MiB to download and 580 MiB
// installed (the repository's index, 2026-12-07), besides its Qt 5 and the
// other Debian libraries it needs. Its wrapper reads no flags file like
// Debian's chromium (/etc/chromium.d), so the command names Wayland and dark
// mode itself; Mesa's EGL lets its GPU process run on guest GL (virgl), as
// for Chromium (chromium.ts). It reads the GNOME wallpaper setting at
// start and GLib aborts it (status 133, "Settings schema
// 'org.gnome.desktop.background' is not installed") without its schema,
// gsettings-desktop-schemas, which the package does not depend on. Its
// desktop integration starts Debian's Qt 5, which aborts it (status 134,
// "Could not find the Qt platform plugin \"wayland\"") without Qt 5's
// Wayland plugin, qtwayland5, which it does not depend on either (the
// guest's QT_QPA_PLATFORM falls back to xcb, and there is no X). It runs
// in a session bus of its own and without background requests, as Chromium
// does (the failed system bus connections it logs are harmless).
import type { TerminalApp } from "../types.ts";

/** Opera's 2025 archive key, from the opera-stable package's postinst (armored). */
const KEY = `-----BEGIN PGP PUBLIC KEY BLOCK-----

mQGNBGgrEnABDAC3S++y9OPF79pFJApWv5Ke0czoirWLN7a0rzScY2v+9LYWYVfU
XrZkDoVLJrxI6U/WvNbLqyrsyg9D9jZNksp0x5K9Fe9Phr6xAdRrpdmXu5xYGpBP
5dKUYNhBL0JoXszEon84L1I/jfT1Xq81FGltGY/lw6q+GDbuTh3w+qyLF5xM1sfG
nArKxsmq3HGy67qzV7nDL2aUiTHDOC5Jti6XrHqNFBuj1R2yNhgBAEgaQblcS2fQ
nZ7X/PFFTNQZKD0FBVa8XycavQMFBlPGguBBTn4+tbZPIm8B8M/YKTs2fokR3EIV
rqzWVRYghVd+7U02ho6hZJZd28wMnWz8JPr5qjCWT0tNrtKeJ1w9SoIwXgQMX5Sz
lkHKq+az31D3z3orCWdKTUNnmVAA+CGFWFHLZ3C/JPAK3rUgLrNGDzvD205dKBa/
aiNg8sQGLuUQUNt093RE1UmluCU8aamxyj3hx8pw/+Yi/hJsj1yFspfE6DvjRxfB
MqW2oDZUjfddw2cAEQEAAbRGT3BlcmEgU29mdHdhcmUgQXJjaGl2ZSBBdXRvbWF0
aWMgU2lnbmluZyBLZXkgMjAyNSA8cGFja2FnZXJAb3BlcmEuY29tPokB1AQTAQoA
PhYhBGyGviFGSDdmgMqVexHujAC2k6dFBQJoKxJwAhsDBQkDwmcABQsJCAcDBRUK
CQgLBRYCAwEAAh4BAheAAAoJEBHujAC2k6dFTl8L/2wRJyiBeCmCFRmGERs2S/OK
AoyqpRyBpFd1znGEzpGDWYZaurJVCDP56xH7u0fucpw3hLcXiF2YPBPudKzGmzwG
8nmiuMvhtk85FSDgd1LKaTFSaeF2uPmEMtABqoFh3xR+uDYqCg4f3Tfm327okxTv
c4Z1MyRE6LDUAkZWJUTe75KB/o7MMuigdQqV2+D565VBf3kPRnTLNH03zhA9ziQ8
RExQ2XFTEqJqLguj9uMQBYZD+JMCg9qrUeiJ4rfeTuYH3erKvlfqq99Cv/N+UpQ9
KHMtnj7ISRJk1Yo2FdjncH7bMUbwbCrLfQ8HILPe8mhcoe7BnupXb/7wQqkrkdIN
r7mQkv97cNY0iHoZJyOEgbYOFPL5prDrkLVpeaR5DlkOfyNKniu/Lb2AZneyyDxb
Xr4E+SfkqD/3VwoggrAcggivHzlNbxScb/2rOy7lSRrK+kihppPnmqE9v5qpp66h
NORcB12GKDrQjp4nL0JZxt8P/7ItW96CuLpYzN3/NLkBjQRoKxJwAQwA1Tc39eMU
NLb+s0pUlh1VRERDUeqjK+75Gepuz5IVYkEprGrervmb4cJT48wd5R63oke76cPt
tjbYgs11akh1P2ezg4A6ccCqzERBIGRT+NAGyDWlNilIauHcYE8fH9qbuFAVxhR9
nVB34Pml2PLO8lRMqxYjljuFM36/nJTryyrwm/6mpkg9fAqr/UlmN5UATrwjdtz1
5NaRoeetHAxwz4KFM50NoZw99Y97f/Oc6muC7iLii+ARyjB5XGvvkQ6EHeNEcLQk
x3/heaBb3R92qD5axtrGFECEYCHDgZ0kv7kTgkQwhAIxioRjKEHy8i852twZdgJq
R+JS+oFfUjj77nrQ5E9HdDBkJXHnwDpAIOq/UVTvCqnYkQtrmUFzQnnmHbE7dzq1
x2wtmz+7rr4BiYIA4KkagoHQwKg34dww1aJySKHmBCQ8yX8wIqYW1iqSrB1+ppSr
TCSSLYnhT2dFfXGlPtnC8Y/ajF5pkWqwDN75f2WITWb6P6mVJX12v+vXABEBAAGJ
AbwEGAEKACYWIQRshr4hRkg3ZoDKlXsR7owAtpOnRQUCaCsScAIbDAUJA8JnAAAK
CRAR7owAtpOnRX9hDACItlWiEOlpPqMFsm/8EHehsU3uzjV3vwrZtng2mT231QI+
/ynWX01tHalXtUa3LnXVqz/QBQo5s3LZRBT8ypc/CDluzzMDPI8WpBWIKHcLBhyT
FeRA54KzukJgnc/Mz8crQoFM0o90VL4S+8OylyV7bNrTz4T79P+0EhiapQE40a6t
0MIUX/6DVfjyFAla5wmnuFLRD6Q9S71e/mxihKcpunm6ElFLgYII9MJ85QDRAWiN
c7o41HS0kRCe2IKJ997axAS9ehn8WbKy8pbvbnqSXzHU65rhXO9TNM/Qh7z9CoIM
Oq78pOY9r2N4ANGKtxRu9td/tOCII7XqnAnbLo6R1B8TJ+ZWy3Y5M0IQ0ehbyG0U
K1hsUWWMSlh478skq/+XhsVyycX0K0M6pjFP2rE4ljqCoZ6EHiZLaqOQoOx1D4ge
V+DxbAResoeRYkCpDs/KMOGInQjVIm5o9Wm4kT3HvvLAK7XyXQcDviicRj/pPjzo
mSKR/mRTQsrL8HcFdcc=
=BqLw
-----END PGP PUBLIC KEY BLOCK-----
`;

/** The source the package's postinst writes, under our name and with our key. */
const SOURCES = `Types: deb
URIs: https://deb.opera.com/opera-stable/
Suites: stable
Components: non-free
Architectures: arm64
Signed-By: /etc/apt/keyrings/opera.asc
`;

export default {
	id: "opera",
	title: "Opera",
	desc: "The Chromium-based browser, from Opera's apt repository, in a window on the page (a large install)",
	// Opera's mark: a ring round a tall oval (crafted).
	icon: { svg: '<path fill-rule="evenodd" d="M12 2a10 10 0 1 0 0 20 10 10 0 0 0 0-20Zm0 2.7c-2.1 0-3.8 3.3-3.8 7.3s1.7 7.3 3.8 7.3 3.8-3.3 3.8-7.3-1.7-7.3-3.8-7.3Z"/>' },
	colors: ["#f87171", "#7f1d1d"],
	needs: { net: true, wayland: true },
	packages: { debian: ["opera-stable", "gsettings-desktop-schemas", "qtwayland5", "libegl1", "libegl-mesa0", "fonts-liberation", "dbus-daemon"] },
	files: {
		"/etc/apt/keyrings/opera.asc": KEY,
		"/etc/apt/sources.list.d/opera.sources": SOURCES,
	},
	commands: ["dbus-run-session -- opera --ozone-platform=wayland --force-dark-mode --no-first-run --no-default-browser-check --disable-background-networking"],
} satisfies TerminalApp;
