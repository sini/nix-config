{ den, ... }:
{
  den.hosts.x86_64-linux.eevee = {
    channel = "nixos-unstable";
    environment = "dev";
    system-owner = "sini";
    system-access-groups = [ "workstation-access" ];

    networking.interfaces.eno2 = {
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
      core.boot.network-initrd
    ];
  };
}
