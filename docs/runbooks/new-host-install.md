# Install a new NixOS host with nixos-anywhere

This takes a physical machine from blank disk to a fleet host: host file and
hardware facts, SSH host keys and disk key (age, on the YubiKey master), a
Tang-bound unlock token, then nixos-anywhere over SSH. After the first boot, the
disk key is rebound to the host's TPM2.

The tools are in the devshell: `nix-flake-provision-keys`, `nix-flake-install`,
`update-tang-disk-keys` (sources in `pkgs/by-name/`). They read two flake
outputs built from den host records (`modules/den/provisioning.nix`):

- `provisioning.hosts.<name>.address`: installable hosts and where to reach them
  (first IPv4, else the tailnet name);
- `provisioning.tangServers`: the Tang servers a new host's unlock token binds
  to (name → IPv4).

## Before you start

- **The master YubiKey** is plugged in: `age-plugin-yubikey -l` lists an
  `age1yubikey1…` recipient (the one in `modules/den/secrets-config.nix`).
- **The target** is booted into any Linux with root SSH from your machine (the
  NixOS installer ISO is simplest: `passwd` for root). Note its LAN IP, then
  install your agent's keys for root over a password login:

  ```sh
  ssh-add -L | ssh -o PubkeyAuthentication=no root@<target-ip> \
    'install -d -m700 ~/.ssh && cat >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys'
  ```

  As a non-root user, `sudo` the write into `/root/.ssh/authorized_keys`
  instead. Check with `ssh root@<target-ip> true` (no password prompt). Avoid
  `ssh-copy-id` here: it first offers every agent key, sshd (OpenSSH 9.8+)
  penalizes the failures, and the next connection is reset at
  `kex_exchange_identification`. If that happens, wait a minute and retry.

- **Tang:** at least two of `nix eval --json .#provisioning.tangServers` answer
  on port 7654 from the target's network. Tang only serves 10.0.0.0/8.
- **The repo** is on a fresh `main` with a clean tree apart from the new host's
  files. Don't push until step 4 passes.

## 1. Hardware facts

On the target:

```sh
nix run nixpkgs#nixos-facter -- -o facter.json
```

Copy it to `hosts/<name>/facter.json`. It gives the disk's by-id path, the CPU
and GPU, and the NIC names and drivers.

## 2. Host file

Create `modules/den/hosts/<name>.nix`, using the closest existing host as the
template (`eevee.nix` is a minimal workstation; `axon-03.nix` is a server). For
an encrypted ZFS root you need:

- `settings.disk.zfs-disk-single.device_id`: the by-id path from facter.json
  (`jq -r '.hardware.disk[].unix_device_names[]' hosts/<name>/facter.json | grep by-id`);
- `disk.zfs-disk-single` and `core.boot.network-initrd` in the includes
  (network-initrd unlocks the root with Tang at boot);
- networking: a static `ipv4` plus `mac`, or `dhcp = "yes"`.

**A Wi-Fi host** (eevee, blade) also takes `core.boot.wireless-initrd` (it
includes network-initrd and joins Wi-Fi in the initrd for the Tang unlock),
`core.network.manager` and `core.network.tailscale`:

- Declare the Wi-Fi interface (`networking.interfaces.wlo1.dhcp = "yes"`). On a
  NetworkManager host that gives it DHCP in the initrd only; NetworkManager
  keeps it after boot, and GNOME shows it. A declared wired port is
  systemd-networkd's, so GNOME shows it without controls.
- Set the card's initrd firmware, the highest API its driver loads:
  `settings.core.boot.wireless-initrd.firmware = [ "iwlwifi-9000-pu-b0-jf-b0-46.ucode.zst" ]`
  (9560), or `iwlwifi-so-a0-gf-a0-89.ucode.zst` (AX211).
  `journalctl -k | grep "loaded firmware"` on the live system names it.
- The first Wi-Fi join after the install is manual, once, in GNOME (it
  persists).

**Stage both files now, but don't commit them.** The flake only sees tracked
files, and the scripts need the host. But once the host is visible, every host's
evaluation reads its public key, so other builds fail until step 3 has run:

```sh
git add modules/den/hosts/<name>.nix hosts/<name>/facter.json
```

## 3. Keys and the disk password

```sh
nix-flake-provision-keys <name>
```

It prompts for the **disk encryption password**; press Enter to generate a
random one. Then it:

- generates the SSH host keys (ed25519, rsa) and encrypts them to the YubiKey:
  `.secrets/hosts/<name>/ssh_host_*_key.{age,pub}`;
- stores the disk password encrypted to the YubiKey: `root-disk-key.age`. This
  is the source of truth for the password;
- encrypts the password to the Tang servers (2-of-N) as `zroot-key.jwe`, which
  the initrd uses to unlock at boot;
- stages those files, runs `agenix generate` and `agenix rekey`, and commits
  `.secrets/` only. Your staged host files stay staged.

## 4. Build

```sh
nix-flake-build <name>
```

The host now evaluates. Fix anything here, before touching the machine. Then
commit the host files:

```sh
git commit -m "<name>: add host" -- modules/den/hosts/<name>.nix hosts/<name>/facter.json
```

## 5. Install (destroys the target disk)

```sh
nix-flake-install <name> <target-ip> --dry-run    # check the plan
nix-flake-install <name> <target-ip>
```

It decrypts the host keys and the disk password (YubiKey touch or PIN as
configured). It stages the keys at `/persist/etc/ssh` and the password at
`/tmp/secret.key` for disko, then runs nixos-anywhere: it kexecs into an
installer, partitions and formats with disko, installs and reboots.

- **A target reachable only over Wi-Fi** must already be booted into a NixOS
  installer, and installs with `--from-installer`: no kexec, just
  nixos-anywhere's disko, install and reboot phases. A kexec image only restores
  wired networking, so the install would drop off the network.
- **kexec image:** it uses the host's `kexecNixosConfigurations.<name>-kexec`
  when that exists, and otherwise nixos-anywhere's stock kexec image (logged).
  The stock image is fine for common NICs. `--no-kexec` forces it.
- `-i <key>` picks the SSH identity; `--no-reboot` stops before the reboot.

Push `main` once the install succeeds.

## 6. First boot

The initrd brings up the network and asks the Tang servers for the disk key.
With two of them reachable, it unlocks without a prompt. Otherwise the console
asks for the disk password (decrypt `root-disk-key.age` with
`age -d -i <(age-plugin-yubikey -i) .secrets/hosts/<name>/root-disk-key.age`).

Check: `ssh root@<target-ip>`, `systemctl --failed`, and that the host key
matches `.secrets/hosts/<name>/ssh_host_ed25519_key.pub`.

## 7. Bind the disk key to the TPM2

```sh
update-tang-disk-keys <name> --target <target-ip>    # LAN IP; drop --target once tailscale is up
```

This re-encrypts the password on the host as TPM2 **or** 2-of-N Tang, writes
`zroot-key.jwe` and commits it. Deploy once (`colmena apply --on <name>`) so the
initrd carries the new token. After that the host unlocks with its TPM alone,
and Tang covers a TPM reset or a firmware update.

## When something fails

- **`Host '<name>' not found`:** the host file isn't staged (step 2), or it
  doesn't evaluate: `nix eval --json .#provisioning.hosts`.
- **Other hosts fail with `…/<name>/ssh_host_ed25519_key.pub does not exist`:**
  the host is staged without its keys. Run step 3, or unstage it
  (`git reset -- modules/den/hosts/<name>.nix`).
- **`No Tang servers found`:** `provisioning.tangServers` is empty. A host
  serves Tang when it includes `services.security.tang` (through `roles.server`
  or `roles.unlock`).
- **disko stops with `mount: /mnt/boot: can't read superblock`:** the old disk
  had an ESP at the same offset. disko's `blkid` found the stale FAT, skipped
  `mkfs.vfat`, and couldn't mount the leftover. Zero it on the target, then
  rerun:
  `umount -R /mnt; zpool export zroot; dd if=/dev/zero of=/dev/<disk>p1 bs=1M count=32`.
- **The initrd finds no Wi-Fi card:** a facter.json from a newer nixos-facter
  lists the name only in `unix_device_names`. The aspects read either field
  (2026-12-26); an older checkout needs that fix.
- **The link negotiates 10 or 100 Mb/s while both ends advertise 1000baseT** (as
  `ethtool <nic>` shows): a damaged pair in the cable or jack. Gigabit needs all
  four. A new cable fixed eevee.
- **The JWE no longer matches the password** (the password was changed after the
  JWE was made): `nix-flake-provision-keys <name> --force-regenerate-jwe`.
