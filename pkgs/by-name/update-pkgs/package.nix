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
    if [[ ''${#targets[@]} -eq 0 ]]; then
      all_mode=1
      system=$(nix eval --raw --impure --expr builtins.currentSystem)
      mapfile -t targets < <(
        nix eval ".#packages.$system" --apply builtins.attrNames --json | jq -r '.[]'
      )
    fi

    args=(--flake)
    [[ $build -eq 1 ]] && args+=(--build)
    [[ ''${#extra[@]} -gt 0 ]] && args+=("''${extra[@]}")

    rc=0
    failed=()
    log=$(mktemp)
    trap 'rm -f "$log"' EXIT
    for pkg in "''${targets[@]}"; do
      if [[ $all_mode -eq 1 ]] && printf '%s\n' "''${pinned[@]}" | grep -qxF "$pkg"; then
        echo ">> $pkg: skipped (pinned)"
        continue
      fi
      echo ">> $pkg: updating"
      if ! nix-update "''${args[@]}" "$pkg" 2>&1 | tee "$log"; then
        # nix-update raises UpdateError when a package simply can't be updated (no url,
        # already current); a CalledProcessError is a Nix command that failed, a real error.
        if grep -q 'CalledProcessError' "$log"; then
          echo "   $pkg: FAILED (a nix command errored; see above)"
          failed+=("$pkg")
        else
          echo "   $pkg: no update applied (not updatable or already current)"
          [[ $all_mode -eq 0 ]] && rc=1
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
