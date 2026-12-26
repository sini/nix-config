# Fleet facts the provisioning scripts (nix-flake-provision-keys, update-tang-disk-keys)
# read with `nix eval`. Built from den host records, the way the colmena battery reads
# them, so no host is instantiated.
{ config, lib, ... }:
let
  hosts = lib.foldl' (acc: system: acc // (config.den.hosts.${system} or { })) { } (
    builtins.attrNames (config.den.hosts or { })
  );

  # Hosts with their own flake output; guests (intoAttr = [ ]) are installed with their parent.
  installable = lib.filterAttrs (_: h: h.intoAttr != [ ] && (h.class or "nixos") == "nixos") hosts;

  servesTang = h: builtins.elem "services/security/tang" (h.deployment.tags or [ ]);
in
{
  # Installable hosts and the address to reach each one (first IPv4, else its tailnet name).
  flake.provisioning.hosts = lib.mapAttrs (_: h: { inherit (h.deployment) address; }) installable;

  # Tang servers a new host's Clevis JWE binds to: name -> IPv4.
  flake.provisioning.tangServers = lib.mapAttrs (_: h: lib.head h.ipv4) (
    lib.filterAttrs (_: h: h.intoAttr != [ ] && (h.ipv4 or [ ]) != [ ] && servesTang h) hosts
  );
}
