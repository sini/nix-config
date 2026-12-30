# shellcheck shell=bash
# Merge the packs of Nix's tarball cache into one. See the package comment for why this is manual.
usage() {
  echo "usage: nix-tarball-cache-compact [--cache DIR]" >&2
  exit 64
}
cache=${XDG_CACHE_HOME:-$HOME/.cache}/nix/tarball-cache-v2
while [ $# -gt 0 ]; do
  case $1 in
  --cache) [ $# -ge 2 ] || usage; cache=$2; shift 2 ;;
  *) usage ;;
  esac
done
rollback=
die() {
  echo "$1${rollback:+; $rollback}" >&2
  exit 1
}

# Only Nix's own cache: a bare repository with packs and nothing else. In any other repository the
# merge would pass over loose objects, and the copy below would not be a full rollback.
[ -d "$cache" ] || die "no tarball cache at $cache"
[ "$(realpath -e -- "$cache")" = "$cache" ] || die "$cache is not a plain absolute path (a symlink, or relative)"
case $cache in */nix/tarball-cache-v2) ;; *) die "$cache is not a nix/tarball-cache-v2 directory" ;; esac
[ -O "$cache" ] || die "$cache belongs to another user"
pack=$cache/objects/pack
[ -d "$pack" ] && [ ! -L "$pack" ] || die "$cache has no pack directory"
[ "$(git config --file "$cache/config" core.bare)" = true ] || die "$cache is not a bare repository"
for f in packed-refs worktrees objects/info/alternates; do
  [ ! -e "$cache/$f" ] || die "$cache has $f; not Nix's cache"
done
refs=$(find "$cache/refs" ! -type d)
[ -z "$refs" ] || die "$cache has refs; not Nix's cache"
loose=$(find "$cache/objects" -mindepth 1 -maxdepth 1 ! -name pack ! -name info)
[ -z "$loose" ] || die "$cache has loose objects; not Nix's cache"

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null GIT_CONFIG_NOSYSTEM=1
g() { git -C "$cache" -c pack.threads=2 -c pack.window=0 "$@"; }
packs() { find "$pack" -name '*.idx' | wc -l; }
# Writes the sorted object ids of repository $1 to $2. git reports an index it cannot read on stderr
# and still exits 0, so any message is a failure too.
objects() {
  git -C "$1" cat-file --batch-all-objects --unordered --batch-check='%(objectname)' >"$2.raw" 2>"$2.err" ||
    die "could not list the objects of $1: $(head -n 3 "$2.err")"
  [ ! -s "$2.err" ] || die "could not list every object of $1: $(head -n 3 "$2.err")"
  sort -u -o "$2" "$2.raw" || die "could not sort the objects of $1"
  rm -f -- "$2.raw"
  [ -s "$2" ] || die "no objects listed in $1"
}

# Every process of this user that has a Nix (or Lix) fetcher library loaded, whatever its version:
# only such a process can hold an older list of the packs. A static binary has no library to find and
# a protected process (sshd) hides its map, so those two are judged by name.
evaluators() {
  local p name
  [ -r "/proc/$$/maps" ] || die "cannot read /proc, so cannot look for Nix processes"
  for p in /proc/[0-9]*; do
    [ "$(stat -c %u "$p" 2>/dev/null)" = "$UID" ] || continue
    name=$(cat "$p/comm" 2>/dev/null) || continue
    case $name in
    nix-tarball-cac) continue ;; # this command, cut to the 15 characters the kernel keeps
    nix | nix-* | .nix-* | nixd | lix | lix-*) ;;
    *) grep -qs fetchers "$p/maps" || continue ;;
    esac
    echo "${p#/proc/} $name"
  done
}
refuse_if_busy() {
  local busy
  busy=$(evaluators)
  [ -n "$busy" ] || return 0
  echo "$1; Nix processes are running:" >&2
  echo "$busy" >&2
  exit 75
}

exec 9>"$cache.compact.lock"
flock -n 9 || { echo "another compaction is running" >&2; exit 75; }
refuse_if_busy "nothing changed"

n=$(packs)
[ "$n" -gt 1 ] || { echo "already one pack"; exit 0; }
# The merged pack is at most as large as the packs it replaces; they stay on disk in the copy.
size=$(find "$pack" -type f -printf '%s\n' | awk '{ s += $1 } END { printf "%.0f", s }')
need=$((size * 11 / 10 + 1073741824))
free=$(df --output=avail -B1 -- "$pack" | tail -n 1)
[ "$free" -ge "$need" ] || die "needs $((need / 1048576)) MiB free, has $((free / 1048576)) MiB"

# An interrupted run leaves these, and its index can name packs it had already deleted. The index only
# points at the packs, and is written afresh below.
rm -f -- "$pack/multi-pack-index" "$pack/multi-pack-index.lock"
find "$pack" -maxdepth 1 -name 'tmp_*' -delete

# The reverse, a pack without its index, is what an interrupted delete leaves: nothing reads it.
find "$pack" -name '*.idx' | while IFS= read -r i; do
  [ -f "${i%.idx}.pack" ] || die "$i has no pack"
done
lists=$(mktemp -d)
trap 'rm -rf -- "$lists"' EXIT
backup=$cache.before-$(date +%Y%m%dT%H%M%S)
cp -al -- "$cache" "$backup.partial"
mv -T -- "$backup.partial" "$backup"
rollback="the cache as it was is in $backup"
objects "$backup" "$lists/before"

g multi-pack-index --no-progress write
g multi-pack-index --no-progress repack --batch-size=0
g multi-pack-index --no-progress verify
# The merged pack holds every object of the old ones, so a process that opens the cache from here on
# never needs them. Only one that is already running can.
refuse_if_busy "merged, but the old packs were kept: run this again when they have ended"
g multi-pack-index --no-progress expire

objects "$cache" "$lists/after"
objects "$backup" "$lists/backup"
cmp -s "$lists/before" "$lists/backup" || die "the copy no longer lists the same objects"
comm -23 "$lists/before" "$lists/after" >"$lists/missing"
[ ! -s "$lists/missing" ] || die "$(wc -l <"$lists/missing") objects are missing"
echo "packs: $n -> $(packs); objects: $(wc -l <"$lists/before") before, $(wc -l <"$lists/after") after, none missing"
echo "$rollback"
