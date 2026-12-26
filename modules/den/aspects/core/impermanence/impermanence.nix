{
  den,
  lib,
  inputs,
  ...
}:
{
  den.aspects.core.impermanence = {
    includes = [
      den.aspects.core.impermanence.persist-collector
      den.aspects.core.impermanence.persist-home-collector
      den.aspects.core.impermanence.migrate
      den.aspects.core.impermanence.orphans
      den.aspects.core.impermanence.btrfs
      den.aspects.core.impermanence.zfs
    ];

    settings = {
      wipeRootOnBoot = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Roll the root filesystem back to a pristine state on boot";
      };
      wipeHomeOnBoot = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Roll the home filesystem back to a pristine state on boot";
      };
    };

    # The static paths go through the pools like every aspect's, so the
    # persist/cache quirks carry the whole set (persist-collector.nix merges them).
    persist.files = [
      "/etc/machine-id"
      "/etc/zfs/zpool.cache"
      "/etc/adjtime"
      "/root/.bash_history"
      # Host key for systemd LoadCredentialEncrypted. Must persist so
      # blobs encrypted against it (e.g. libvirt's secrets-encryption-key
      # under the persisted /var/lib/libvirt) stay decryptable across boots.
      "/var/lib/systemd/credential.secret"
    ];
    cache.directories = [
      "/var/lib/nixos"
      "/var/tmp"
      "/srv"
    ];

    nixos =
      { config, utils, ... }:
      {
        imports = [
          inputs.impermanence.nixosModules.impermanence
        ];

        options.impermanence.ignorePaths = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          description = "Paths ignored by persistence diff tooling.";
        };

        config = {
          impermanence.ignorePaths = [
            "/etc/NIXOS"
            "/etc/.clean"
            "/etc/.updated"
            "/etc/.pwd.lock"
            "/var/.updated"
            "/etc/subgid"
            "/etc/subuid"
            "/etc/shadow"
            "/etc/group"
            "/etc/passwd"
            "/root/.nix-channels"
            "/var/lib/systemd/linger/"
            "/var/lib/systemd/random-seed"
            "/etc/fwupd/fwupd.conf"
            "/var/lib/tpm2-udev-trigger/hash.txt"
            "/etc/ssh/authorized_keys.d/"
          ];

          # Fix /var/lib and /var/lib/private permissions after impermanence creates them
          system.activationScripts."var-lib-private-perms" = {
            deps = [
              "persist-files"
              "createPersistentStorageDirs"
            ];
            text = ''
              mkdir -p /var/lib/private
              chown root:root /var/lib
              chmod 0755 /var/lib
              chown root:root /var/lib/private
              chmod 0700 /var/lib/private
            '';
          };

          # A persisted FILE is a oneshot unit whose ExecStop unmounts (or unlinks) the live
          # path. When a switch changes that unit (any impermanence or nixpkgs bump), it is
          # stopped and started: a writer that renames over the path in that gap (Claude Code
          # on ~/.claude.json, 2026-12-15 on bitstream) leaves a plain file, and the start then
          # refuses it ("A file already exists"). Switches leave live file binds alone; a new
          # definition takes effect at the next boot.
          systemd.services =
            lib.listToAttrs (
              map (e: {
                name = "persist-${utils.escapeSystemdPath "${e.store}${e.live}"}";
                value.restartIfChanged = false;
              }) (lib.filter (e: e.kind == "file") (import ./_entries.nix { inherit lib config; }))
            )
            // {
              # On a fresh host /persist has no systemd-creds host secret, so impermanence links
              # the live path to a missing file; systemd-creds refuses a symlinked secret
              # ("Too many levels of symbolic links") and nothing can create one, so libvirt's
              # secrets key never initializes (eevee, 2026-12-26). Seed the persisted file before
              # its bind unit runs; on a host that has it, the condition skips this.
              credential-secret-seed =
                let
                  secret = "/var/lib/systemd/credential.secret";
                  bind = "persist-${utils.escapeSystemdPath "/persist${secret}"}.service";
                in
                {
                  description = "Seed the persisted systemd-creds host secret on a fresh host";
                  wantedBy = [ bind ];
                  before = [ bind ];
                  unitConfig = {
                    DefaultDependencies = false;
                    RequiresMountsFor = "/persist";
                    ConditionPathExists = "!/persist${secret}";
                  };
                  serviceConfig.Type = "oneshot";
                  environment.SYSTEMD_CREDENTIAL_SECRET = "/persist${secret}";
                  script = ''
                    install -d -m 0755 /persist/var/lib/systemd
                    ${config.systemd.package}/bin/systemd-creds setup
                  '';
                };
            };

          environment.persistence = {
            "/cache" = {
              enable = true;
              persistentStoragePath = "/cache";
              hideMounts = true;
            };

            "/persist" = {
              enable = true;
              hideMounts = true;
            };
          };
        };
      };

    # Home Manager persistence
    homeManager = {
      home.persistence = {
        "/persist" = {
          directories = [
            "Desktop"
            "Documents"
            "Music"
            "Pictures"
            "Public"
            "Templates"
            "Videos"
            {
              directory = ".ssh";
              mode = "0700";
            }
            {
              directory = ".local/share/keyrings";
              mode = "0700";
            }
            # NSS certificate databases, read by every NSS-linked program.
            ".pki"
            ".local/share/pki"
            # Persistent= user timers' last-run stamps.
            ".local/share/systemd/timers"
          ];
        };

        "/cache" = {
          directories = [
            "Downloads"
            ".local/share/direnv"
            ".local/share/nix"
            ".cache"
          ];
        };
      };
    };
  };
}
