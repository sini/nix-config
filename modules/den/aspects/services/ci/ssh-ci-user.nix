# A dedicated unprivileged SSH user on a macOS host for agents' direct Darwin checks
# (owner, 2026-12-22, xmsg-vm1y: run xmsg's CI from its flake devShell at an exact commit,
# without a GitHub round trip). Agents on the key host (cortex) reach it with their own key.
#
#   - `xmsg-ci`: no admin, no sudo; the owner's 0750 home, keychain, SSH keys and agent state
#     are out of reach; Nix through the daemon as an ordinary user (`allowed-users = *`);
#   - every login runs through a wrapper: commands only (no shell, no pty, no forwarding, via
#     `restrict`), at Nice 10 (not Background QoS, which throttles its network), in a work
#     directory on the runners' quota volume;
#   - the key pair is an agenix secret on the key host, readable by the owner's user there.
{ self, lib, ... }:
let
  keyFile = self + "/.secrets/users/xmsg-ci/id_ed25519.age";
  pubFile = self + "/.secrets/users/xmsg-ci/id_ed25519.pub";
in
{
  den.aspects.services.ci.ssh-ci-user = {
    nixos =
      { host, ... }:
      {
        age.secrets.xmsg-ci-ssh-key = {
          rekeyFile = keyFile;
          generator.script = "shared-ssh-key";
          owner = host.system-owner;
          mode = "400";
        };
      };

    darwin =
      { pkgs, ... }:
      let
        user = "xmsg-ci";
        uid = 534;
        home = "/var/lib/${user}";
        workDir = "/Volumes/GHRunner/${user}";
        shell = pkgs.writeShellScript "xmsg-ci-command" ''
          if [ -z "''${SSH_ORIGINAL_COMMAND:-}" ]; then
            echo "xmsg-ci: commands only (ssh ${user}@<host> '<command>')" >&2
            exit 1
          fi
          export PATH=/run/current-system/sw/bin:/nix/var/nix/profiles/default/bin:/usr/bin:/bin:/usr/sbin:/sbin
          export HOME=${home}
          cd ${workDir}
          exec /usr/bin/nice -n 10 /bin/bash -c "$SSH_ORIGINAL_COMMAND"
        '';
      in
      lib.mkIf (builtins.pathExists pubFile) {
        users.knownUsers = [ user ];
        users.knownGroups = [ user ];
        users.groups.${user}.gid = uid;
        users.users.${user} = {
          inherit uid home;
          gid = uid;
          createHome = true;
          shell = "/bin/bash";
          description = "xmsg CI (agents' direct Darwin checks)";
          openssh.authorizedKeys.keys = [
            ''command="${shell}",restrict ${lib.removeSuffix "\n" (builtins.readFile pubFile)}''
          ];
        };

        # The work directory beside the runners' on the GHRunner quota volume (created by the
        # runner aspect); this aspect only adds its own directory.
        system.activationScripts.postActivation.text = lib.mkAfter ''
          if [ -d /Volumes/GHRunner ]; then
            mkdir -p ${workDir}
            chown ${user}:${user} ${workDir}
            chmod 0750 ${workDir}
          fi
        '';
      };
  };
}
