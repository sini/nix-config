# This file defines overlays
{ inputs, ... }:
{
  # This one contains whatever you want to overlay
  # You can change versions, add patches, set compilation flags, anything really.
  # https://nixos.wiki/wiki/Overlays
  modifications = final: prev: {
    # mesa 26.3.2's panfrost (Arm Mali) fails to compile for i686 (a size_t/uint64_t
    # callback mismatch in panfrost_kmod.c), and Hydra has no i686 mesa; the x86 hosts only
    # need 32-bit mesa for Steam (hardware.graphics.enable32Bit). Drop panfrost there: the
    # drivers, and the hard-coded panfrost tools and panfrost-virtio, which compile it too.
    # shortcut: i686 only; remove once nixpkgs' pkgsi686Linux.mesa builds again.
    mesa =
      if prev.stdenv.hostPlatform.isi686 then
        (prev.mesa.override {
          galliumDrivers = prev.lib.remove "panfrost" prev.mesa.galliumDrivers;
          vulkanDrivers = prev.lib.remove "panfrost" prev.mesa.vulkanDrivers;
        }).overrideAttrs
          (old: {
            mesonFlags = map (
              f:
              if f == "-Dtools=asahi,panfrost" then
                "-Dtools=asahi"
              else if f == "-Dpanfrost-virtio=true" then
                "-Dpanfrost-virtio=false"
              else
                f
            ) old.mesonFlags;
          })
      else
        prev.mesa;

    kanidm-provision = prev.kanidm-provision.overrideAttrs (_old: rec {
      src = prev.fetchFromGitHub {
        owner = "sini";
        repo = "kanidm-provision";
        rev = "576666aa70e045142665215a8d29ea2bbbb6bcf6";
        hash = "sha256-12XZRrs71tcUVyFBm7rrAM6DdOz8+wY0MmB+yvwGrt0=";
      };

      cargoDeps = prev.rustPlatform.fetchCargoVendor {
        inherit src;
        hash = "sha256-dPTrIc/hTbMlFDXYMk/dTjqaNECazldfW43egDOwyLM=";
      };
    });

    # libtmux 0.70.0's tests fail on Darwin (7 of 1661: tmux socket paths under the
    # long macOS build dir exceed the 103-byte limit, plus wedged-server timeouts); it
    # reaches patch through tmuxPlugins.tmux-window-name.
    # shortcut: Darwin only, drop once nixpkgs' libtmux passes there.
    pythonPackagesExtensions = prev.pythonPackagesExtensions ++ [
      (_pyfinal: pyprev: {
        libtmux = pyprev.libtmux.overridePythonAttrs (
          _old: prev.lib.optionalAttrs prev.stdenv.hostPlatform.isDarwin { doCheck = false; }
        );
      })
    ];

    # syncthingtray 2.1.7's ConnectionTests::testConnection fails deterministically against
    # this nixpkgs' syncthing ("Unable to load certificate used by Syncthing").
    # shortcut: tests off for the tray applet only, drop once nixpkgs' syncthingtray builds.
    syncthingtray = prev.syncthingtray.overrideAttrs { doCheck = false; };

    # nixpkgs-master's qtutilities fetches Martchus/qtutilities 4ab34adf.diff, whose generated
    # diff changed once upstream merged the PR (same one-file CMake change: map the macOS/iOS
    # Quick Controls style to its Qt module name; reviewed 2026-12-15). Re-pin its hash.
    # shortcut: drop once nixpkgs-master updates the hash.
    qt6Packages = prev.qt6Packages.overrideScope (
      _qfinal: qprev: {
        qtutilities = qprev.qtutilities.overrideAttrs (old: {
          patches = map (
            p:
            if (p.name or "") == "fix-quick-controls-style-module-name.patch" then
              p.overrideAttrs { outputHash = "sha256-Sk1ecwlQ69jtEO1rU3oUD9qK2YQ/rPCKzpUg7iROrsk="; }
            else
              p
          ) (old.patches or [ ]);
        });
      }
    );

    zjstatus = inputs.zjstatus.packages.${prev.stdenv.hostPlatform.system}.default;
    nixidy = inputs.nixidy.packages.${prev.stdenv.hostPlatform.system}.default;
    agenix-rekey = inputs.agenix-rekey.packages.${prev.stdenv.hostPlatform.system}.default;
  };

  # Thread the gen-lsp flake source to pkgs-by-name so pkgs/by-name/gen-lsp-mcp
  # can take `gen-lsp-src` as a callPackage arg and build the mcp/ subdir
  # hermetically (from the locked gen-lsp input, not a re-export of its package).
  gen-lsp-src = _final: _prev: {
    gen-lsp-src = inputs.gen-lsp;
  };

  # When applied, the unstable nixpkgs set (declared in the flake inputs) will
  # be accessible through 'pkgs.unstable'
  unstable-packages = final: _prev: {
    unstable = import inputs.nixpkgs-unstable {
      inherit (final.stdenv.hostPlatform) system;
      config.allowUnfree = true;
    };
  };
}
