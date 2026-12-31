{ den, ... }:
let
  cudaHostKey = import ./_cortex-cuda-host-key.nix;
in
{
  den.hosts.x86_64-linux.cortex = {
    channel = "nixos-unstable";
    environment = "dev";
    system-owner = "sini";
    system-access-groups = [ "workstation-access" ];

    networking.interfaces.enp8s0 = {
      ipv4 = [ "10.9.2.1/16" ];
      # br0 adopts this, so the address the router has always known for cortex
      # is unchanged by bridging -- and identical at netboot, where the NIC
      # answers for itself.
      mac = "10:ff:e0:b6:6b:2b";
    };

    # enp8s0 moves into br0 and the addressing above rides on the bridge. The
    # name matters: the networking aspect matches `vm-*` into br0, so every
    # microvm tap enslaves itself and guests land directly on the LAN.
    networking.bridges.br0 = [ "enp8s0" ];

    # cortex-cuda is delivered as a CHILD host: resolved under cortex inheriting
    # the curated host.includes (agenix retargeted, core.users, collect pipes,
    # guest-os home-env) and routed into microvm.vms.cortex-cuda.config. The
    # GPU passthrough/vfio/arbitration overlay is layered host-side by
    # virtualization/microvm-guests.nix.
    guests.cortex-cuda = den.hosts.x86_64-linux.cortex-cuda;

    settings = {
      disk.zfs-disk-single.device_id = "/dev/disk/by-id/nvme-Samsung_SSD_990_PRO_4TB_S7KGNU0X704630A";
      # The owner-attachable tmux teammates in Mission Control Launch (both permission modes,
      # owner 2026-12-05); control revision 3 adopts them.
      applications.dev.ai.agents.xmsg-pilot.testMissionControl = true;
      # Revision 2 adopted the SAFE tmux Codex template (pilot-codex-tmux; xmsg-lywe.21);
      # revision 3 adopts pilot-codex's workspace-write native mode (xmsg-yo25.2);
      # revision 4 adds the owner `compact` grant on pilot teams and enables Codex compaction
      # for one qualification run (xmsg-tb1l.4.6);
      # revision 5 let the owner compact sessions of pilot-codex-tmux;
      # revision 6 turns compaction off again, which removes that right too (the inert team-level
      # `compact` grants stay);
      # revision 7 turns compaction on to stay, and restores that right;
      # revision 8 adopts the herdr Codex template (pilot-codex-herdr), without compaction, and
      # lets the owner compact sessions of the two headless teams, Claude's included.
      applications.dev.ai.agents.xmsg-pilot.controlRevision = 8;
      applications.dev.ai.agents.xmsg-pilot.compactCodexEnabled = true;
      applications.dev.ai.agents.xmsg-pilot.compactClaudeEnabled = true;
      applications.dev.ai.agents.xmsg-executor = {
        tmuxTemplates = true;
        listSocket = true;
        controlRevision = 4;
        # The daemon trusts this executor for `team_*` registrations, so a teammate's brief
        # and readiness register (#756 materializes the brief through register.sock).
        admitTeammates = true;
      };
      # 32 cores / 128 GB: the fleet's heaviest builder (an axon is 16 / 64). Four builds of
      # eight cores keep the product at the core count, so a kernel and a chromium link landing
      # together cannot square it.
      core.nix = {
        maxJobs = 4;
        cores = 8;
      };
      roles.nix-builder = {
        maxJobs = 4;
        speedFactor = 4;
      };
      core.system.linux-kernel.optimization = "zen4";
      core.impermanence = {
        wipeRootOnBoot = true;
        wipeHomeOnBoot = false;
      };

      applications.dev.mux.herdr-pair.pairs.sini = [ "theutz" ];

      # sini@bitstream <-> sini@cortex, authenticated by the xmsg CA (federation plan §6.7).
      applications.dev.ai.mcp.xmsg.federation.nodes.sini = { };
      # sini.collector is axon's Mission Control pod; cortex stays one of its sources and its
      # remote executor.
      applications.dev.ai.mcp.xmsg.federation.observedBy = [ "sini.collector" ];

      # Message bodies for Mission Control's Show message, kept 30 days (owner, 2026-12-06).
      applications.dev.ai.mcp.xmsg.messageBodies = {
        capture = true;
        retentionSecs = 30 * 24 * 3600;
      };
      # agent-quota@sini.cortex for xmsg-design's quota reader (xmsg-fei.6).
      applications.dev.ai.mcp.xmsg.agentQuotaService.enable = true;

      applications.dev.ai.mcp.hindsight.handoffRepos = [ "Documents/repos/sini/den-ag-design" ];
      applications.dev.security.ssh-agent-mux.siniFork = true;
      applications.dev.security.opkssh-client.siniFork = true;
    };
  };

  den.aspects.cortex = {
    includes = with den.aspects; [
      # The teams pilot's host side: its test Mission Control's secrets.
      applications.dev.ai.agents.xmsg-pilot-host
      # The key agents here use to reach patch's xmsg-ci user (xmsg-vm1y).
      services.ci.ssh-ci-user
      # A tailnet exit node beside uplink's, so roaming devices keep one through home.
      core.network.tailscale.exit-node
      # gen-status publishes from here or bitstream (docs/static-sites-to-garage.md).
      services.web.gen-status-publisher
      roles.default
      roles.workstation
      roles.gaming
      roles.dev
      roles.dev-gui
      roles.media
      roles.messaging
      roles.nix-builder

      hardware.cpu.amd
      hardware.gpu.amd
      hardware.gpu.nvidia-vfio
      # A workstation, but up around the clock: monitored like a server.
      services.monitoring.prometheus-exporter
      services.alloy
      hardware.performance
      hardware.vr-amd
      hardware.bigscreen-beyond

      # desktop.hyprland
      desktop.uwsm

      disk.zfs-disk-single
      core.boot.network-initrd

      virtualization.microvm-host
      virtualization.windows-vfio
      virtualization.podman

      services.storage.media-data-share

      applications.media.easyeffects

      applications.dev.mux.herdr-pair

    ];

    nixos = {
      # The cortex-cuda guest's own host key, copied (not symlinked: the guest
      # cannot follow a link into /run/agenix) into the dir shared to it.
      age.secrets.cortex-cuda-host-key = {
        rekeyFile = ./. + "/../../../.secrets/hosts/cortex-cuda/ssh_host_ed25519_key.age";
        path = "${cudaHostKey.hostKeyShare}/ssh_host_ed25519_key";
        symlink = false;
        mode = "0400";
      };
      boot = {
        kernelParams = [
          "amd_3d_vcache.x3d_mode=cache"
        ];

        extraModprobeConfig = ''
          options snd_usb_audio vid=0x1235 pid=0x8210 device_setup=1 quirk_flags=0x1
        '';
      };

      services.pipewire.wireplumber.extraConfig = {
        "10-disable-camera.conf" = {
          "wireplumber.profiles".main."monitor.libcamera" = "disabled";
        };

        "60-dac-priority" = {
          "monitor.alsa.rules" = [
            {
              matches = [
                {
                  "node.name" = "alsa_input.usb-Focusrite_Scarlett_2i2_USB_Y80HQQ415BC300-00.HiFi__Mic1__source";
                }
                {
                  "node.name" = "alsa_output.usb-Topping_D10-00.pro-output-0";
                }
              ];
              actions = {
                update-props = {
                  "priority.driver" = "3000";
                  "priority.session" = "3000";
                };
              };
            }
          ];
        };
      };

      home-manager.sharedModules = [
        {
          # wayland.windowManager.hyprland.settings = {
          #   debug = {
          #     full_cm_proto = true;
          #   };

          #   misc = {
          #     vfr = true;
          #     vrr = 3;
          #     disable_xdg_env_checks = true;
          #   };

          #   render = {
          #     direct_scanout = 1;
          #     cm_enabled = true;
          #     send_content_type = true;
          #     cm_fs_passthrough = 1;
          #     cm_auto_hdr = 2;
          #     expand_undersized_textures = false;
          #     cm_sdr_eotf = 0;
          #     non_shader_cm = 2;
          #   };

          #   general = {
          #     allow_tearing = true;
          #   };

          #   quirks = {
          #     prefer_hdr = 2;
          #   };

          #   monitorv2 = [
          #     {
          #       output = "DP-1";
          #       mode = "3840x2160@120.00";
          #       position = "0x0";
          #       scale = 1;
          #       bitdepth = 10;
          #     }
          #     {
          #       output = "DP-2";
          #       mode = "2560x1440@165.00";
          #       position = "-1440x0";
          #       scale = 1;
          #       vrr = true;
          #       transform = 1;
          #     }
          #     {
          #       output = "HDMI-A-1";
          #       mode = "2560x2880@60.00";
          #       position = "3840x0";
          #       scale = 1.33;
          #       vrr = false;
          #       bitdepth = 10;
          #     }
          #   ];
          # };
          xdg.configFile = {
            "easyeffects/autoload/output/alsa_output.usb-Topping_D10-00.pro-output-0.json".text =
              builtins.toJSON
                {
                  device = "alsa_output.usb-Topping_D10-00.pro-output-0";
                  device-description = "Created by Home Manager";
                  device-profile = "[Out] Headphones";
                  preset-name = "HD650-Harmon";
                };
            "easyeffects/autoload/output/bluez_output.38_8F_30_F0_D1_9D.1.json".text = builtins.toJSON {
              device = "bluez_output.38_8F_30_F0_D1_9D.1";
              device-description = "Created by Home Manager";
              device-profile = "headset-output";
              preset-name = "GalaxyBuds";
            };
          };
        }
      ];
    };

    sini = {
      includes = with den.aspects; [
        # applications.wayland.waybar
        # applications.wayland.swaync
        # applications.wayland.hypridle
        # applications.wayland.hyprland-split-monitors
        applications.media.spotify-player
        services.ai.genie-memory-loader
        services.ai.openai-tunnel
        # The teams v1 pilot runs here (xmsg-lywe.3).
        applications.dev.ai.agents.acp-adapters
        # The owner's teammates via xmsg-executor (xmsg-lywe.7).
        applications.dev.ai.agents.xmsg-executor
        # The teams pilot's isolated daemon and SAFE executor (xmsg-lywe.2).
        applications.dev.ai.agents.xmsg-pilot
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
