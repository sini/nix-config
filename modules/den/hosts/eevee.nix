{ den, ... }:
{
  den.hosts.x86_64-linux.eevee = {
    channel = "nixos-unstable";
    environment = "dev";
    system-owner = "sini";
    system-access-groups = [ "workstation-access" ];

    # On wireless for now, like blade; eno2 (e1000e) once it is wired.
    networking.interfaces.wlo1 = {
      dhcp = "yes";
    };

    settings = {
      disk.zfs-disk-single.device_id = "/dev/disk/by-id/nvme-Samsung_SSD_970_EVO_2TB_S464NB0KB11436F";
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
    ];
  };
}
