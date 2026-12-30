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
pack=$cache/objects/pack
[ -d "$pack" ] || { echo "no tarball cache at $cache" >&2; exit 1; }

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null GIT_CONFIG_NOSYSTEM=1
g() { git -C "$cache" -c pack.threads=2 -c pack.window=0 "$@"; }
packs() { find "$pack" -name '*.pack' | wc -l; }
objects() { git -C "$1" cat-file --batch-all-objects --unordered --batch-check='%(objectname)' | sort -u; }

# Every process of this user that has a Nix (or Lix) fetcher library loaded, whatever its version:
# only such a process can hold an older list of the packs. A static binary has no library to find and
# a protected process (sshd) hides its map, so those two are judged by name.
evaluators() {
  local p name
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
# An interrupted run leaves these, and its index can name packs it had already deleted. The index only
# points at the packs, and is written afresh below.
rm -f -- "$pack/multi-pack-index" "$pack/multi-pack-index.lock"
find "$pack" -maxdepth 1 -name 'tmp_*' -delete

backup=$cache.before-$(date +%Y%m%dT%H%M%S)
cp -al -- "$cache" "$backup.partial"
mv -T -- "$backup.partial" "$backup"

g multi-pack-index --no-progress write
g multi-pack-index --no-progress repack --batch-size=0
g multi-pack-index --no-progress verify
# The merged pack holds every object of the old ones, so a process that opens the cache from here on
# never needs them. Only one that is already running can.
refuse_if_busy "merged, but the old packs were kept: run this again when they have ended"
g multi-pack-index --no-progress expire

missing=$(comm -23 <(objects "$backup") <(objects "$cache") | wc -l)
if [ "$missing" -ne 0 ]; then
  echo "$missing objects are missing; the cache as it was is in $backup" >&2
  exit 1
fi
echo "packs: $n -> $(packs), no object lost"
echo "the cache as it was: $backup (delete it when satisfied)"
