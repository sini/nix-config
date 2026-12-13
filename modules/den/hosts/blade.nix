{ den, ... }:
{
  den.hosts.x86_64-linux.blade = {
    channel = "nixpkgs-master";
    environment = "dev";
    system-owner = "sini";
    system-access-groups = [ "workstation-access" ];

    networking.interfaces.wlp0s20f3 = {
      dhcp = "yes";
    };

    settings = {
      disk.zfs-disk-single.device_id = "/dev/disk/by-id/nvme-CT4000P3PSSD8_2431E8BD13D9";
      core.system.linux-kernel.optimization = "x86_64-v4";
      core.impermanence = {
        wipeRootOnBoot = true;
        wipeHomeOnBoot = false;
      };
      # sini's xmsg node here; its links to sini's other nodes are derived
      # (policies/xmsg.nix), authenticated by the xmsg CA.
      applications.dev.ai.mcp.xmsg.federation.nodes.sini = { };
      # The auto-successor canary's executor (xmsg-design
      # reports/xmsg/blade-successor-readiness-2026-12-13.md): one SAFE headless Claude
      # profile and team on a throwaway scratch repository, with the session MCP,
      # verify_handoff's chain_tag and the bus's pinned xmsg and list socket. No
      # owner-unsafe profile and no Mission Control grant. Fleet xmsg pin (no lane input).
      applications.dev.ai.agents.xmsg-executor = {
        harness = "claude";
        pinId = "claude-acp-v1";
        model = {
          provider = "anthropic";
          name = "claude-sonnet-5-5";
        };
        nativeModelId = "sonnet";
        nativeMode = "default";
        repo = "successor-canary";
        # Created once on blade before the first start (the prepare step refuses a missing repo).
        repository = "/home/sini/Documents/repos/sini/.scratch/successor-canary/repo";
        approvedRoot = "Documents/repos/sini/.scratch/successor-canary/worktrees";
        controlRevision = 1;
        maxWallMs = 3600 * 1000;
        passEnv = [
          "USER"
          "LANG"
          "XDG_RUNTIME_DIR"
        ];
        autoInput = true;
        # The successor is dispatched on the lifecycle socket, not as a team_* teammate,
        # so the daemon's unit stays as deployed (no daemon restart at the canary's deploy).
        admitTeammates = false;
        ownerProfile = false;
        # The scratch sessions' `xmsg-executor` is this executor's pinned binary (a
        # Home-Manager-only activation leaves the per-user profile without it).
        keepSearchPath = true;
        # Each scratch session's tracker is its own worktree's .beads, as the writer chain's
        # (close.py boot-tracker verifies it).
        beadsDirInWorktree = true;
        canary = { };
      };
      applications.dev.ai.mcp.xmsg.federation.observedBy = [ "sini.collector" ];

      # Message bodies for Mission Control's Show message, kept 30 days (owner, 2026-12-06).
      applications.dev.ai.mcp.xmsg.messageBodies = {
        capture = true;
        retentionSecs = 30 * 24 * 3600;
      };
      # cortex relays the xmsg gateway's sends here (clusters/axon.nix xmsg-gateway.relayed).
      applications.dev.ai.mcp.xmsg.federation.relayedBy = [ "sini.cortex" ];
      applications.dev.ai.mcp.hindsight.handoffRepos = [ "Documents/repos/sini/den-ag-design" ];
      applications.dev.security.ssh-agent-mux.siniFork = true;
      applications.dev.security.opkssh-client.siniFork = true;
    };
  };

  den.aspects.blade = {
    includes = with den.aspects; [
      roles.default
      roles.workstation
      roles.gaming
      roles.dev
      roles.dev-gui
      roles.messaging
      roles.media

      hardware.cpu.intel
      hardware.gpu.intel
      hardware.gpu.nvidia
      hardware.gpu.nvidia-prime
      hardware.laptop
      hardware.razer
      hardware.performance

      # desktop.hyprland
      desktop.uwsm

      disk.zfs-disk-single

      core.boot.wireless-initrd
      core.network.manager
      core.network.tailscale

      applications.dev.mux.herdr-pair
    ];

    nixos =
      { lib, ... }:
      {
        # thermald stacks a software RAPL clamp on top of the hardware's own
        # TJmax throttling and drives PL1 to ~0W, so the package oscillates
        # between a stall and full power instead of throttling smoothly.
        # Measured under identical all-core load: PL1 spread 100W with it
        # running (20W..120W), 0W with it stopped. The oscillation is what
        # produces the frametime and audio-deadline misses under game load.
        services.thermald.enable = lib.mkForce false;

        # Lets user-space MSR tools (undervolt, below) write without the kernel
        # tainting or logging each write; msr defaults to restricted writes.
        boot.kernelParams = [ "msr.allow_writes=on" ];

        # Thermally limited rather than power limited, so shedding voltage at
        # constant frequency is the only tuning that raises sustained clocks
        # instead of just relocating heat. Measured at -75mV core+cache under
        # identical all-core load: +233MHz (+10%) at the same package
        # temperature. coreOffset drives both --core and --cache; the CPU
        # applies the smaller of the two regardless. useTimer because a lost
        # offset is silent -- the machine just runs slower.
        services.undervolt = {
          enable = true;
          coreOffset = -75;
          useTimer = true;
        };
      };

    sini = {
      includes = with den.aspects; [
        # applications.wayland.waybar
        # applications.wayland.swaync
        # applications.wayland.hypridle
        # applications.wayland.hyprland-split-monitors
        applications.media.spotify-player
        # The successor canary's executor (settings above), with its adapters.
        applications.dev.ai.agents.acp-adapters
        applications.dev.ai.agents.xmsg-executor
      ];
    };

    shuo = {
      includes = with den.aspects; [
        applications.browsers.firefox
        applications.gaming.steam
        applications.media.spicetify
      ];
    };
  };
}
