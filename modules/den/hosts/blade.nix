{ den, ... }:
{
  den.hosts.x86_64-linux.blade = {
    channel = "nixpkgs-master";
    environment = "dev";
    system-owner = "sini";
    system-access-groups = [ "workstation-access" ];

    networking.interfaces.wlo1 = {
      dhcp = "yes";
    };

    settings = {
      disk.zfs-disk-single.device_id = "/dev/disk/by-id/nvme-CT4000P3PSSD8_2431E8BD13D9";
      core.system.linux-kernel.optimization = "x86_64-v4";
      core.boot.wireless-initrd.firmware = [ "iwlwifi-so-a0-gf-a0-89.ucode.zst" ];
      core.impermanence = {
        wipeRootOnBoot = true;
        wipeHomeOnBoot = false;
      };
      # sini's xmsg node here; its links to sini's other nodes are derived
      # (policies/xmsg.nix), authenticated by the xmsg CA.
      applications.dev.ai.mcp.xmsg.federation.nodes.sini = { };
      # The owner's teammates via xmsg-executor, as on cortex (the fleet pin, the tmux prompting
      # templates, the module's owner grants and approval modes), so den-ag-design orchestrators
      # started here are dispatch parents (claude.nix's profile). A fresh journal: revision 1.
      applications.dev.ai.agents.xmsg-executor = {
        tmuxTemplates = true;
        listSocket = true;
        controlRevision = 1;
        # The daemon trusts this executor for `team_*` registrations, so a teammate's brief
        # and readiness register (#756 materializes the brief through register.sock).
        admitTeammates = true;
      };
      applications.dev.ai.mcp.xmsg.federation.observedBy = [ "sini.collector" ];
      # agent-quota@sini.blade, as on cortex and patch.
      applications.dev.ai.mcp.xmsg.agentQuotaService.enable = true;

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
      { lib, pkgs, ... }:
      {
        # The AX211's firmware (so-a0-gf-a0-89, the newest Intel ships) asserts
        # LMAC 10BA with TX checksum offload on (11 crashes in 10 days), and its
        # restart left rarely used TIDs dropping uplink frames for hours (ssh's
        # EF marking hung). Intel's fix is offload off:
        # https://bugzilla.kernel.org/show_bug.cgi?id=221585#c28
        services.udev.extraRules = ''
          ACTION=="add", SUBSYSTEM=="net", DRIVERS=="iwlwifi", RUN+="${lib.getExe pkgs.ethtool} -K $name tx off"
        '';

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
        # The owner's teammates via xmsg-executor (settings above), with its adapters.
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
