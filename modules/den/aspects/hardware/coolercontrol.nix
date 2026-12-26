{ den, ... }:
{
  den.aspects.hardware.coolercontrol = {
    nixos =
      {
        pkgs,
        lib,
        host,
        ...
      }:
      let
        isLaptop = host.hasAspect den.aspects.hardware.laptop;
      in
      {
        environment.systemPackages = lib.optionals (!isLaptop) [ pkgs.liquidctl ];

        programs.coolercontrol.enable = !isLaptop;
      };

    # The daemon's device settings and profiles (the curves); / is wiped at boot.
    persist.directories = [ "/etc/coolercontrol" ];

    persistHome.directories = [
      ".config/org.coolercontrol.CoolerControl"
      ".local/share/org.coolercontrol.CoolerControl"
    ];
  };
}
