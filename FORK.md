# TeamFlaxia/unkernel — Flaxia fork

This is TeamFlaxia's fork of [pithings/unkernel](https://github.com/pithings/unkernel).

**Update target is this fork, not upstream.** Everything we ship comes from
`TeamFlaxia/unkernel`, consumed as a git tag (see below).

## Fork sync

- `origin` → `https://github.com/TeamFlaxia/unkernel`
- `upstream` → `https://github.com/pithings/unkernel` (fetch-only; we never push to it)
- **Automated, daily.** `.github/workflows/upstream-sync.yml` (03:00 JST and
  on demand) merges `upstream/main` into `sync/upstream`, opens a pull
  request and turns on auto-merge, so it lands once `ci.yml` is green. A
  conflict opens (or comments on) the `[upstream-sync] merge conflict` issue
  instead.
- **Merge sync pull requests with a merge commit.** Squashing or rebasing
  drops the common ancestor with upstream, and the next sync conflicts on
  everything.
- Repo settings this needs: Actions may create pull requests, auto-merge is
  enabled, and `main`'s ruleset requires the `ci.yml` checks without a
  review requirement.
- The Actions token cannot push workflow changes, so the sync keeps this
  fork's `.github/workflows/` (the merge commit still records upstream as a
  parent). Take upstream's workflow changes in a separate PR when wanted;
  a `SYNC_TOKEN` secret (contents, pull requests, issues and workflows
  write) lets the workflow push them too.
- Manual fallback (conflicts, or a hotfix):

```sh
git fetch upstream
git merge upstream/main        # resolve any Flaxia-specific changes
git push origin main
```

## Release + tag

`.github/workflows/release.yml` runs on every push to `main` (and on
demand): it builds everything, commits the built `dist/` on top of the
pushed commit, tags it `v<package.json version>-<YYMMDD>-<commit>` and
publishes the GitHub release. Nothing is published to npm.

- The `dist` commit is pushed to `main` when the ruleset allows Actions to
  bypass it; otherwise the run warns and only the tag carries the `dist`.
- `package.json` keeps upstream's version in the tree: the tag, not
  `package.json`, carries the release version (a stamped version committed
  to `main` would conflict on every upstream sync).

## dist + tag

- `dist/` **is committed** (SDK `web.mjs`/`node.mjs`, `unkernel.wasm`,
  `virgl.*`, `kwvk-naga.wasm`). No `prepare` build for consumers.
- Consumers install `"unkernel": "github:TeamFlaxia/unkernel#vX.Y.Z"`; the
  consuming repository updates the pin to the newest tag.
- The `dist` build itself needs Node >=24, Zig 0.16, clang >=21, ninja, bc,
  pnpm and a full `kernel/build.sh` + `guest/build.sh`; it runs in our CI /
  locally, not in the consumer.

## Desktop data disk

`guest/distro/debian/desktop-disk.sh` builds a kwdata data disk with Firefox,
its GL stack and OpenCode installed in the Debian overlay upper, encoded as
kwsparse (`vendor/build/distro/debian-desktop.kwsparse.gz`, about 334 MiB
written). Import it in the page (Settings, data disk, import) or use it as the
data disk template (the SDK's `DataDiskSpec.template`), so the base
`debian.erofs` stays as it is. It needs the Debian image and the base bundle,
and must be rebuilt when the image changes: the upper is tied to the image id
the boot stamps into it.

## NextraOS

Debian 13 aarch64 base; see `guest/distro/nextra`. Image `nextra.erofs`.
