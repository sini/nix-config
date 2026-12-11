# DO-NOT-EDIT. This file was auto-generated using github:denful/flake-file.
# Use `nix run .#write-flake` to regenerate it.
{
  description = "A NixOS flake describing homelab kubernetes nodes, kubernetes service deployments,\nmac laptop, desktop workstation, virtualized VFIO, and all manner of things compute.\n";

  outputs = inputs: inputs.flake-parts.lib.mkFlake { inherit inputs; } (inputs.import-tree ./modules);

  nixConfig = {
    abort-on-warn = false;
    accept-flake-config = true;
    allow-import-from-derivation = true;
    auto-optimise-store = true;
    extra-deprecated-features = [
      "or-as-identifier"
      "broken-string-escape"
    ];
    extra-experimental-features = [
      "pipe-operator"
      "pipe-operators"
    ];
    extra-substituters = [
      "https://nix-community.cachix.org"
      "https://install.determinate.systems"
    ];
    extra-trusted-public-keys = [
      "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs="
      "cache.flakehub.com-3:hJuILl5sVK4iKm86JzgdXW12Y2Hwd5G07qKtHTOcDCM="
    ];
    lazy-trees = true;
    submodules = true;
    use-xdg-base-directories = true;
  };

  inputs = {
    agenix = {
      url = "github:ryantm/agenix";
      inputs = {
        home-manager.follows = "home-manager";
        nixpkgs.follows = "nixpkgs-unstable";
      };
    };
    agenix-rekey = {
      url = "github:sini/agenix-rekey/feat/settings";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    agenix-rekey-to-sops = {
      url = "github:sini/agenix-rekey-to-sops";
      inputs = {
        agenix-rekey.follows = "agenix-rekey";
        nixpkgs.follows = "nixpkgs-unstable";
      };
    };
    ayugram-desktop = {
      type = "git";
      url = "https://github.com/ndfined-crp/ayugram-desktop/";
      submodules = true;
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    base16-schemes = {
      url = "github:tinted-theming/schemes";
      flake = false;
    };
    betterfox = {
      url = "github:yokoffing/Betterfox";
      flake = false;
    };
    brag = {
      url = "github:latent-spaces/brag";
      flake = false;
    };
    caveman = {
      url = "github:JuliusBrussee/caveman";
      flake = false;
    };
    claude-plugins-official = {
      url = "github:anthropics/claude-plugins-official";
      flake = false;
    };
    codebase-memory-mcp = {
      url = "github:DeusData/codebase-memory-mcp";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    colmena = {
      url = "github:sini/colmena/feat/local-system-detection";
      inputs = {
        flake-compat.follows = "flake-compat";
        flake-utils.follows = "flake-utils";
        nixpkgs.follows = "nixpkgs-unstable";
      };
    };
    dag.url = "github:denful/dag";
    declarative-jellyfin = {
      url = "github:Sveske-Juice/declarative-jellyfin";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    den.url = "github:denful/den";
    den-diagram = {
      url = "github:denful/den-diagram";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    devshell = {
      url = "github:numtide/devshell";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    diagram-design = {
      url = "github:cathrynlavery/diagram-design";
      flake = false;
    };
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    fenix = {
      url = "github:nix-community/fenix";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    files.url = "github:sini/files";
    firefox-addons = {
      url = "gitlab:rycee/nur-expressions?dir=pkgs/firefox-addons";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    flake-compat.url = "github:edolstra/flake-compat";
    flake-file.url = "github:vic/flake-file";
    flake-parts = {
      url = "github:hercules-ci/flake-parts";
      inputs.nixpkgs-lib.follows = "nixpkgs-unstable";
    };
    flake-root.url = "github:srid/flake-root";
    flake-utils = {
      url = "github:numtide/flake-utils";
      inputs.systems.follows = "systems";
    };
    gen.url = "github:sini/gen";
    gen-lsp = {
      url = "github:sini/gen-lsp";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    genie-agent = {
      url = "github:sini/genie-agent";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    genie-agent-helm = {
      url = "github:sini/genie-agent/8017e558234e56e8af65b31452f109bcc4468b61";
      flake = false;
    };
    git-hooks-nix.url = "github:cachix/git-hooks.nix";
    graphify = {
      url = "github:Graphify-Labs/graphify";
      flake = false;
    };
    gsesh = {
      url = "gitlab:hmajid2301/gsesh";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    gstack = {
      url = "github:garrytan/gstack";
      flake = false;
    };
    haumea = {
      url = "github:nix-community/haumea/v0.2.2";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    headroom = {
      url = "github:headroomlabs-ai/headroom";
      flake = false;
    };
    hermes-agent.url = "github:NousResearch/hermes-agent";
    hipfire.url = "github:warpfront/hipfire";
    hm-wrapper-modules = {
      url = "github:sini/hm-wrapper-modules";
      inputs = {
        home-manager.follows = "home-manager-unstable";
        nix-wrapper-modules.follows = "nix-wrapper-modules";
        nixpkgs.follows = "nixpkgs-unstable";
      };
    };
    home-manager = {
      url = "github:nix-community/home-manager/release-26.05";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    home-manager-master = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs-master";
    };
    home-manager-stable-darwin = {
      url = "github:nix-community/home-manager/release-26.05";
      inputs.nixpkgs.follows = "nixpkgs-stable-darwin";
    };
    home-manager-unstable = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    homebrew-cask = {
      url = "github:homebrew/homebrew-cask";
      flake = false;
    };
    homebrew-core = {
      url = "github:homebrew/homebrew-core";
      flake = false;
    };
    hyperframes = {
      url = "github:heygen-com/hyperframes";
      flake = false;
    };
    hyprland.url = "github:hyprwm/Hyprland";
    hyprland-plugins = {
      url = "github:hyprwm/hyprland-plugins";
      inputs.hyprland.follows = "hyprland";
    };
    impermanence.url = "github:nix-community/impermanence";
    import-tree.url = "github:vic/import-tree";
    jellarr = {
      url = "github:sini/jellarr/v0.6.0";
      inputs = {
        flake-parts.follows = "flake-parts";
        nixpkgs.follows = "nixpkgs-unstable";
        nixpkgs-jellyfin-10_11.follows = "nixpkgs";
        systems.follows = "systems";
        treefmt-nix.follows = "treefmt-nix";
      };
    };
    kubenix = {
      url = "github:pizzapim/kubenix";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    llm-agents.url = "github:numtide/llm-agents.nix";
    llm-agents-executor.url = "github:numtide/llm-agents.nix/aca6bfb2440503d090003b1064a44df8a8a54b5f";
    matrix-xmsg = {
      url = "github:sini/matrix-xmsg";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    mattpocock-skills = {
      url = "github:mattpocock/skills";
      flake = false;
    };
    microvm = {
      url = "github:microvm-nix/microvm.nix";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    ninfer-3090.url = "github:Don-Chad/ninfer-3090/release/v0.6.2-rtx3090";
    niri.url = "github:sodiboo/niri-flake";
    nix-cachyos-kernel = {
      url = "github:xddxdd/nix-cachyos-kernel";
      inputs = {
        flake-parts.follows = "flake-parts";
        nixpkgs.follows = "nixpkgs-unstable";
      };
    };
    nix-darwin = {
      url = "github:LnL7/nix-darwin/nix-darwin-26.05";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    nix-darwin-unstable = {
      url = "github:LnL7/nix-darwin";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    nix-flatpak.url = "github:gmodena/nix-flatpak";
    nix-gaming = {
      url = "github:fufexan/nix-gaming";
      inputs = {
        flake-parts.follows = "flake-parts";
        nixpkgs.follows = "nixpkgs-unstable";
      };
    };
    nix-homebrew.url = "github:zhaofengli/nix-homebrew";
    nix-index-database = {
      url = "github:nix-community/nix-index-database";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    nix-kube-generators.url = "github:farcaller/nix-kube-generators";
    nix-on-droid = {
      url = "github:nix-community/nix-on-droid";
      inputs = {
        home-manager.follows = "home-manager-unstable";
        nixpkgs.follows = "nixpkgs-unstable";
      };
    };
    nix-rosetta-builder = {
      url = "github:cpick/nix-rosetta-builder";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    nix-topology = {
      url = "github:oddlama/nix-topology";
      inputs = {
        flake-parts.follows = "flake-parts";
        nixpkgs.follows = "nixpkgs-unstable";
      };
    };
    nix-vscode-extensions = {
      url = "github:nix-community/nix-vscode-extensions";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    nix-wrapper-modules = {
      url = "github:BirdeeHub/nix-wrapper-modules";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    nixcord = {
      url = "github:kaylorben/nixcord";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    nixhelm.url = "github:nix-community/nixhelm";
    nixidy = {
      url = "github:sini/nixidy/fix/replace-function";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    nixkraken.url = "github:nicolas-goudry/nixkraken";
    nixos-anywhere = {
      url = "github:numtide/nixos-anywhere";
      inputs = {
        disko.follows = "disko";
        nixos-stable.follows = "nixpkgs";
        nixpkgs.follows = "nixpkgs-unstable";
        treefmt-nix.follows = "treefmt-nix";
      };
    };
    nixos-facter-modules.url = "github:numtide/nixos-facter-modules";
    nixos-hardware.url = "github:nixos/nixos-hardware";
    nixpkgs.url = "github:nixos/nixpkgs/nixos-26.05";
    nixpkgs-master.url = "github:nixos/nixpkgs/master";
    nixpkgs-stable-darwin.url = "github:nixos/nixpkgs/nixpkgs-26.05-darwin";
    nixpkgs-unstable.url = "github:nixos/nixpkgs/nixos-unstable";
    nixpkgs-xr.url = "github:nix-community/nixpkgs-xr";
    noctalia = {
      url = "github:noctalia-dev/noctalia-shell";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    nvf.url = "github:notashelf/nvf";
    one-skill-to-rule-them-all = {
      url = "github:rebelytics/one-skill-to-rule-them-all";
      flake = false;
    };
    panix = {
      url = "github:mihakrumpestar/panix";
      inputs = {
        flake-utils.follows = "flake-utils";
        nixpkgs.follows = "nixpkgs-unstable";
      };
    };
    pkgs-by-name-for-flake-parts.url = "github:drupol/pkgs-by-name-for-flake-parts";
    ponytail = {
      url = "github:dietrichgebert/ponytail";
      flake = false;
    };
    proton-cachyos.url = "github:powerofthe69/proton-cachyos-nix";
    razerdaemon = {
      url = "github:sini/razer-control-revived";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    scope-engine.url = "github:sini/scope-engine/04cd87c076acfc1b023e6db912f9f0cb3029871d";
    shimmer = {
      url = "github:nuclearcodecat/shimmer";
      flake = false;
    };
    spicetify-nix.url = "github:Gerg-L/spicetify-nix";
    steam-config-nix = {
      url = "github:different-name/steam-config-nix";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    stylix = {
      url = "github:nix-community/stylix";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    superpowers-extended-cc = {
      url = "github:pcvelz/superpowers";
      flake = false;
    };
    systems.url = "github:nix-systems/default/future-26.11";
    terranix = {
      url = "github:terranix/terranix";
      inputs = {
        flake-parts.follows = "flake-parts";
        import-tree.follows = "import-tree";
        nixpkgs.follows = "nixpkgs-unstable";
        systems.follows = "systems";
      };
    };
    treefmt-nix = {
      url = "github:numtide/treefmt-nix";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    ucodenix.url = "github:e-tho/ucodenix";
    ui-ux-pro-max-skill = {
      url = "github:nextlevelbuilder/ui-ux-pro-max-skill";
      flake = false;
    };
    umu = {
      url = "github:Open-Wine-Components/umu-launcher?dir=packaging/nix";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    xmsg = {
      url = "github:sini/xmsg";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    xmsg-chart = {
      url = "github:sini/xmsg/ea825d4d7c9ebe294b31ab336981996a848c7d93";
      flake = false;
    };
    xmsg-collector-chart = {
      url = "github:sini/xmsg/10f244b4cb98e8f8520357a9392639eaaa69f2e9";
      flake = false;
    };
    xmsg-held = {
      url = "github:sini/xmsg/01ff759e7d03c24cb470bc754c4e7b19025529e1";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    xmsg-lane = {
      url = "github:sini/xmsg/1c5a493753f22a2709425b1108c8ad5a63bd97ae";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    xmsg-mcp-gateway-chart = {
      url = "github:sini/xmsg-mcp-gateway/fecf6200a8392c2750eb5273abe93d3cd51d7be8";
      flake = false;
    };
    zen-browser = {
      url = "github:0xc000022070/zen-browser-flake";
      inputs = {
        home-manager.follows = "home-manager-unstable";
        nixpkgs.follows = "nixpkgs-unstable";
      };
    };
    zjstatus.url = "github:dj95/zjstatus";
  };
}
