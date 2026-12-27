{ den, ... }:
{
  den.hosts.x86_64-linux.eevee = {
    channel = "nixos-unstable";
    environment = "dev";
    system-owner = "sini";
    system-access-groups = [ "workstation-access" ];

    # wlo1 is NetworkManager's in stage 2 (GNOME's Wi-Fi); its DHCP here is for the initrd's
    # Tang unlock. eno2 is systemd-networkd's, in both, once it is wired.
    networking.interfaces = {
      wlo1.dhcp = "yes";
      eno2.dhcp = "yes";
    };

    settings = {
      disk.zfs-disk-single.device_id = "/dev/disk/by-id/nvme-Samsung_SSD_970_EVO_2TB_S464NB0KB11436F";
      hardware.liquidctl-fan-curve.match = "H115i";
      # sini's xmsg node here; its links to sini's other nodes are derived
      # (policies/xmsg.nix), authenticated by the xmsg CA.
      applications.dev.ai.mcp.xmsg.federation.nodes.sini = { };
      applications.dev.ai.mcp.xmsg.federation.observedBy = [ "sini.collector" ];
      # Mission Control's collector is on the LAN and eevee on the tailnet; cortex relays
      # between them, as for blade.
      applications.dev.ai.mcp.xmsg.federation.relayedBy = [ "sini.cortex" ];
      core.boot.wireless-initrd.firmware = [ "iwlwifi-9000-pu-b0-jf-b0-46.ucode.zst" ];
      core.impermanence = {
        wipeRootOnBoot = true;
        wipeHomeOnBoot = false;
      };
    };
  };

  den.aspects.eevee = {
    includes = with den.aspects; [
      roles.default
      roles.workstation
      roles.dev
      roles.dev-gui

      hardware.cpu.intel
      hardware.gpu.nvidia

      desktop.uwsm

      disk.zfs-disk-single
      # Unlocks the root with Tang over Wi-Fi (it includes core.boot.network-initrd).
      core.boot.wireless-initrd
      core.network.manager
      core.network.tailscale
      # The Corsair H115i Platinum runs its pump and fans at full speed until software sets
      # them (iCUE did on Windows), and its 1.0.32 firmware doesn't follow a stored curve
      # (it held 75% at 27 C), so a liquidctl loop runs the curve (the headless path;
      # CoolerControl is the workstation path once its config is declarative).
      hardware.liquidctl-fan-curve
    ];

    # roles.workstation includes CoolerControl; it and the liquidctl loop would both drive
    # the cooler.
    excludes = with den.aspects; [ hardware.coolercontrol ];

    nixos.boot = {
      # The board's Nuvoton NCT6798D: fan and voltage readings (no kernel option needed).
      kernelModules = [ "nct6775" ];
      # A memtest86+ boot entry, for the years-long random hard resets (RAM at stock 2133).
      loader.systemd-boot.memtest86.enable = true;
    };
  };
}
