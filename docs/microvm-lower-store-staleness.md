# Scope: stale lower-store views in persistent-store guests

Status: mechanism measured 2026-11-20 (OverlayFS); fix pending the owner.
Extends docs/microvm-persistent-store.md §4 ("A path that appears in the lower
layer can stay hidden").

## Problem

A persistent-store guest (uplink-dev) mounts its store as an overlay. The lower
layer is the host's `/nix/store` over virtiofs (`/nix/.ro-store`, `cache=auto`,
`--inode-file-handles=prefer`). Above it is the guest's writable layer. When the
host adds a path while the guest is looking at it, the guest can keep a stale
view:

- **Missing path** (§4, measured 2026-11-10). The guest looked the path up
  before the host had it, so `/nix/store/<path>` answers ENOENT after the host
  adds it.
- **Empty path** (new, measured 2026-11-20). The guest registered `2dd1rz…-ci`
  in the same second the host wrote it (host ctime = guest registrationTime
  1795156981). The guest listed the directory as empty, and
  `nix-store --verify-path` reported "was modified!".
  - The host's copy was complete, and the guest's upper layer held nothing for
    it.
  - Nix restores a substituted or built path directly into its final directory,
    so the directory exists empty while its contents are written. The guest
    cached that moment.
  - `echo 2 > /proc/sys/vm/drop_caches` in the guest cleared it; the path then
    verified.

Either way a guest tool breaks until something drops the guest's caches. §2.6's
reconcile does, but only on a run that reaches step 5 with missing rows, so
today nothing bounds how long a stale view lasts.

## What we don't know yet

With `cache=auto`, FUSE re-checks a cached entry after its 1 s timeout, so
virtiofs alone should have healed this within a second. Something holds it
longer. There are two candidates:

1. **Modification time.** FUSE keeps a cached directory listing while the
   directory's mtime is unchanged. Nix canonicalises every store path's mtime to
   1 (`Dec 31 1969`), so a directory first seen empty, and later seen full, can
   look unchanged.
2. **OverlayFS.** Overlay caches its own dentries and merged-directory listings
   above virtiofs, and it doesn't watch the lower layer for changes. The kernel
   documentation says changing a mounted lower is undefined.

The fix depends on which it is, so the first step is a test.

## Step 1: find the mechanism (read-only for Nix's database)

A throwaway directory in the host's store, never registered with Nix, so nothing
references it:

1. On the host, create an empty
   `/nix/store/00000000000000000000000000000000-stale-probe`.
2. In the guest, `ls` it, through both the overlay (`/nix/store/…`) and the raw
   lower (`/nix/.ro-store/…`).
3. On the host, add a file to it. Run two variants: one leaving its mtime as is,
   one resetting the directory's mtime to 1, the way Nix does.
4. In the guest, after 2 s and again after 30 s, `ls` both views.
5. Remove the probe on the host.

Reading the results:

- Both views heal within 2 s in the plain variant, and only the mtime-1 variant
  stays stale: candidate 1, FUSE's listing cache.
- `/nix/.ro-store` heals but `/nix/store` doesn't: candidate 2, OverlayFS.

The test writes one unregistered directory into the host's store and removes it.
Nix's database and every real path are untouched. It needs the owner's OK, since
it writes to `/nix/store` outside Nix.

## Step 1 result (measured on uplink-dev, 2026-11-20)

Probes were written to uplink's `/nix/store` from a private mount namespace
(`unshare -m`, bind-remounted rw there only), never registered, then removed.

| Probe                                                                      | `/nix/.ro-store` (virtiofs) | `/nix/store` (overlay)          |
| -------------------------------------------------------------------------- | --------------------------- | ------------------------------- |
| Directory listed while empty, then filled (mtimes reset to 1, as Nix does) | shows `bin` at 2 s          | shows `bin` at 2 s              |
| `bin/ci` opened while the directory was empty, then filled                 | `bin/ci` readable at 2 s    | `bin/ci` ENOENT at 2 s and 60 s |
| Path name looked up before it existed, then created                        | present at 2 s              | ENOENT at 2 s and 30 s          |

After `echo 2 > /proc/sys/vm/drop_caches`, every overlay view was correct.

So it is **candidate 2, OverlayFS's own negative dentries**. virtiofs
(`cache=auto`) revalidates within its 1 s timeout, and the canonical mtime
doesn't matter. The overlay never revalidates a negative lookup against a
changed lower layer. The `2dd1rz…-ci` failure was the second row: a guest tool
opened `bin/ci` while the host was still restoring the path.

## Candidate fixes, by mechanism

| Mechanism                  | Fix                                                                                                                                                                                                           | Cost                                                                                                               |
| -------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------ |
| FUSE listing cache (mtime) | virtiofsd `--cache=metadata` (or `never`) on the ro-store share: no directory-listing or data cache, entries still time out                                                                                   | more FUSE round trips per lookup; measure a `nix build` and a GC before and after                                  |
| OverlayFS                  | invalidate when the guest gains a lower path: drop caches after any registration from the lower (a `post-build-hook` misses substitutions, so a hook on the guest's store), or run it every 15 min regardless | `drop_caches` empties the guest's whole page cache, a one-off cost per run that grows with the guest's working set |
| Either, as a floor         | §2.6's reconcile drops caches on every run, not only on runs with missing rows                                                                                                                                | at most 15 min of staleness, same `drop_caches` cost every 15 min                                                  |

**Recommendation (after step 1: OverlayFS).**

- `--cache=metadata` would not help; the stale entry is the overlay's.
- Targeted invalidation: a systemd path unit on the guest's Nix database
  (`/nix/var/nix/db/db.sqlite`) runs `echo 2 > /proc/sys/vm/drop_caches`
  whenever the guest registers paths, rate-limited (at most once per 30 s, plus
  one run after the last change). Level 2 drops dentries and inodes only, not
  the page cache. A registration is when a lower path becomes the guest's, so
  the cache goes right after the moment it can be stale.
- Keep the 15-minute floor as a backstop for host-side additions the guest
  looked up without registering.

**Gap in the per-registration drop (2026-12-30).** The unit drops 5 s after it
starts and then holds for 25 s, so a path registered during the hold stays
hidden for up to about 35 s. xmsg CI hit it: the drop ran at 01:55:07, an input
was registered at 01:55:23, and a build that needed it failed at 01:55:28 with
"getting attributes of path … No such file or directory". The guest's
`pre-build-hook` closes this for local builds: Nix runs it immediately before it
looks up the inputs. Reads outside a local build (an evaluation, a copy to a
remote builder) still rely on the unit.

Original recommendation, before measuring:

- Ship the floor now. It's a one-line change to the reconcile, and it puts an
  upper bound on staleness whichever mechanism this turns out to be.
- Then run step 1 and fix the actual mechanism. If it's FUSE, `--cache=metadata`
  heals within a second, with no guest-side machinery. If it's OverlayFS, a
  targeted invalidation is needed, because the kernel offers no way to
  revalidate a lower layer.

## Not in scope

- Changing Nix's restore order upstream (temp directory plus rename).
- Moving guests off local-overlay.
