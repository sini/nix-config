# A fan curve for a liquidctl-driven cooler, run by a small service rather than the cooler's
# firmware or a GUI daemon: every `interval` seconds it reads the liquid temperature, maps it
# through `curve` (linear between points, flat beyond the ends) and sets that duty.
# For coolers whose firmware curve is unreliable (the H115i Platinum on 1.0.32 holds 75% at
# 27 C) and for headless hosts. Re-sending the duty every pass recovers a cooler that reset.
# Don't combine with hardware.coolercontrol: two controllers would fight over the device.
{ lib, ... }:
{
  den.aspects.hardware.liquidctl-fan-curve = {
    settings = {
      match = lib.mkOption {
        type = lib.types.str;
        example = "H115i";
        description = "liquidctl --match: a substring of the cooler's name.";
      };
      pumpMode = lib.mkOption {
        type = lib.types.enum [
          "quiet"
          "balanced"
          "extreme"
        ];
        default = "balanced";
        description = "Pump mode set at initialization.";
      };
      curve = lib.mkOption {
        type = lib.types.listOf (
          lib.types.submodule {
            options = {
              temp = lib.mkOption {
                type = lib.types.number;
                description = "Liquid temperature, degrees C.";
              };
              duty = lib.mkOption {
                type = lib.types.ints.between 0 100;
                description = "Fan duty, percent.";
              };
            };
          }
        );
        default = [
          {
            temp = 25;
            duty = 25;
          }
          {
            temp = 30;
            duty = 35;
          }
          {
            temp = 35;
            duty = 50;
          }
          {
            temp = 40;
            duty = 75;
          }
          {
            temp = 45;
            duty = 100;
          }
        ];
        description = "Fan duty by liquid temperature, in ascending temperature order.";
      };
      interval = lib.mkOption {
        type = lib.types.ints.positive;
        default = 5;
        description = "Seconds between readings.";
      };
    };

    nixos =
      {
        config,
        host,
        pkgs,
        ...
      }:
      let
        cfg = host.settings.hardware.liquidctl-fan-curve;
        points = lib.concatMapStringsSep " " (p: "${toString p.temp}:${toString p.duty}") cfg.curve;
        liquidctl = lib.getExe pkgs.liquidctl;
      in
      {
        assertions = [
          {
            assertion = !config.programs.coolercontrol.enable;
            message = "hardware.liquidctl-fan-curve and CoolerControl both drive the cooler; include one.";
          }
          {
            assertion = cfg.curve == lib.sortOn (p: p.temp) cfg.curve && cfg.curve != [ ];
            message = "hardware.liquidctl-fan-curve.curve must be non-empty, in ascending temperature order.";
          }
        ];

        environment.systemPackages = [ pkgs.liquidctl ];

        systemd.services.liquidctl-fan-curve = {
          description = "Fan curve for the ${cfg.match} cooler";
          wantedBy = [ "multi-user.target" ];
          path = [
            pkgs.jq
            pkgs.gawk
          ];
          serviceConfig = {
            Restart = "always";
            RestartSec = 5;
          };
          # A failed read or write exits; the restart re-initializes the cooler.
          script = ''
            set -euo pipefail
            ${liquidctl} --match ${lib.escapeShellArg cfg.match} initialize --pump-mode ${cfg.pumpMode} > /dev/null
            while true; do
              t=$(${liquidctl} --match ${lib.escapeShellArg cfg.match} status --json \
                | jq -er '.[0].status[] | select(.key == "Liquid temperature") | .value')
              d=$(awk -v t="$t" -v pts=${lib.escapeShellArg points} 'BEGIN {
                n = split(pts, p, " ")
                for (i = 1; i <= n; i++) { split(p[i], kv, ":"); T[i] = kv[1]; D[i] = kv[2] }
                if (t <= T[1]) { print D[1]; exit }
                if (t >= T[n]) { print D[n]; exit }
                for (i = 1; i < n; i++) if (t <= T[i + 1]) {
                  printf "%d\n", D[i] + (D[i + 1] - D[i]) * (t - T[i]) / (T[i + 1] - T[i]) + 0.5; exit
                }
              }')
              # A flat 5-point profile, not a fixed duty: the H115i's 1.0.32 firmware drops a
              # fixed duty on fan 2 (it stops) and misreads a sloped profile, but follows a
              # flat one on both fans. Under 60 C, liquidctl's critical temperature.
              ${liquidctl} --match ${lib.escapeShellArg cfg.match} set fan speed \
                25 "$d" 30 "$d" 35 "$d" 40 "$d" 45 "$d" > /dev/null
              sleep ${toString cfg.interval}
            done
          '';
        };

        # The cooler forgets its pump mode on suspend; restart to re-initialize it.
        powerManagement.resumeCommands = "systemctl restart liquidctl-fan-curve.service";
      };
  };
}
