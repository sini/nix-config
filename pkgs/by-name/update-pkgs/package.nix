# Reusable updater for the repo's custom packages (pkgs/by-name). Wraps
# nix-update, which fetches each package's source, rewrites version + source
# hash (and vendor/cargo hashes when building), and verifies the build.
#
#   update-pkgs                  # update every flake package (best effort)
#   update-pkgs foo bar          # update only the named packages
#   update-pkgs --no-build foo   # skip the post-update build
#   update-pkgs foo -- --version=branch=main   # pass extra flags to nix-update
#
# Packages in PINNED are skipped in all-packages mode (cni-plugin-cilium tracks the
# cilium chart's version, and nix-update would move it to the newest tag, a
# pre-release included). Bump one explicitly with its version after `--`:
#   update-pkgs cni-plugin-cilium -- --version=1.20.6
{
  writeShellApplication,
  nix-update,
  nix,
  jq,
}:
writeShellApplication {
  name = "update-pkgs";
  meta.description = "Update custom package sources via nix-update";
  runtimeInputs = [
    nix-update
    nix
    jq
  ];
  text = ''
    pinned=(
      cni-plugin-cilium
    )

    build=1
    targets=()
    extra=()

    while [[ $# -gt 0 ]]; do
      case "$1" in
        --no-build) build=0; shift ;;
        --) shift; extra=("$@"); break ;;
        -h | --help)
          echo "Usage: update-pkgs [--no-build] [PACKAGE...] [-- nix-update args]"
          exit 0
          ;;
        # An unknown flag would otherwise be taken as a package name, and the real
        # package updated without it (`foo --version 1.2` bumped foo to the latest tag).
        -*)
          echo "update-pkgs: unknown option '$1'; pass nix-update options after --, e.g. update-pkgs PACKAGE -- --version=1.2.3" >&2
          exit 2
          ;;
        *) targets+=("$1"); shift ;;
      esac
    done

    all_mode=0
    broken=()
    if [[ ''${#targets[@]} -eq 0 ]]; then
      all_mode=1
      system=$(nix eval --raw --impure --expr builtins.currentSystem)
      # Only packages with a fetched source: scripts and flake apps (writeShellApplication
      # and friends) have no src for nix-update to bump. A package whose src fails to
      # evaluate is "broken" and fails the run rather than dropping out of the list.
      # shellcheck disable=SC2016 # the single-quoted text is a Nix expression
      discovery=$(nix eval ".#packages.$system" --json --apply '
        ps: builtins.groupBy (n:
          let r = builtins.tryEval (let s = ps.''${n}.src or null; in
            builtins.isAttrs s && (s ? url || s ? urls || s ? gitRepoUrl));
          in if !r.success then "broken" else if r.value then "target" else "nosrc")
          (builtins.attrNames ps)')
      mapfile -t targets < <(jq -r '.target // [] | .[]' <<< "$discovery")
      mapfile -t broken < <(jq -r '.broken // [] | .[]' <<< "$discovery")
      if [[ ''${#targets[@]} -eq 0 ]]; then
        echo "update-pkgs: discovery found no package with a fetched source" >&2
        exit 1
      fi
    fi

    args=(--flake)
    [[ $build -eq 1 ]] && args+=(--build)
    [[ ''${#extra[@]} -gt 0 ]] && args+=("''${extra[@]}")

    # nix-update's outcomes for a package it can't update: no fetched url, or a source host
    # it can't query for releases (bump those explicitly with --version).
    harmless='nix_update\.errors\.(UpdateError: Could not find a url in the derivations src attribute|VersionError: Please specify the version)'
    rc=0
    failed=("''${broken[@]}")
    for pkg in "''${broken[@]}"; do
      echo ">> $pkg: FAILED (its src does not evaluate)"
    done
    log=$(mktemp)
    trap 'rm -f "$log"' EXIT
    for pkg in "''${targets[@]}"; do
      if [[ $all_mode -eq 1 ]] && printf '%s\n' "''${pinned[@]}" | grep -qxF "$pkg"; then
        echo ">> $pkg: skipped (pinned)"
        continue
      fi
      echo ">> $pkg: updating"
      if ! nix-update "''${args[@]}" "$pkg" 2>&1 | tee "$log"; then
        # Fail closed: only nix-update's known "can't update this" outcomes are a skip;
        # any other failure (a Nix eval error, a crash) fails the run.
        if grep -q -E "$harmless" "$log"; then
          echo "   $pkg: no update applied (not updatable)"
          [[ $all_mode -eq 0 ]] && rc=1
        else
          echo "   $pkg: FAILED (see above)"
          failed+=("$pkg")
        fi
      fi
    done
    if [[ ''${#failed[@]} -gt 0 ]]; then
      echo "update-pkgs: ''${#failed[@]} package(s) failed: ''${failed[*]}" >&2
      rc=1
    fi
    exit $rc
  '';
}
