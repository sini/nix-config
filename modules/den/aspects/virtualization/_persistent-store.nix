# Helpers for microvm-guests.nix: a persistent-store guest's guest-side module and host-side
# units, the host-wide store sweep, and the verdict units the timer-driven ones report
# through. docs/microvm-persistent-store.md.
{ lib }:
rec {
  # The host's permanent GC roots for persistent-store guests, one directory per guest.
  rootsDir = "/nix/var/nix/gcroots/microvm-store";

  # The host daemon, reached from a guest over AF_VSOCK (§2.2).
  lowerPort = "5119";
  hostDaemonSocket = "/nix/var/nix/daemon-socket/socket";

  # The exchange share: a small virtiofs share of the host's /var/lib/microvms/<guest>/exchange,
  # only to carry files between guest and host; the export is written there (§2.3).
  exchangeMount = "/run/microvm-exchange";
  exportName = "store-roots";

  # virtio-blk carries at most 20 bytes of serial (VIRTIO_BLK_ID_BYTES); a longer one is
  # cut, and the guest's /dev/disk/by-id/virtio-<serial> mount would never appear (§2.10).
  serialOk = s: lib.stringLength s <= 20;

  # Runners that attach vhost-vsock, so a CID-2 connection reaches the host (§2.1).
  vsockHypervisors = [
    "qemu"
    "kvmtool"
    "alioth"
    "crosvm"
  ];

  # §2.1-§2.3, §2.5, §2.6: merged into microvm.vms.<name>.config.
  guestModule =
    {
      name,
      rwStore,
      roStore,
      image,
      size,
      maxExportPaths,
    }:
    {
      config,
      pkgs,
      ...
    }:
    let
      nix = config.nix.package;
      lowerSocket = "/run/nix-lower/socket";
      lowerUrl = "unix://${lowerSocket}?real=${roStore}";
      # After paths leave the upper layer (GC, boot reconcile), overlayfs must forget its cached
      # entries for them. `mount -o remount` can't do that any more: util-linux passes the
      # existing options through the new mount API, and overlayfs refuses any reconfigure
      # carrying them ("No changes allowed in reconfigure", exit 32), so every GC on a
      # persistent-store guest freed nothing (uplink-dev, 2026-12-16). Dropping the dentry and
      # inode caches does the forgetting without touching the mount or its read-only top bind.
      remountHook = pkgs.writeShellScript "nix-store-remount" ''
        set -eu
        ${pkgs.coreutils}/bin/sync
        echo 2 > /proc/sys/vm/drop_caches
      '';
      storeConf = "nix-daemon/store.conf";
      prog = pkgs.writers.writePython3Bin "nix-persistent-store" {
        flakeIgnore = [
          "E501"
          "E203"
        ];
      } (builtins.readFile ./_store-guest.py);
      args = lib.escapeShellArgs [
        "--store-dir"
        builtins.storeDir
        "--state-dir"
        "/nix/var/nix"
        "--upper"
        "${rwStore}/store"
        "--ro"
        roStore
        "--lower"
        lowerUrl
        "--remount-hook"
        remountHook
        "--counters"
        "/nix/var/nix/reconcile"
        "--out"
        "${exchangeMount}/${exportName}"
        "--max-paths"
        (toString maxExportPaths)
      ];
      v = verdicts {
        inherit pkgs;
        systemd = config.systemd.package;
      };
      export = v "nix-store-roots-export";
      reconcile = v "nix-store-reconcile";
      gib = n: n * 1024 * 1024 * 1024;
    in
    {
      assertions = [
        {
          assertion = lib.elem config.microvm.hypervisor vsockHypervisors;
          message = "${name}: microvm.persistentStore needs a hypervisor that attaches vhost-vsock (${lib.concatStringsSep ", " vsockHypervisors}), not ${config.microvm.hypervisor}";
        }
      ];

      # One volume: the overlay's upper and work dirs, and /nix/var/nix (§2.1).
      microvm.volumes = [
        {
          inherit image size;
          mountPoint = rwStore;
          fsType = "ext4";
        }
      ];
      # The host's database holds the system closure, rooted by its `current` runner link.
      microvm.registerClosure = false;
      fileSystems."/nix/var/nix" = {
        device = "${rwStore}/var/nix";
        fsType = "none";
        options = [ "bind" ];
        neededForBoot = true;
        depends = [ rwStore ];
      };
      # The bind's source, made in the initrd (nixpkgs' overlayfs.nix pattern); builds/ is
      # emptied first, so build dirs stay boot-only as on the tmpfs root.
      boot.initrd.systemd.services.rw-sysroot-nix-var-nix = {
        requiredBy = [ "sysroot-nix-var-nix.mount" ];
        before = [ "sysroot-nix-var-nix.mount" ];
        unitConfig = {
          DefaultDependencies = false;
          RequiresMountsFor = "/sysroot${rwStore}";
        };
        serviceConfig = {
          Type = "oneshot";
          ExecStart = [
            "${pkgs.coreutils}/bin/rm -rf /sysroot${rwStore}/var/nix/builds"
            "${pkgs.coreutils}/bin/mkdir -p -m 0755 /sysroot${rwStore}/var/nix"
          ];
        };
      };

      # Only the daemon opens the local-overlay store; every client, root included, goes
      # through it. The URL is in a file, so systemd's % specifiers never see it, and in a
      # user conf file, which loads after /etc/nix/nix.conf and so wins (§2.1).
      nix.settings = {
        store = lib.mkForce "daemon";
        experimental-features = [ "local-overlay-store" ];
        # A guest GC first syncs a row per host store entry (§2.5).
        min-free = lib.mkForce (gib 8);
        max-free = lib.mkForce (gib 24);
        # nix-store-dentry-drop runs 5 to 35 s after a registration; a build that starts
        # sooner can hit the stale entry (measured 2026-12-30: input registered at
        # 01:55:23, sandbox setup ENOENT at :28). Nix runs this hook as root right before it
        # looks up the inputs. Its stdout is parsed and a failure fails the build.
        pre-build-hook = "${pkgs.writeShellScript "nix-dentry-drop-before-build" ''
          echo 2 > /proc/sys/vm/drop_caches || true
        ''}";
      };
      # Off the host's 05:00 GC.
      nix.gc.dates = lib.mkForce "03:00";
      environment.etc.${storeConf}.text =
        "store = local-overlay://?lower-store=${lib.escapeURL lowerUrl}"
        + "&upper-layer=${rwStore}/store&check-mount=false&remount-hook=${remountHook}\n";
      # The lower store: the host daemon over vsock (§2.2).
      systemd.sockets.nix-lower = {
        wantedBy = [ "sockets.target" ];
        listenStreams = [ lowerSocket ];
        socketConfig = {
          SocketMode = "0600";
          Accept = true;
        };
      };
      systemd.services = {
        nix-daemon = {
          environment.NIX_USER_CONF_FILES = "/etc/${storeConf}";
          restartTriggers = [ config.environment.etc.${storeConf}.source ];
          requires = [ "nix-lower.socket" ];
          after = [ "nix-lower.socket" ];
        };
        "nix-lower@" = {
          description = "Host nix-daemon over vsock";
          serviceConfig = {
            ExecStart = "${pkgs.socat}/bin/socat STDIO VSOCK-CONNECT:2:${lowerPort}";
            StandardInput = "socket";
            StandardOutput = "socket";
            StandardError = "journal";
          };
        };
        # §2.3: the host-side closure of the guest's roots and upper paths, for the host
        # to keep as GC roots.
        nix-store-roots-export = export.work // {
          description = "Export the host paths this guest depends on";
          path = [ nix ];
          wants = [ "nix-daemon.socket" ];
          after = [ "nix-daemon.socket" ];
          unitConfig.RequiresMountsFor = [
            exchangeMount
            rwStore
          ];
          serviceConfig = {
            Type = "oneshot";
            TimeoutStartSec = "5min";
            ExecStart = "${prog}/bin/nix-persistent-store export ${args}";
          };
        };
        # §2.6: repair what the guest depends on, give up on what no substituter has, drop
        # stale rows.
        nix-store-reconcile = reconcile.work // {
          description = "Repair the paths this guest depends on and drop stale rows";
          path = [ nix ];
          wants = [ "nix-daemon.socket" ];
          after = [ "nix-daemon.socket" ];
          unitConfig.RequiresMountsFor = [ rwStore ];
          serviceConfig = {
            Type = "oneshot";
            TimeoutStartSec = "6h";
            ExecStart = "${prog}/bin/nix-persistent-store reconcile ${args}";
          };
        };
      }
      // export.units
      // reconcile.units
      // {
        # docs/microvm-lower-store-staleness.md: OverlayFS caches a negative dentry for
        # a lookup into a lower path the host is still writing, and never revalidates it
        # (measured 2026-11-20: `bin/ci` ENOENT in the overlay 60 s after the host wrote
        # it). A registration is when a lower path becomes the guest's, so drop the
        # dentry cache (level 2, not the page cache) right after one. The wait lets the
        # registration finish; the hold makes a burst cost one drop.
        nix-store-dentry-drop = {
          description = "Drop stale overlay dentries after the guest registers store paths";
          serviceConfig = {
            Type = "oneshot";
            ExecStart = "${pkgs.writeShellScript "nix-store-dentry-drop" ''
              sleep 5
              echo 2 > /proc/sys/vm/drop_caches
              sleep 25
            ''}";
          };
        };
      };
      systemd.paths.nix-store-dentry-drop = {
        wantedBy = [ "paths.target" ];
        # The database and its WAL change on every registration.
        pathConfig.PathChanged = [
          "/nix/var/nix/db/db.sqlite"
          "/nix/var/nix/db/db.sqlite-wal"
        ];
      };
      systemd.timers = {
        nix-store-roots-export = {
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnBootSec = "1min";
            OnUnitActiveSec = "1min";
          };
        };
        # The boot delay lets the network come up: wait-online is off fleet-wide.
        nix-store-reconcile = {
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnBootSec = "5min";
            OnUnitInactiveSec = "15min";
          };
        };
      };
    };

  # §2.2: one listener per host with a persistent-store guest.
  hostListener =
    { systemd }:
    {
      boot.kernelModules = [ "vhost_vsock" ];
      systemd.sockets.microvm-nix-lower = {
        wantedBy = [ "sockets.target" ];
        listenStreams = [ "vsock::${lowerPort}" ];
      };
      # The host daemon sees an untrusted user.
      systemd.services.microvm-nix-lower = {
        description = "Host nix-daemon for persistent-store guests, over vsock";
        requires = [ "microvm-nix-lower.socket" ];
        after = [ "microvm-nix-lower.socket" ];
        serviceConfig = {
          ExecStart = "${systemd}/lib/systemd/systemd-socket-proxyd ${hostDaemonSocket}";
          DynamicUser = true;
        };
      };
    };

  # §2.4, §2.8: per persistent-store guest, on its host.
  hostUnits =
    {
      pkgs,
      systemd,
      name,
      image,
      size,
      exchangeDir,
      maxExportPaths,
    }:
    let
      unit = "microvm-store-roots@${name}";
      v = verdicts { inherit pkgs systemd; } unit;
      prog = pkgs.writers.writePython3Bin "microvm-store-roots-import" { flakeIgnore = [ "E501" ]; } (
        builtins.readFile ./_store-roots-import.py
      );
      # microvm.nix creates a volume only when its image is missing, so a raised `size`
      # grows the image here; it never shrinks (an `epoch` bump does that).
      grow = pkgs.writeShellApplication {
        name = "microvm-store-grow-${name}";
        runtimeInputs = [
          pkgs.coreutils
          pkgs.e2fsprogs
        ];
        text = ''
          img=${lib.escapeShellArg image}
          [ -e "$img" ] || exit 0
          [ "$(stat -c %s "$img")" -lt ${toString (size * 1024 * 1024)} ] || exit 0
          truncate -s '>${toString size}M' "$img"
          e2fsck -fp "$img" || [ "$?" -le 1 ]
          resize2fs "$img"
        '';
      };
    in
    {
      services = {
        "microvm@${name}" = {
          wants = [ "microvm-nix-lower.socket" ];
          after = [ "microvm-nix-lower.socket" ];
          # An epoch bump restarts the guest onto the new image before the sweep runs.
          restartTriggers = [ image ];
          serviceConfig.ExecStartPre = [ "${grow}/bin/microvm-store-grow-${name}" ];
        };
        ${unit} = v.work // {
          description = "Apply ${name}'s store export as host GC roots";
          # A rejected export fails the run; the next trigger must still retry (measured
          # 2026-11-10: rapid rewrites hit the default start limit).
          unitConfig.StartLimitIntervalSec = 0;
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = false;
            # Waits on the host GC lock; a long GC delays the import, never fails it.
            TimeoutStartSec = "infinity";
            ExecStart = "${prog}/bin/microvm-store-roots-import ${
              lib.escapeShellArgs [
                "--guest"
                name
                "--exchange-dir"
                exchangeDir
                "--roots-dir"
                rootsDir
                "--store-dir"
                builtins.storeDir
                "--gc-lock"
                "/nix/var/nix/gc.lock"
                "--max-paths"
                (toString maxExportPaths)
              ]
            }";
          };
        };
        nix-gc = {
          wants = [ "${unit}.service" ];
          after = [ "${unit}.service" ];
        };
      }
      // v.units;
      paths.${unit} = {
        wantedBy = [ "paths.target" ];
        pathConfig.PathChanged = "${exchangeDir}/${exportName}";
        # Rapid export rewrites must never disable the trigger (measured 2026-11-10: the
        # default start limit failed this unit with unit-start-limit-hit). The 15-minute timer
        # stays the backstop either way.
        unitConfig.StartLimitIntervalSec = 0;
      };
      timers.${unit} = {
        wantedBy = [ "timers.target" ];
        timerConfig.OnCalendar = "*:0/15";
      };
    };

  # §2.10: the host program behind the state-zvol units and the sweep's zvol step.
  zvolProg =
    pkgs:
    pkgs.writers.writePython3Bin "microvm-state-zvol" {
      flakeIgnore = [
        "E501"
        "E203"
      ];
    } (
      builtins.readFile ./_state-zvol.py
    );

  # §2.10: per zvol-backend guest, on its host. `volumes`: [{ zvol (name under parent), size
  # (MiB), stateDir }]. Both units run at every guest start (RemainAfterExit = no) and never
  # on a switch, which would take the running guest down.
  stateZvolUnits =
    {
      pkgs,
      zfs,
      systemd,
      name,
      parent,
      volumes,
    }:
    let
      prog = "${zvolProg pkgs}/bin/microvm-state-zvol";
      vols =
        f:
        lib.concatMap (v: [
          "--vol"
          "${v.zvol}=${f v}"
        ]) volumes;
      common = {
        requiredBy = [ "microvm@${name}.service" ];
        before = [ "microvm@${name}.service" ];
        restartIfChanged = false;
        path = [
          zfs
          systemd
          pkgs.coreutils
          pkgs.util-linux
        ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = false;
        };
      };
    in
    {
      "microvm-state-volumes@${name}" = lib.recursiveUpdate common {
        description = "Create, format and grow ${name}'s state zvols";
        after = [
          "zfs-import-${lib.head (lib.splitString "/" parent)}.service"
          "zfs-volumes.target"
        ];
        path = common.path ++ [ pkgs.e2fsprogs ];
        # Past the default 90 s: a settle, a 60 s link wait and a mkfs per volume. A kill
        # mid-format is recovered by the next start (formatted=pending).
        serviceConfig.TimeoutStartSec = "10min";
        serviceConfig.ExecStart = "${prog} volumes ${
          lib.escapeShellArgs (
            [
              "--parent"
              parent
            ]
            ++ vols (v: toString v.size)
          )
        }";
      };
      "microvm-state-migrate@${name}" = lib.recursiveUpdate common {
        description = "Move ${name}'s state directories onto its zvols (one-way)";
        requires = [ "microvm-state-volumes@${name}.service" ];
        after = [ "microvm-state-volumes@${name}.service" ];
        path = common.path ++ [
          pkgs.psmisc
          pkgs.rsync
        ];
        serviceConfig = {
          # The first copy (16 GiB, 2.17M inodes) runs inside the guest's start.
          TimeoutStartSec = "infinity";
          # A killed copy cannot leave its mount in the host namespace.
          PrivateMounts = true;
          ExecStart = "${prog} migrate ${
            lib.escapeShellArgs (
              [
                "--parent"
                parent
              ]
              ++ vols (v: v.stateDir)
            )
          }";
        };
      };
    };

  # §2.10: refuse a virtiofs start over a tombstoned state directory, as a failed unit the
  # fleet's alert sees (virtiofsd itself only loops in activating). `stateDirs` is empty on
  # the zvol backend, where the unit passes.
  guardUnit =
    {
      pkgs,
      name,
      stateDirs,
    }:
    {
      "microvm-state-guard@${name}" = {
        description = "Refuse ${name}'s virtiofs state once it moved to zvols";
        requiredBy = [ "microvm-virtiofsd@${name}.service" ];
        before = [ "microvm-virtiofsd@${name}.service" ];
        restartIfChanged = false;
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${zvolProg pkgs}/bin/microvm-state-zvol guard ${
            lib.escapeShellArgs (
              lib.concatMap (d: [
                "--state-dir"
                d
              ]) stateDirs
            )
          }";
        };
      };
    };

  # A failing oneshot that outlives a retry (§2.8): `unit`'s OnFailure= starts
  # <unit>-verdict, which stays failed, so NodeSystemdServiceFailed keeps firing while a
  # retry is still activating; OnSuccess= starts <unit>-verdict-clear, which resets it.
  # An instance name (`a@b`) keeps the instance: a-verdict@b.
  verdicts =
    { pkgs, systemd }:
    unit:
    let
      at = lib.splitString "@" unit;
      named = s: if lib.length at == 2 then "${lib.head at}-${s}@${lib.last at}" else "${unit}-${s}";
    in
    {
      work = {
        onFailure = [ "${named "verdict"}.service" ];
        onSuccess = [ "${named "verdict-clear"}.service" ];
      };
      units = {
        ${named "verdict"} = {
          description = "${unit} failed (cleared by its next success)";
          serviceConfig = {
            Type = "oneshot";
            ExecStart = "${pkgs.coreutils}/bin/false";
          };
        };
        ${named "verdict-clear"} = {
          description = "${unit} succeeded";
          serviceConfig = {
            Type = "oneshot";
            # A verdict that never failed is not loaded; that is not an error.
            ExecStart = "-${systemd}/bin/systemctl reset-failed ${named "verdict"}.service";
          };
        };
      };
    };

  # §2.4: delete every image under scratchRoot and every root set under rootsDir that the
  # keep-set does not name. Runs at boot and on every keep-set change (RemainAfterExit, so
  # switch-to-configuration restarts it), after every guest so an image a guest restart
  # replaced is no longer open; and daily, so a removed guest that stopped since is cleaned
  # without a reboot.
  sweep =
    {
      pkgs,
      systemd,
      scratchRoot,
      keepImages,
      keepRoots,
      configured,
      # §2.10, null on a host without a zvol parent: { parent, zfs, guests (zvol backend),
      # destroy, drops ([{ guest, backend, zvols, paths }], one per dropPreZvolBackup) }.
      zvol ? null,
    }:
    let
      prog = pkgs.writers.writePython3Bin "microvm-store-sweep" { flakeIgnore = [ "E501" ]; } (
        builtins.readFile ./_store-sweep.py
      );
      keepSet = {
        images = keepImages;
        roots = keepRoots;
        inherit configured;
      }
      // lib.optionalAttrs (zvol != null) { zvol = removeAttrs zvol [ "zfs" ]; };
      args = lib.escapeShellArgs (
        [
          "--scratch-root"
          scratchRoot
          "--roots-dir"
          rootsDir
        ]
        ++ lib.concatMap (i: [
          "--keep-image"
          i
        ]) keepImages
        ++ lib.concatMap (r: [
          "--keep-roots"
          r
        ]) keepRoots
        ++ lib.concatMap (c: [
          "--configured"
          c
        ]) configured
      );
      zvolArgs = lib.escapeShellArgs (
        [
          "--parent"
          zvol.parent
        ]
        ++ lib.concatMap (g: [
          "--zvol-guest"
          g
        ]) zvol.guests
        ++ lib.concatMap (c: [
          "--configured"
          c
        ]) configured
        ++ lib.concatMap (d: [
          "--destroy"
          d
        ]) zvol.destroy
        ++ lib.concatMap (d: [
          "--drop-backup"
          (builtins.toJSON d)
        ]) zvol.drops
      );
      unit = {
        description = "Delete microvm images and root sets the configuration no longer names";
        path = [
          systemd
        ]
        ++ lib.optionals (zvol != null) [
          zvol.zfs
          pkgs.psmisc
        ];
        serviceConfig = {
          Type = "oneshot";
          # The zvol step runs last; it fails while a leaked zvol remains (§2.10).
          ExecStart = [
            "${prog}/bin/microvm-store-sweep ${args}"
          ]
          ++ lib.optional (zvol != null) "${zvolProg pkgs}/bin/microvm-state-zvol sweep ${zvolArgs}";
        };
      };
      periodic = verdicts { inherit pkgs systemd; } "microvm-store-sweep-periodic";
    in
    {
      services = {
        microvm-store-sweep = lib.recursiveUpdate unit {
          wantedBy = [ "multi-user.target" ];
          after = map (n: "microvm@${n}.service") configured;
          restartTriggers = [ (builtins.toJSON keepSet) ];
          serviceConfig.RemainAfterExit = true;
        };
        microvm-store-sweep-periodic = unit // periodic.work;
      }
      // periodic.units;
      timers.microvm-store-sweep-periodic = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = "daily";
          Persistent = true;
        };
      };
    };
}
