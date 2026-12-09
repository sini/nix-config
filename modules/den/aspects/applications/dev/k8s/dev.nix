{
  den.aspects.applications.dev.k8s.dev = {
    homeManager =
      { pkgs, ... }:
      {
        home.packages = [
          pkgs.devspace
          pkgs.kind
          pkgs.kops
          pkgs.kluctl
          pkgs.kompose
          pkgs.skaffold
          pkgs.tilt
          pkgs.kail
          pkgs.krane
          # shortcut: kpt is left out while nixpkgs' kpt 1.0.0-beta.55 fails to build (Go
          # refuses the LTO section in its vendored wasmtime library); restore it once
          # cache.nixos.org has a kpt build again.
          pkgs.kontemplate
          pkgs.timoni
        ];
      };
  };
}
