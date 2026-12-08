#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
# The desktop data disk: a kwdata image with the Debian image's Firefox (and
# its GL stack) and OpenCode installed in its overlay upper, encoded as
# kwsparse (js/core/kwsparse.ts) and shipped as a release asset. The page
# offers it as the data disk template (js/core/devices.ts DataDiskSpec), so
# a first boot that takes it has both apps without an install, while the
# base debian.erofs stays as it is. Rebuild it whenever the Debian image
# changes: the upper is tied to the image id the boot stamps into it.
#
#   desktop-disk.sh [OUT]
#
# OUT defaults to $distro_out/debian-desktop.kwsparse.gz. Needs the built
# Debian image ($distro_out/debian.erofs, kernel/build.sh distro debian),
# the base bundle, mke2fs and Node. The install boots the image with the
# disk attached and network access (vm-run --net), so it downloads the
# packages from the image's pinned snapshot.
set -euo pipefail
export PATH="$PATH:/usr/sbin:/sbin" # mke2fs lives there on some distros

. "$(dirname "$0")/../../lib/env.sh"     # root, build, guest, dl, base_bundle, fetch_verified
. "$(dirname "$0")/../../lib/image.sh"   # distro_out
. "$(dirname "$0")/pins.sh"       # OPENCODE_*

out="${1:-$distro_out/debian-desktop.kwsparse.gz}"
img="$distro_out/debian-desktop.ext4"
seed="$distro_out/debian-desktop-seed"

[ -f "$base_bundle" ] || { echo "desktop-disk: no $base_bundle (kernel/build.sh base)" >&2; exit 1; }
[ -f "$distro_out/debian.erofs" ] || { echo "desktop-disk: no $distro_out/debian.erofs (kernel/build.sh distro debian)" >&2; exit 1; }

# What the guest reads from /data on its one install boot: the pinned
# OpenCode tarball and its desktop entry (the binary is extracted from the
# tarball; /usr/local/bin comes before the kw layer's shim on PATH).
rm -rf "$seed"
mkdir -p "$seed"
fetch_verified "$OPENCODE_URL" "$seed/opencode.tgz" "$OPENCODE_SHA256"
cat > "$seed/opencode.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=OpenCode
Comment=AI coding agent in the terminal
Exec=opencode
Icon=utilities-terminal
Terminal=true
Categories=Development;
Keywords=AI;agent;code;
EOF

# A fresh kwdata disk, the seed files in it (mke2fs -d writes them without a
# mount, as the user running the build).
rm -f "$img"
truncate -s 4G "$img" # sparse
mke2fs -q -F -t ext4 -b 4096 -L kwdata -m 0 -d "$seed" "$img"

# One boot with the disk: the packages go into the distro's upper on it, as
# they would from the launcher's install (apt fetches from the baked lists'
# snapshot; the .debs stay in the guest's memory, not on the disk).
node "$guest/tools/vm-run.ts" "$base_bundle" "$distro_out/debian.erofs" \
	--data "$img" --mem 2048 --net --timeout 3600 "
	set -e
	# The image's lists are the pinned snapshot's, but its sources name
	# deb.debian.org, where those versions are gone: a private sources file
	# for the snapshot, with its lists in /tmp so nothing of this lands in
	# the disk.
	sed -e 's#^URIs: http://deb.debian.org/debian-security\$#URIs: http://snapshot.debian.org/archive/debian-security/$DEBIAN_LISTS_SNAPSHOT#' \
		-e 's#^URIs: http://deb.debian.org/debian\$#URIs: http://snapshot.debian.org/archive/debian/$DEBIAN_LISTS_SNAPSHOT#' \
		/etc/apt/sources.list.d/debian.sources > /tmp/snapshot.sources
	mkdir -p /tmp/lists/partial /tmp/debs/partial
	o='-o Dir::Etc::sourcelist=/tmp/snapshot.sources -o Dir::Etc::sourceparts=/nonexistent -o Dir::State::Lists=/tmp/lists -o Acquire::Check-Valid-Until=false'
	apt-get \$o update
	apt-get \$o -o Dir::Cache::Archives=/tmp/debs install -y -q --no-install-recommends \
		firefox-esr libegl1 libegl-mesa0 libgles2
	mkdir -p /usr/local/bin
	tar -xzOf /data/opencode.tgz package/bin/opencode > /usr/local/bin/opencode
	chmod 755 /usr/local/bin/opencode
	install -D -m 644 /data/opencode.desktop /usr/share/applications/opencode.desktop
	# Zero what we no longer need, so kwsparse does not carry it.
	dd if=/dev/zero of=/data/opencode.tgz bs=1M conv=notrunc 2>/dev/null || true
	rm -f /data/opencode.tgz /data/opencode.desktop
	sync
"

rm -rf "$seed"
mkdir -p "$(dirname "$out")"
node "$root/kernel/tools/kwsparse.mjs" encode "$img" -o "$out"
ls -l "$out"
