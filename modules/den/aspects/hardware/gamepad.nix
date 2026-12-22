{
  den.aspects.hardware.gamepad = {
    nixos =
      { pkgs, config, ... }:
      {
        hardware = {
          uinput.enable = true;
          # TODO: re-enable once xone builds on Linux 7.4 (0.5.8 calls snd_card_free_on_error,
          # which 7.4 removed; 2026-12-21).
          # xone.enable = true;
          xpadneo.enable = true;
        };

        boot = {
          extraModulePackages = [
            config.boot.kernelPackages.xpadneo
          ];
          extraModprobeConfig = ''
            options bluetooth disable_ertm=Y
          '';
          kernelModules = [
            "hid_microsoft"
          ];
        };

        services.udev.packages = [
          pkgs.game-devices-udev-rules
        ];
      };
  };
}
