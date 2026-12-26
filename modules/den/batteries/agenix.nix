# Agenix battery: imports agenix + agenix-rekey modules per host class,
# configures age.rekey from scope context, handles HM agenix wiring,
# and imports custom generators.
#
# Fires at host scope via den.schema.host.includes. Receives secretsConfig
# from fleet scope context (propagated through scope inheritance).
{
  den,
  inputs,
  rootPath,
  lib,
  ...
}:
let
  agenixGeneratorsModule = import ../aspects/secrets/_generators-module.nix;

  # agenix-rekey's apps hand these paths to rage as strings. A path inside the flake source
  # interpolates to a store path Nix never writes (the source is evaluated in place), so rage
  # finds no file; builtins.path copies each identity to a real store path.
  realizedMasterIdentities =
    secretsConfig:
    map (
      p:
      builtins.path {
        path = p;
        name = baseNameOf p;
      }
    ) secretsConfig.masterIdentities;

  # agenix ships nixos/darwin/homeManager modules only; there is no
  # droidModules. nix-on-droid has no system-level agenix integration, so the
  # droid branch skips the system agenix module and system age config, but still
  # imports the agenix homeManager modules into home-manager.sharedModules so the
  # bridged home-manager.config gains the `age` option (the per-user agenix
  # config emitted by agenixUserAspect rides there).
  agenixHostAspect =
    { host, secretsConfig, ... }:
    let
      # Only real (NixOS) impermanence relocates the host key under /persist; the
      # darwin impermanence branch is a dummy (no wipe, no /persist), so a darwin
      # host must read its identity from the plain /etc/ssh path. Without this
      # guard the darwin host got `/persist/etc/ssh/...`, which doesn't exist, so
      # system agenix had no identity to decrypt the per-user secrets with.
      hasImpermanence = host.hasAspect den.aspects.core.impermanence;
      persistPrefix = lib.optionalString (hasImpermanence && host.class == "nixos") "/persist";
    in
    {
      name = "agenix/${host.name}";
      ${host.class} =
        if host.class == "droid" then
          { }
        else
          { config, lib, ... }:
          {
            imports = [
              inputs.agenix."${host.class}Modules".default
              inputs.agenix-rekey."${host.class}Modules".default
              agenixGeneratorsModule
            ];

            age = {
              # Agenix decrypts before impermanence creates mounts
              identityPaths = [
                "${persistPrefix}/etc/ssh/ssh_host_ed25519_key"
              ];

              rekey = {
                masterIdentities = realizedMasterIdentities secretsConfig;
                storageMode = "local";
                hostPubkey = builtins.readFile host.public_key;
                generatedSecretsDir = host.secretPath + "/generated";
                localStorageDir = host.secretPath + "/rekeyed";
              };

              # Per-user identity secrets are emitted by agenixUserAspect at user scope
            };

            # Remove agenix directory before switching if it's a dir instead of link
            system.activationScripts = lib.mkIf (host.class == "nixos" && config.age.secrets != { }) {
              removeAgenixLink.text = "[[ ! -L /run/agenix ]] && [[ -d /run/agenix ]] && rm -rf /run/agenix";
              agenixNewGeneration.deps = [ "removeAgenixLink" ];
            };

            # Make secrets paths available as module arg
            _module.args.secrets = lib.mapAttrs (_: v: v.path) config.age.secrets;
          };
    };
  # At cluster scope, bridge age-secrets quirk data into the k8s-manifests
  # class. Den's wrapClassModule binds the age-secrets pipe data (post-
  # assemblePipes) into this function, which returns it as a nixidy module.
  # This mirrors how agenixHostAspect bridges agenix into the host's class.
  agenixClusterAspect = {
    name = "agenix/cluster";
    k8s-manifests =
      {
        age-secrets ? [ ],
        ...
      }:
      {
        imports = age-secrets;
      };
  };

  agenixUserAspect =
    {
      user,
      host,
      secretsConfig,
      ...
    }:
    {
      name = "agenix-identity/${user.name}@${host.name}";

      homeManagerModules =
        { inputs', ... }:
        [
          inputs'.agenix.homeManagerModules.default
          inputs'.agenix-rekey.homeManagerModules.default
          agenixGeneratorsModule
          (
            { config, lib, ... }:
            {
              _module.args.secrets = lib.mapAttrs (_: v: v.path) config.age.secrets;
            }
          )
        ];

      # agenix's module sets KeepAlive = { Crashed = false; SuccessfulExit = false; };
      # to launchd, Crashed = false restarts every non-crash exit, so the job re-decrypts
      # forever. Retry only on failure (e.g. the system identity not yet present at login).
      homeDarwin.launchd.agents.activate-agenix.config.KeepAlive = lib.mkForce {
        SuccessfulExit = false;
      };

      homeManager =
        { osConfig, ... }:
        let
          # On droid osConfig (nix-on-droid) has no `age` option; there is no
          # system identity secret and no provisioned host SSH key, so fall back
          # to the per-user agenix pubkey path. agenix-rekey reads hostPubkey
          # lazily (only when secrets actually need rekeying), so passing a path
          # that may not yet exist is safe for a secret-less tablet.
          hasOsAge = osConfig ? age;
          hasUserIdentity = hasOsAge && osConfig.age.secrets ? "user-identity-${user.name}";
          userPubkeyPath = rootPath + "/.secrets/users/${user.name}/id_agenix.pub";
        in
        {
          age = {
            identityPaths = lib.optionals hasUserIdentity [
              osConfig.age.secrets."user-identity-${user.name}".path
            ];

            rekey = {
              masterIdentities = realizedMasterIdentities secretsConfig;
              storageMode = "local";
              generatedSecretsDir = rootPath + "/.secrets/generated/${user.name}/${host.name}";
              localStorageDir = rootPath + "/.secrets/rekeyed/${user.name}/${host.name}";
              hostPubkey =
                if hasUserIdentity then
                  userPubkeyPath
                else if hasOsAge then
                  osConfig.age.rekey.hostPubkey
                else
                  userPubkeyPath;
            };
          };
        };
    };
in
{
  flake-file.inputs = {
    agenix = {
      url = "github:ryantm/agenix";
      inputs.home-manager.follows = "home-manager";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };

    agenix-rekey = {
      url = "github:sini/agenix-rekey/feat/settings";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };

    agenix-rekey-to-sops = {
      url = "github:sini/agenix-rekey-to-sops";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
      inputs.agenix-rekey.follows = "agenix-rekey";
    };
  };

  imports = [
    inputs.agenix-rekey.flakeModule
    inputs.agenix-rekey-to-sops.flakeModule
  ];

  # The per-user system identity secret lands on the host: an explicit delivery
  # (den 0.20 `receiver`), since a user's own host-class content stays with the user.
  # droid has no system agenix module (see agenixHostAspect note), so it is skipped.
  den.policies.agenix-user-identity =
    { user, host, ... }:
    lib.optional (host ? class && host.class != "droid") (
      den.lib.policy.provide {
        inherit (host) class;
        receiver = host;
        module = {
          age.secrets."user-identity-${user.name}" = {
            rekeyFile = rootPath + "/.secrets/users/${user.name}/id_agenix.age";
            owner = user.name;
            # macOS has no per-user primary group named after the user (it's
            # `staff`), so `chown <user>:<user>` fails as a unit and agenix
            # leaves the identity root-owned — unreadable by the user's
            # home-manager agenix, which then finds "no readable identities".
            # NixOS does create a same-named group, so keep that there.
            group = if host.class == "darwin" then "staff" else user.name;
            mode = "600";
            generator.script = "age-identity";
          };
        };
      }
    );

  den.schema.host.includes = [ agenixHostAspect ];
  den.schema.user.includes = [
    agenixUserAspect
    den.policies.agenix-user-identity
  ];
  den.schema.cluster.includes = [ agenixClusterAspect ];

  perSystem =
    {
      config,
      pkgs,
      system,
      ...
    }:
    {
      agenix-rekey = {
        # microvm guests are not nixosConfigurations outputs, but have their
        # own host keys and secrets: rekey them as "<parent>/<guest>" nodes.
        nixosConfigurations =
          inputs.self.outputs.nixosConfigurations
          // lib.concatMapAttrs (
            parent: cfg:
            lib.mapAttrs' (guest: vm: lib.nameValuePair "${parent}/${guest}" vm.config) (
              cfg.config.microvm.vms or { }
            )
          ) inputs.self.outputs.nixosConfigurations;
        darwinConfigurations = inputs.self.outputs.darwinConfigurations;
        collectHomeManagerConfigurations = true;
        extraConfigurations = inputs.self.nixidyEnvs.${system} or { };
      };

      devshells.default = {
        packages = [
          pkgs.age
          pkgs.age-plugin-yubikey
        ];
        commands = [
          {
            inherit (config.agenix-rekey-sops) package;
            help = "Edit, generate, rekey secrets, and generate SOPS files";
          }
        ];
        env = [
          {
            name = "AGENIX_REKEY_ADD_TO_GIT";
            value = "true";
          }
          {
            name = "SOPS_AGE_KEY_CMD";
            value = "age-plugin-yubikey -i";
          }
        ];
      };
    };
}
