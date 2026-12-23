{ den, lib, ... }:
{
  den.hosts.patch = {
    environment = "dev";
    system = "aarch64-darwin";
    channel = "nixpkgs-master";
    system-access-groups = [ "system-access" ];
    system-owner = "sini";

    users.sini = { };

    settings.applications.dev.ai.mcp.hindsight.handoffRepos = [ "Documents/repos/sini/den-ag-design" ];
    settings.applications.dev.security.ssh-agent-mux.siniFork = true;
    settings.applications.dev.security.opkssh-client.siniFork = true;
    # sini's xmsg node here, under launchd; its links to sini's other nodes are
    # derived (policies/xmsg.nix).
    settings.applications.dev.ai.mcp.xmsg.federation.nodes.sini = { };
    settings.applications.dev.ai.mcp.xmsg.federation.observedBy = [ "sini.collector" ];

    # Message bodies for Mission Control's Show message, kept 30 days (owner, 2026-12-06).
    settings.applications.dev.ai.mcp.xmsg.messageBodies = {
      capture = true;
      retentionSecs = 30 * 24 * 3600;
    };
    # cortex relays the xmsg gateway's sends here (clusters/axon.nix xmsg-gateway.relayed).
    settings.applications.dev.ai.mcp.xmsg.federation.relayedBy = [ "sini.cortex" ];
    # agent-quota@sini.patch, as on cortex: the launchd agent comes from xmsg execServices.
    settings.applications.dev.ai.mcp.xmsg.agentQuotaService.enable = true;
    # Two concurrent macOS jobs for xmsg (owner, 2026-12-22; ~30 were queued).
    settings.services.ci.github-runner-macos.instances = 2;
  };

  den.aspects.patch = {
    includes = with den.aspects; [
      roles.default
      roles.dev
      roles.darwin-workstation

      # Build Linux closures locally for the fleet. linux-builder (aarch64-linux,
      # cached image) bootstraps the toolchain; rosetta-builder (x86_64-linux +
      # aarch64-linux) can't be built until a Linux builder is already running,
      # so it's enabled in a second switch once this one is live:
      #   1. switch with linux-builder (below) -> aarch64-linux builder comes up
      #   2. swap to core.nix.rosetta-builder -> its image builds on that builder
      core.nix.linux-builder
      # A self-hosted runner for xmsg's macOS CI (owner, 2026-12-21).
      services.ci.github-runner-macos
      # xmsg-ci: agents' direct Darwin checks over SSH (owner, 2026-12-22; xmsg-vm1y).
      services.ci.ssh-ci-user
    ];

    darwin = {
      # macOS uses uid 501 instead of 1000
      users.users.sini.uid = lib.mkForce 501;

      security.pam.services.sudo_local.touchIdAuth = true;

      # stateVersion is set by the core.nix.stateVersion aspect (darwin = 6).
      system.primaryUser = "sini";
    };
  };
}
