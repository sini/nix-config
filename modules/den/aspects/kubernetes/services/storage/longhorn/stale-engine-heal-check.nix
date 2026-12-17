# The stale-engine watchdog's detection (stale-engine-heal.py) on fixed data:
#   nix build .#checks.x86_64-linux.longhorn-stale-engine-heal
{
  perSystem =
    { pkgs, ... }:
    {
      checks.longhorn-stale-engine-heal = pkgs.runCommand "longhorn-stale-engine-heal" { } ''
        ${pkgs.python3}/bin/python3 -I ${./stale-engine-heal.py} --self-test
        touch $out
      '';
    };
}
