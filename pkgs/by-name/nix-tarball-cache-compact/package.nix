# Merges the packs of Nix's tarball cache (~/.cache/nix/tarball-cache-v2) into one.
#
# Nix adds packs on every fetch and never merges them, and libgit2 lists them in quadratic time each
# time the cache is opened, twice per GitHub input: about 3.7 CPU s per input at 39,600 packs
# (NixOS/nix#16396, libgit2#7547).
#
# Run by hand, with no Nix process running, and never from a timer: a fetch that is under way when
# old packs are deleted can fail, because Nix's writers read the pack list only once. The command
# looks for such processes and stops if it finds one, as a second check and not in place of the first. Never use `git gc` or `git repack -a -d` on
# this cache: it has no refs, so both delete every object.
{
  coreutils,
  diffutils,
  findutils,
  gawk,
  git,
  gnugrep,
  util-linux,
  writeShellApplication,
}:
writeShellApplication {
  name = "nix-tarball-cache-compact";
  runtimeInputs = [
    coreutils
    diffutils
    findutils
    gawk
    git
    gnugrep
    util-linux
  ];
  text = builtins.readFile ./compact.sh;
  meta.description = "Merge the packs of Nix's tarball cache into one";
}
