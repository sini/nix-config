{ den, ... }:
{
  den.hosts.x86_64-linux.bitstream = {
    channel = "nixos-unstable";
    environment = "dev";
    system-owner = "sini";
    system-access-groups = [ "server-access" ];

    networking = {
      bonds.bond0 = {
        interfaces = [
          "eno1"
          "enp2s0"
        ];
        mode = "balance-xor";
        transmitHashPolicy = "layer3+4";
      };
      interfaces.bond0 = {
        ipv4 = [ "10.9.1.1/16" ];
        # The address networkd generated for bond0, read live 2026-11-11 and pinned
        # (the bond's MACAddress=), so a reinstall cannot change the reservation's key.
        mac = "e2:3a:b3:99:7c:4b";
      };
    };

    settings = {
      disk.zfs-disk-single.device_id = "/dev/disk/by-id/nvme-Samsung_SSD_970_EVO_1TB_S467NF0K501016P";
      # 12 threads / 29 GB, and it runs the agent fleet's evaluations beside its builds; heavy
      # builds offload to the remote builders, so local builds stay small.
      core.nix = {
        maxJobs = 3;
        cores = 4;
      };
      # 189 of 193 OOM kills in one day were kswapd's MGLRU guard firing with the zram swap
      # full, each taking a 3-41 MiB nix-daemon worker (and its client's build) for nothing.
      core.system.linux-kernel.mglruMinTtlMs = 0;
      # Remote-build capacity offered to the fleet, below its own local budget.
      roles.nix-builder.maxJobs = 2;
      core.impermanence = {
        wipeRootOnBoot = true;
        wipeHomeOnBoot = false;
      };

      # The FF-680W on the wireless network; its button triggers the scans.
      services.scanning.epson.scanner = "10.9.10.1";

      applications.dev.ai.mcp.hindsight.handoffRepos = [ "Documents/repos/sini/den-ag-design" ];
      applications.dev.security.ssh-agent-mux.siniFork = true;

      applications.dev.mux.herdr-pair.session = "default";
      applications.dev.mux.herdr-pair.pairs.sini = [ "vic" ];

      # sini's and vic's xmsg nodes here. Their links (to each other and to sini@cortex)
      # and the genie-guard pod's leaf are derived (policies/xmsg.nix).
      applications.dev.ai.mcp.xmsg.federation.nodes = {
        sini = { };
        vic.port = 7789;
      };
      # sini's node here grants the pilot collector observe (vic's never does).
      applications.dev.ai.mcp.xmsg.federation.observedBy = [ "sini.collector" ];
      # Message bodies for Mission Control's message text, kept 30 days, sini's daemon only
      # (owner 2026-12-11; Artemis: vic's stays off, a capture-only edit is outside the lane hold).
      applications.dev.ai.mcp.xmsg.messageBodies = {
        capture = true;
        retentionSecs = 30 * 24 * 3600;
        users = [ "sini" ];
      };
      # Only sini's daemon and executor take the successor lane's pin (xmsg-lane); vic's
      # daemon, the genie tiers and matrix-xmsg keep the fleet's xmsg.
      # Temporary: remove with the xmsg-lane input under the condition beside it (mcp/xmsg.nix).
      applications.dev.ai.mcp.xmsg.laneUsers = [ "sini" ];
      # Only the EXECUTOR stays on the lane: sini's daemon builds from the fleet input, the
      # same input as its module flags and the fleet peers file (the lane binary rejects
      # both; xmsg-design deep audit APP-F1).
      applications.dev.ai.mcp.xmsg.laneDaemon = false;

      # agent-quota@sini.bitstream, as on cortex and patch.
      applications.dev.ai.mcp.xmsg.agentQuotaService.enable = true;

      # One managed den-ag-design lane (the orchestrator-successor pilot, xmsg 01ff759e):
      # Claude teammates under the owner-selected unsafe profile. Installed and running;
      # nothing dispatches to it until its orchestrator does. Its workspace is the lane's
      # own private repository on this host (Artemis's ruling, 2026-12-05), never this
      # host's den-ag-design checkout; dispatches name their base from it.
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
        repository = "/home/sini/den-ag-design-teams/gen-lane-bitstream";
        approvedRoot = "den-ag-design-teams";
        controlRevision = 1;
        maxWallMs = 8 * 3600 * 1000;
        passEnv = [
          "USER"
          "LANG"
          "XDG_RUNTIME_DIR"
        ];
        autoInput = true;
        admitTeammates = true;
      };

      # @genie support bot: #support:json64.dev (testing), #denful:matrix.org and a private room.
      services.matrix-xmsg = {
        rooms = [
          "!dj6ESTc_Wy5FaLnR-Sj1o_WOqnDeUZWoloV8HuijXs8"
          "!mafjNSATIwbTXcmNzX:matrix.org"
          "!qqfdClEfuMzZNEjvGO:matrix.org" # private room (invite)
          "!NbOtAeWMLV6MjYH3QtXolO8MuGXp6dBfnB0uO8nSpJI" # #genie-dev: tier 1's vetting room (invite)
        ];
        # #genie-dev goes to genie-agent's Tier 1, whose guard-in screens every request;
        # the other rooms stay on genie-support, screened by the bot.
        roomRoutes."!NbOtAeWMLV6MjYH3QtXolO8MuGXp6dBfnB0uO8nSpJI" = {
          # Strict service delivery: only the registered service `genie` receives it.
          expertRef = "svc:genie";
          screenMentions = false;
        };
        extraTrustedMxids = [
          "@theutz:matrix.org"
          "@drupol:matrix.org"
          "@vborja:matrix.org"
          "@sini:matrix.org"
          "@fmway:gitter.im"
          # Owner, 2026-12-23 (Den Matrix thread).
          "@vipultyagi:matrix.org"
          "@tomwrw:matrix.org"
        ];
      };
    };
  };

  den.aspects.bitstream = {
    includes = with den.aspects; [
      # A tailnet exit node beside uplink's, so roaming devices keep one through home.
      core.network.tailscale.exit-node
      # den-ag-design publishes gen-status from here (docs/static-sites-to-garage.md).
      services.web.gen-status-publisher
      # genie-support publishes the den docs preview to den.json64.dev from here.
      services.web.den-docs-publisher
      services.web.gen-framework-publisher
      roles.default
      roles.server
      roles.dev
      roles.nix-builder

      disk.zfs-disk-single
      core.boot.network-initrd
      hardware.cpu.amd
      hardware.gpu.amd

      applications.dev.mux.herdr-pair
      services.matrix-xmsg
      services.ai.genie-expert
      services.ai.genie-xmsg
      services.ai.genie-tier1
      services.ai.genie-experts
      services.scanning.epson
    ];

    sini.includes = with den.aspects; [
      services.ai.genie-bank-review
      # Claude teammates (xmsg-executor; settings above), with their adapters.
      applications.dev.ai.agents.acp-adapters
      applications.dev.ai.agents.xmsg-executor
    ];
    vic.includes = with den.aspects; [ roles.dev ];
  };
}
