# Kernel config

## Rules

- `arch/wasm/configs/kw_defconfig` is a hand-written list of explicit
  choices, and the last patch of the UP series. Never replace it with
  `savedefconfig` output. `kw_smp.config` adds the SMP options (smp.md).
- build.sh reruns `make kw_defconfig` (plus `kw_smp.config` for SMP)
  whenever a fragment is newer than `$KOUT/.config`, which overwrites any
  menuconfig change, and then checks that every option the fragments set is
  in `.config` as written, failing with the list otherwise. Kconfig drops
  options whose dependencies are not met without saying so, so check
  `$KOUT/.config` after a change.
- kwtest's `config:` check covers the options below.

## What is on, and why

- systemd: CGROUPS, NAMESPACES (UTS, IPC, PID, NET), KCMP, FANOTIFY,
  AUTOFS_FS, EXT4_FS_SECURITY (about 180 KiB).
- Cheap options tools probe for: CGROUP_PIDS, USER_NS (`unshare -r`,
  bubblewrap), CHECKPOINT_RESTORE (`/proc/PID/task/TID/children`), PSI
  (`/proc/pressure`), TASKSTATS with I/O accounting (`/proc/PID/io`),
  USERFAULTFD, IP_MULTICAST, the socket DIAGs (`ss` for unix, packet,
  netlink), BLK_DEV_LOOP with MIN_COUNT=0 (loops on demand through
  `/dev/loop-control`), TUN, MAGIC_SYSRQ with its passive handler
  (devices.md, kwinput). Together about 200 KB lowered (70 KB gzip) and
  25 KiB of RAM (2026-11-14).
- FUSE_FS for sshfs, rclone and AppImage (+129 KB raw, +48 KB gzip, 20 KiB
  RAM, 2026-11-14).
- VPNs and containers: policy routing (IP_ADVANCED_ROUTER with
  IP_MULTIPLE_TABLES: `ip rule`; tailscaled uses its table 52 and falls back
  to the main table without), VETH and DUMMY (built in, with DUMMY_NUMDUMMIES=0 so
  no `dummy0` link exists at boot: `ip link add NAME type dummy` makes one,
  as the SDK does for `tailscale0`); together +64 KB raw, +24 KB gzip, 20 KiB RAM, no new
  imports (2026-11-17). tailscaled runs on `/dev/net/tun` with
  `tailscale up --netfilter-mode=off` over relayed (DERP)
  connections; direct connections over UDP are untested.
- Docker's IPv4 bridge uses BRIDGE and the IPv4 nf_tables configuration
  with the xtables compatibility layer for Debian's `iptables-nft`
  filter, conntrack and NAT rules (kernel/guest.md). Defaults Docker does
  not use are off: NETFILTER_INGRESS and NETFILTER_EGRESS (hooks for nft's
  netdev family), NF_CT_PROTO_SCTP and BRIDGE_IGMP_SNOOPING.
  NETFILTER_ADVANCED stays on: without it the matches and targets that
  default to m when it is off would be built in.
  NF_CONNTRACK_HASHSIZE=1024 (a patch of ours; 0 sizes from RAM) fixes
  the conntrack and NAT hash tables, which built-in conntrack allocates
  at boot also without rules, at 8 KiB each instead of 1/16384 of RAM
  (512 KiB each above 1 GiB, as on the page's 2 GiB default);
  nf_conntrack_max is 8192. Together they add 472,284 bytes to
  `vmlinux32.wasm` (164,524 bytes with `gzip -n -9`), no imports, one
  Wasm page to the minimum of `env.memory` (170 to 171), and 120-180 KiB
  of RAM after boot at 512 MiB to 2 GiB (2026-11-28, LLVM 22.1.8 and
  Binaryen 133).
- OVERLAY_FS without optional features (data-disk.md; +116 KiB, 43 KiB
  gzip), the devices (devices.md), 9p (devices.md).
- kwvirtio with DRM, DRM_VIRTIO_GPU and DRM_VIRTIO_GPU_KMS (devices.md),
  without fbdev emulation, the panic screen or any other virtio transport
  or driver: +660 KB lowered (7,876,477 to 8,536,718 bytes), +217 KB gzip
  (2,574,915 to 2,791,683), +689 KB wasm64 (2026-11-21). Most of it is
  the DRM core and the KMS helpers (drm_edid alone about 100 KB of
  objects). What DRM brings for hardware displays is off, each through an
  option a generic patch adds (81 KB lowered, 30 KB gzip together): I2C
  (DRM_DDC), the HDMI infoframe library (DRM_HDMI_INFOFRAMES),
  DRM_PANEL_BRIDGE and NET_DEVMEM. What is left needs changes in DRM core
  (SYNC_FILE, 3.7 KB) or is always built (drm_bridge.o); the kernel links
  without garbage collection, so unused helpers of a compiled object
  stay. No new imports but the transport's nine.
- EROFS_FS for a distro's read-only root image on kwblk: zstd, xattrs
  with POSIX ACLs and `security.*`, file-backed mounts; MISC_FILESYSTEMS
  is on for it, nothing else in that menu. +189 KB raw, +70 KB gzip (zstd
  alone +102 KB, +35 KB), no RAM, no new imports (2026-11-19). lz4, which
  EROFS_FS_ZIP always brings, does not work: erofs maps scattered pages
  with `vm_map_ram`/`vmap`, which VMALLOC_FLAT cannot, so lz4 files read
  as ENOMEM and an lz4 image with big pclusters (`mkfs.erofs -C`) does
  not mount. microLZMA (EROFS_FS_ZIP_LZMA, which brings XZ_DEC) is on:
  `mkfs.erofs -zlzma` images mount and read, with 4 KiB and 64 KiB
  clusters.
- SQUASHFS for AppImage, snap and live images: xattrs and every
  compressor the kernel has (zlib, lz4, lzo, xz, zstd; xz and zstd reuse
  the decompressors erofs brings). Images from `mksquashfs -comp` with
  each mount and read. With erofs's microLZMA: +61,468 bytes lowered
  (9,929,148 to 9,990,616), +23,440 gzip -n -9 (3,294,505 to 3,317,945),
  no new imports, the same RAM available at boot at 2 GiB (2026-11-29,
  LLVM 22.1.8 and Binaryen 133). BTRFS_FS would add 1.73 MB lowered (621
  KB gzip; btrfs about 1 MB of code, the zstd compressor it selects 410
  KB) and 28 ms of boot (the raid6 benchmark 24 ms, the xor speed check
  4.5 ms); it is off.
- Images of other systems' disks: MSDOS_FS and VFAT_FS (UTF-8 names by
  default), EXFAT_FS, ISO9660_FS with JOLIET and ZISOFS, the NLS tables
  CODEPAGE_437 and ISO8859_1 (FAT's defaults) and UTF8, which is
  NLS_DEFAULT (Joliet's names). An MBR image with FAT32 and ext4
  partitions, a GPT image with an EFI system partition, exFAT written in
  the guest (fsck clean on the host) and a Rock Ridge, Joliet and zisofs
  ISO mount and read. +199,988 bytes lowered (9,990,616 to 10,190,604),
  +77,671 gzip -n -9 (3,317,945 to 3,395,616), no new imports, 36 KiB
  less RAM available at boot at 2 GiB (2026-11-29). Measured on the same
  base and off: UDF_FS +94 KB lowered (+37 KB gzip), HFSPLUS_FS +118 KB
  (+47 KB), NTFS3_FS +229 KB (+96 KB; ntfs-3g runs on FUSE).
- FS_VERITY (CRYPTO_HASH_INFO and the SHA-512 library follow; the SHA-256
  one was already in): files with fs-verity on ext4, the only file system
  here that has it (not erofs, tmpfs or 9p; overlayfs's `verity=`, which
  composefs uses, checks a data layer's files with it: untested). Without
  it such a file does not open (EOPNOTSUPP), as in composefs object stores
  (bootc) and on Android. On an ext4 image made with `mkfs.ext4 -b 4096
  -O verity` (the Merkle tree block may not exceed the fs block),
  FS_IOC_ENABLE_VERITY, FS_IOC_MEASURE_VERITY (the digest matches one
  computed on the host), reading the file back and EPERM for opening it
  to write work, on 1 and 2 CPUs. The data disk's template is made
  without the `verity` feature (`tune2fs -O verity` adds it). The UP `vmlinux32.wasm` grows 32,700
  bytes, +13,798 gzip -n -9; the SMP one 32,880 bytes, +12,613 gzip; the
  minimum of `env.memory` and the imports are unchanged, the boot
  `Memory:` line at 2 GiB 4 KiB less on UP and the same on SMP
  (2026-12-08, LLVM 22.1.8 and Binaryen 133).
- kwcam (devices.md): MEDIA_SUPPORT, MEDIA_SUPPORT_FILTER with every
  media category off and MEDIA_SUBDRV_AUTOSELECT off, VIDEO_KWCAM (which
  selects VIDEO_DEV and VIDEOBUF2_DMA_CONTIG): the V4L2 core, videobuf2 and
  the driver, no media controller, I2C or other media driver. +241,030
  bytes lowered (8,771,999 to 9,013,029), +83,017 gzip -n -9 (2,903,918 to
  2,986,935), +259,726 wasm64, one Wasm page to the minimum of
  `env.memory` (171 to 172), 64 KiB less RAM available at boot at 512 MiB
  and 2 GiB, three new imports (`wasm_driver_camera_*`) (2026-11-29, LLVM
  22.1.8 and Binaryen 133). With the categories on (CAMERA, PLATFORM) the
  media controller comes along, and the filter's ancillary autoselection
  brings I2C and I2C_MUX (+43 KB lowered). Its H.264 and controls need
  no option (the V4L2 control core is VIDEO_DEV's): +2,364 bytes lowered
  (9,015,334 to 9,017,698), +1,059 gzip -n -9, no new import
  (2026-11-29).
- kwbt (devices.md): BT with its defaults BT_BREDR, BT_LE and
  BT_LE_L2CAP_ECRED, and BT_KWBT; BT selects CRYPTO with ECDH (KPP, ECC)
  and the AES library for SMP, which turn the crypto API on (it was off).
  +588,695 bytes lowered (9,058,407 to 9,647,102), +193,396 gzip -n -9
  (3,003,492 to 3,196,888), 40 KiB less RAM available at boot at 512 MiB,
  eight new imports (`wasm_driver_bt_*`) (2026-11-29, clang 22.1.8).
  BT_BREDR off would save 14,008 bytes lowered (3,678 gzip). RFCOMM, BNEP,
  HIDP, UHID, RFKILL and the AF_ALG user APIs are off (devices.md, kwbt).
- kwusb (devices.md): USB_SUPPORT, USB (usbcore with usbfs, the hub
  driver; it selects NLS for string descriptors and GENERIC_ALLOCATOR),
  USB_KWUSB_HCD, USB_SERIAL with FTDI_SIO, CP210X, CH341 and PL2303; the
  menus USB_NET_DRIVERS and SND_USB off. +281,826 bytes lowered (9,058,407
  to 9,340,233), +95,733 gzip -n -9 (3,003,492 to 3,099,225), +307,521
  wasm64, two Wasm pages to the minimum of `env.memory` (172 to 174), 92
  KiB less RAM available at boot at 2 GiB, seven new imports
  (`wasm_driver_usb_*`) (2026-11-29, LLVM 22.1.8 and Binaryen 133). Of the
  objects, usbcore is about 257 KB, the four serial drivers with
  usbserial 126 KB, kwusb 15 KB.
- kwsnd's PCM timer: SND_PCM_TIMER (SND_TIMER follows), which alsa-lib's
  dmix waits on, so that several programs share the card without a sound
  server: two `aplay` through a dmix of hw:0,0 play at once and the host
  gets them mixed, where a second open of hw:0,0 is EBUSY (on 1 and 2
  CPUs). The guest's ALSA configuration has to name dmix: alsa-lib has no
  card file for kwsnd, so its default is a plug over hw:0,0, and dmix's
  `ipc_gid` must be a group that exists. kwtest's `sound timer:` check
  (`/dev/snd/timer`). The UP `vmlinux32.wasm` grows 22,022 bytes, +8,916
  gzip -n -9; the SMP one 22,476 bytes, +7,567 gzip; the minimum of
  `env.memory`, the imports and the boot `Memory:` line at 2 GiB are
  unchanged (2026-12-08, LLVM 22.1.8 and Binaryen 133).
- COREDUMP (ELF_CORE follows): the notes come from the ptrace regsets
  (`CORE_DUMP_USE_REGSET`, as arm64), so `gdb prog core` works; +23.5 KB
  lowered (8,553,809 to 8,577,327 bytes), +9.1 KB gzip, +25 KB wasm64,
  4 KiB of RAM, no new imports (2026-11-23).
- A Kubernetes node, in `kw_smp.config` only (k3s does not start without
  the cpuset controller, which needs SMP), so the UP kernel stays as it
  is: the cgroup v2 memory, CPU and cpuset controllers with CPU limits
  (MEMCG, CGROUP_SCHED, CFS_BANDWIDTH, CPUSETS); BPF_CGDEV_ONLY, a bpf(2)
  for runc's device filter and nothing else (a generic patch: cgroup
  device programs on the interpreter, with a verifier of their own, no
  maps or helpers; BPF_SYSCALL with CGROUP_BPF instead costs 938 KB more,
  332 KB gzip, mostly the verifier and BTF); KEYS (the kubelet sets
  `kernel.keys` sysctls); BRIDGE_NETFILTER, IP_NF_IPTABLES with
  IP_NF_TARGET_REJECT, the MARK, comment and statistic xtables
  (kube-proxy: without statistic, a service with two endpoints fails
  every rule it loads), NFT_CT and NFT_MASQ, NF_CONNTRACK_PROCFS; VXLAN
  (flannel's default backend across machines). The SMP `vmlinux32.wasm`
  grows 358,629 bytes (9,789,485 to 10,148,114), +127,612 gzip -n -9, one
  Wasm page to the minimum of `env.memory` (183 to 184), no new imports.
  The bundle's SMP patch grows from 1.58 to 2.14 MB (0.87 to 0.93 MB
  gzip; the bundle 4.90 to 4.97 MB gzip). MEMCG puts `memcg_data` in
  every `struct page` (FLATMEM: the whole memmap at 2 GiB, 56 to 64
  bytes, with no padding to reuse), 4.2 MiB less RAM at 2 GiB; SPARSEMEM
  would not help with one memory range. Boot to a first command on 2
  CPUs as on main (505 against 510 ms, median of 7, Alpine; the machine
  was busy). Checked on 2 CPUs: the controllers
  `cpuset cpu memory pids`, a runc container on cgroup v2 (`/dev/null`
  works, a block device node it makes is EPERM), the device program's
  load, attach, query, deny and detach, the conntrack table, a VXLAN link
  (2026-11-30, LLVM 22.1.8 and Binaryen 133). Runtime cost (memcg
  charging) is not measured.
- A host firewall, in `kw_smp.config` only, beside the Kubernetes node's
  iptables options (ufw's rules use REJECT too, which the UP kernel does
  not have): NFT_LIMIT and NETFILTER_XT_TARGET_LOG (NF_LOG_SYSLOG
  follows), what ufw's stock rules ask for beyond those. iptables-nft
  1.8.11 turns `-m limit` into nft's limit, so without NFT_LIMIT
  `before.rules` does not load (NETFILTER_XT_MATCH_LIMIT is not needed:
  without it iptables warns and the rule loads); without the LOG target
  `user.rules` does not. The SMP `vmlinux32.wasm` grows 19,349 bytes
  (10,292,337 to 10,311,686), +5,932 gzip -n -9, the minimum of
  `env.memory` stays 184 pages, no new imports, the same `Memory:` line
  at boot; the bundle's SMP patch grows 17,666 bytes (+7,494 gzip).
  Checked on 2 CPUs with Debian 13's ufw 0.36.2 and its rule files as
  shipped: `ufw --force enable` exits 0, a connection from a veth peer is
  dropped and logged (`[UFW BLOCK]`), and passes after `ufw allow`. The
  guest needs one setting for that, because the kernel has no IPv6:
  `update-alternatives --set ip6tables /usr/sbin/ip6tables-legacy`
  (`ip6tables-nft -L` succeeds without IPv6, so ufw goes on to load ip6
  rules and fails; the legacy one fails, and ufw skips IPv6). `ufw limit`
  rules are skipped: they need NETFILTER_XT_MATCH_RECENT (+4,167 gzip),
  which is off (2026-12-03, LLVM 22.1.8 and Binaryen 133).
- percpu-km's SMP chunks (smp.md), in the SMP kernel only, so the UP
  kernel stays as it is: MEMORY_ISOLATION, which the km-on-SMP patch
  selects for `NEED_PER_CPU_KM` with SMP, VMALLOC_FLAT and COMPACTION,
  CONTIG_ALLOC, which follows (`alloc_contig_pages()`), and
  `PAGE_BLOCK_MAX_ORDER=6` in `kw_smp.config`: pageblocks of 256 KiB
  instead of 4 MiB. `kw_smp.config` also lists `CONTIG_ALLOC=y`: without
  it the new code builds to empty stubs, so the build stops there if the
  select ever stops turning it on. Range isolation refuses a range when
  an unmovable page lies anywhere in its pageblocks
  (mm/page_isolation.c), and an unmovable allocation that falls back to
  a movable pageblock claims the whole block only when half of it is free
  or alike (mm/page_alloc.c). So with the page cache filling RAM and
  4 MiB blocks, slab and page-table pages land in every block and no
  chunk can be isolated; 256 KiB blocks keep them grouped. With the
  km-on-SMP code they serve, the SMP `vmlinux32.wasm` grows 12,443 bytes
  (10,374,807 to 10,387,250; the pageblock line alone 1,342), the UP one
  not at all, and the bundle 20,566 bytes (13,220,608 to 13,241,174),
  +9,011 gzip -9 (5,007,360 to 5,016,371). MemTotal after boot is 8 kB
  lower at 2 GiB (2026-12-07, against main 7b3d700: Linux 7.3.8, LLVM
  22.1.8). A chunk taken this way costs a scan for a range, which holds
  the zone lock with interrupts off, a drain of every CPU's page lists
  and the migration of the range's pages, outside `pcpu_alloc_mutex`. In
  a debug build of this code (2026-12-04, smp.md's load at 4 to 16 CPUs,
  5 runs) the spare chunk was ready 0.8 to 1.8 ms on average after an
  allocation took the last free one, and 54 ms at most; a scan that found
  no range in the whole zone took under 1 ms. The spare chunk is held
  from boot: 256 KiB, 512 KiB and 1 MiB at 4, 8 and 16 CPUs. With 4 MiB
  blocks and the same code (2026-12-07, smp.md's load, 3 runs each), the
  runs with files stopped at 205 to 278 pods at 4, 8 and 16 CPUs, and the
  raw disk made 1500 at 4 and 8 CPUs and 1078 and 1179 at 16 (the third
  run lost fork). Both sizes ended with as much memory in Unmovable
  blocks: 1.8 to 1.9 GiB on the raw disk, whose page cache is itself
  unmovable, and with files 0.07 to 0.23 MiB per pod made (256 KiB)
  against 0.09 to 0.23 MiB (4 MiB). Other large allocations are not
  measured (THP is off).
- Landlock with the LSM framework (SECURITY, SECURITY_LANDLOCK; the
  `.config` gains SECURITY_PATH, SECURITY_NETWORK and INTEGRITY with them,
  and LSM keeps its default list, of which only landlock is built): sandbox
  runtimes that confine their own workloads need it, such as OpenShell's
  `openshell-sandbox`, which requires ABI 3 or later; with it, that
  runtime's `capability-probe` qualifies in the guest (Landlock, seccomp
  user notification with ADDFD, task memory, socket confinement). kwtest's
  `landlock:` check. The UP `vmlinux32.wasm` grows 81,557 bytes, +25,316
  gzip -n -9, one Wasm page to the minimum of `env.memory` (174 to 175),
  36 KiB less in the boot `Memory:` line at 2 GiB; the SMP one 80,933
  bytes, +26,988 gzip, its minimum unchanged (184); no new imports
  (2026-12-08, LLVM 22.1.8 and Binaryen 133).
  Runtime cost (the LSM hooks Landlock registers run without a ruleset
  too) is not measured.
- `FRAME_WARN=3072`: clang's wasm backend gives each variadic call its own
  16-byte stack slot (`snmp_seq_show` 2304 bytes, all others under 1024).
  The kernel builds without warnings; keep it that way.

## What is off

- IPV6, modules, swap, kallsyms and BPF_SYSCALL are off (the SMP kernel
  has BPF_CGDEV_ONLY, above); KEYS is off in the UP kernel. SECCOMP and SECCOMP_FILTER are on (filters run on the BPF
  interpreter; syscalls a filter always allows skip it).
- IKCONFIG/IKCONFIG_PROC: clang crashes on `kernel/configs.o`.

Measured 2026-11-14, one per build (base `vmlinux32.wasm` 6.83 MB raw,
2.21 MB gzip -9; RAM from the boot "Memory:" line); remeasure if the tree
has moved a lot:

| Option(s) | raw | gzip | RAM | enables / checked |
| --- | ---: | ---: | ---: | --- |
| KEYS | +64 KB | +24 KB | 4 KiB | keyctl (systemd's other ENOSYS), cryptsetup |
| SWAP + ZRAM (lzo-rle) | +96 KB | +36 KB | 4 KiB | swap for 256 MiB phones; 64 MiB zram swapon worked |
| TLS + CRYPTO_CHACHA20POLY1305 | +181 KB | +66 KB | 40 KiB | kTLS works, but curl, Node, Go, rustls, BoringSSL and busybox wget never use it |
| IO_URING | +192 KB | +71 KB | 16 KiB | liburing, PostgreSQL |
| IPV6 | +467 KB | +170 KB | 52 KiB | `::1` ping worked; out of scope for now |
| BPF_SYSCALL + CGROUP_BPF | +903 KB | +313 KB | 112 KiB | `docker run` (runc/crun device cgroup) worked with it |

## Measuring an option

Copy a built `$KOUT`, append the option to its `.config`, run `make
olddefconfig` and `vmlinux` with build.sh's make variables, lower it, and
compare sizes. Also diff the module's imports against the base build: a
new unresolved import (one the arch lacks) traps when it is called.
