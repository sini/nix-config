{ lib, ... }:
{
  den.aspects.core.network.wireless = {
    nixos =
      {
        config,
        environment,
        ...
      }:
      let
        # Newer nixos-facter reports set unix_device_name to null and list unix_device_names.
        ifaceName =
          iface:
          if iface.unix_device_name or null != null then
            iface.unix_device_name
          else
            lib.head ((iface.unix_device_names or [ ]) ++ [ "" ]);

        wirelessInterface = lib.findFirst (
          iface: lib.hasPrefix "wl" (ifaceName iface) && iface ? driver_modules
        ) null config.facter.report.hardware.network_interface;

        hasWireless = wirelessInterface != null;
        interface = if hasWireless then ifaceName wirelessInterface else "";
      in
      lib.mkIf hasWireless {
        age.secrets.wpa-supplicant = {
          rekeyFile = environment.wirelessSecretsFile;
          owner = "wpa_supplicant";
        };

        boot.extraModprobeConfig = ''
          options iwlwifi power_save=1
          options iwlwifi power_level=1
          options iwlmvm power_scheme=3
        '';

        networking = {
          networkmanager.wifi.backend = "wpa_supplicant";

          wireless = {
            enable = true;
            userControlled = true;
            interfaces = [ interface ];
            secretsFile = config.age.secrets.wpa-supplicant.path;

            networks = lib.mkIf (environment.networks.default.wireless or null != null) {
              "${environment.networks.default.wireless.ssid}".pskRaw =
                environment.networks.default.wireless.pskRef;
            };
          };
        };
      };

    persist = {
      directories = [
        "/etc/wpa_supplicant"
        "/var/lib/iwd"
      ];
    };

    homeManager =
      { pkgs, ... }:
      {
        home.packages = [
          pkgs.impala
        ];
      };
  };
}
