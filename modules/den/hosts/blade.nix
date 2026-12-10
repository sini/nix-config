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
      applications.dev.ai.mcp.xmsg.federation.observedBy = [ "sini.collector" ];
      # cortex relays the xmsg gateway's sends here (clusters/axon.nix xmsg-gateway.relayed).
      applications.dev.ai.mcp.xmsg.federation.relayedBy = [ "sini.cortex" ];
      applications.dev.ai.mcp.hindsight.handoffRepos = [ "Documents/repos/sini/den-ag-design" ];
      applications.dev.security.ssh-agent-mux.siniFork = true;
      applications.dev.security.opkssh-client.siniFork = true;
      # The den-ag-design writer chain's executor (writer-successor-at-close spec v1, owner
      # decision 2026-12-09): each writer launches its successor at close through it. The
      # config fixes the source checkout and the repo id, so a launch request names only a
      # base revision (M1). Profile as bitstream's; no Mission Control grant; the heavy-run
      # pool is unchanged. Runs on the fleet xmsg pin (no lane input).
      applications.dev.ai.agents.xmsg-executor = {
        harness = "claude";
        pinId = "claude-acp-v1";
        model = {
          provider = "anthropic";
          name = "claude-opus-5-5";
        };
        # claude-agent-acp's alias for the model.
        nativeModelId = "opus";
        nativeMode = "auto";
        repo = "den-ag-design";
        # The canonical checkout, the source of each successor's fresh worktree (spec M2).
        repository = "/home/sini/Documents/repos/sini/den-ag-design";
        # A dedicated sini-owned directory for this chain's worktrees: each successor gets
        # a fresh executor worktree here (spec section 5 Q1, Artemis: option (a)).
        approvedRoot = "den-ag-design-writer";
        controlRevision = 1;
        maxWallMs = 8 * 3600 * 1000;
        passEnv = [
          "USER"
          "LANG"
          "XDG_RUNTIME_DIR"
        ];
        autoInput = true;
        admitTeammates = true;
        # Each successor's tracker DB is its own worktree's .beads (spec section 5 Q1 (a);
        # xmsg a8128bd9, Artemis ruling D).
        beadsDirInWorktree = true;
        # auto without the bypassPermissions mode (Artemis ruling (ii), xmsg #596 a534d1da).
        claudeAutoWithoutBypass = true;
      };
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
        # The writer chain's executor (settings above), with its adapters.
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
