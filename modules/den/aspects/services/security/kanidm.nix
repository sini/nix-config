{
  den,
  lib,
  config,
  self,
  ...
}:
let
  serviceDomains = [ "kanidm" ];
  inherit (lib)
    filterAttrs
    mapAttrs
    mapAttrs'
    nameValuePair
    elem
    unique
    optionalAttrs
    ;

  groups = config.den.groups;
  clusters = config.den.clusters or { };
  registry = config.den.users.registry;

  # Groups by label for provisioning classification
  groupsWithLabel = label: filterAttrs (_: g: elem label (g.labels or [ ])) groups;

  # Users who belong to any group carrying the target label
  usersWithLabel =
    label:
    let
      labelGroupNames = builtins.attrNames (groupsWithLabel label);
    in
    filterAttrs (_: user: builtins.any (g: elem g labelGroupNames) (user.groups or [ ])) registry;

  # Users provisioned as kanidm persons (have oauth-grant or user-role groups)
  kanidmUsers =
    let
      oauthUsers = usersWithLabel "oauth-grant";
      roleUsers = usersWithLabel "user-role";
    in
    oauthUsers // roleUsers;

  # All group names a user belongs to that carry one of the target labels
  getUserGroups =
    user:
    let
      oauthGroupNames = builtins.attrNames (groupsWithLabel "oauth-grant");
      roleGroupNames = builtins.attrNames (groupsWithLabel "user-role");
      relevant = unique (oauthGroupNames ++ roleGroupNames);
    in
    builtins.filter (g: elem g relevant) (user.groups or [ ]);

  # ---- POSIX extra JSON (kanidm-provision fork features) ----

  posixGroups = groupsWithLabel "posix";
  # gidNumber is left to kanidm: it only accepts 1000-60000 and up, and these
  # mirror system groups (wheel, audio, ...) that no host resolves via kanidm.
  extraGroupsJson = mapAttrs (_: _: { enableUnix = true; }) posixGroups;

  unixUsers = filterAttrs (_: u: u.system.enableUnixAccount or false) kanidmUsers;
  extraPersonsJson = mapAttrs (
    _username: user:
    {
      enableUnix = true;
      loginShell = "/run/current-system/sw/bin/zsh";
    }
    // optionalAttrs (user.system.uid != null) { gidNumber = user.system.uid; }
    // optionalAttrs (user.identity.sshKeys != [ ]) {
      sshPublicKeys = map (k: { inherit (k) tag key; }) user.identity.sshKeys;
    }
  ) unixUsers;

  extraJson =
    optionalAttrs (extraGroupsJson != { }) { groups = extraGroupsJson; }
    // optionalAttrs (extraPersonsJson != { }) { persons = extraPersonsJson; };

  # ---- OAuth2 service definitions ----
  # Each entry mirrors the legacy provision/services/*.nix files.
  # Domain resolution uses env.getDomainFor, secrets come from age-secrets pipe.

  mkOAuth2Services =
    env: secretPaths:
    let
      domain = svc: env.getDomainFor svc;
    in
    {
      # xmsg-mcp-gateway (xmsg-design xmsg-ng1.13): ChatGPT's hosted connector logs the owner
      # in here and the gateway introspects the token. ★ DEDICATED: this client is the
      # gateway's audience, so it is used for nothing else. Kanidm sets aud to the client
      # name (idm/oauth2.rs `aud = o2rs.name`), and the gateway accepts a token only when
      # introspection reports aud == client_id == this name (its `audience` option), so a
      # second consumer of this client would hold tokens the gateway accepts. Confidential,
      # with PKCE S256 enforced (kanidm's default). Its redirect URIs and origin come from
      # the host settings xmsgGateway.{redirectUris,origin} (the nixos block).
      xmsg-gateway = {
        displayName = "xmsg MCP gateway";
        basicSecretFile = secretPaths.xmsg-gateway-oidc-client-secret or null;
        preferShortUsername = true;
        scopeMaps."xmsg-gateway.access" = [
          "openid"
          "profile"
          "email"
          "identity:read"
          "events:subscribe"
          "xmsg:send"
          "xmsg:reply"
        ];
      };

      # The pilot fleet observer (applications/dev/ai/mcp/xmsg.nix federation.collector):
      # ★ DEDICATED, as the collector's audience. The owner signs in from a browser
      # (auth-code + PKCE to a localhost redirect) for the bearer the view needs; the
      # collector introspects it on every request. Public: no secret to hold. Pilot
      # only, replaced by Mission Control's session issuer.
      xmsg-collector = {
        displayName = "xmsg fleet observer (pilot)";
        originUrl = "http://localhost:9429/callback";
        originLanding = "http://localhost:9428/";
        public = true;
        enableLocalhostRedirects = true;
        preferShortUsername = true;
        scopeMaps.admins = [
          "openid"
          "profile"
        ];
      };

      # The gateway's own credential for the introspection endpoint
      # (kubernetes/services/ai/xmsg-gateway.nix), never the hosted client's secret.
      # Kanidm 1.11 authenticates no introspection caller, so it needs no scope map;
      # it is still a dedicated confidential client, so no other client's secret is
      # ever placed in the pod. Origin set in the nixos block, like xmsg-gateway's.
      xmsg-gateway-lookup = {
        displayName = "xmsg MCP gateway (token introspection)";
        basicSecretFile = secretPaths.xmsg-gateway-lookup-oidc-client-secret or null;
      };

      # Gateway-OIDC fronts for the cluster's Prometheus and Alertmanager
      # (kubernetes/services/monitoring/prometheus.nix); admins only.
      prometheus = {
        displayName = "Prometheus";
        originUrl = [ "https://${domain "prometheus"}/oauth2/callback" ];
        originLanding = "https://${domain "prometheus"}";
        basicSecretFile = secretPaths.prometheus-oidc-client-secret;
        preferShortUsername = true;
        scopeMaps.admins = [
          "openid"
          "email"
          "profile"
        ];
      };

      # Gateway-OIDC front for the hindsight control plane
      # (kubernetes/services/ai/hindsight.nix). Admins only: the CP holds the
      # dataplane admin token, so this mapping is the authorization.
      hindsight = {
        displayName = "Hindsight";
        originUrl = [ "https://${domain "hindsight"}/oauth2/callback" ];
        originLanding = "https://${domain "hindsight"}";
        basicSecretFile = secretPaths.hindsight-oidc-client-secret;
        preferShortUsername = true;
        scopeMaps.admins = [
          "openid"
          "email"
          "profile"
        ];
      };

      # Mission Control's session issuer, in the fleet-observer collector on cortex
      # (services/ai/mission-control.nix). Confidential, admins only: the allowlist in
      # the collector admits the owner's mail on top of this mapping.
      mission-control = {
        displayName = "xmsg Mission Control";
        originUrl = [ "https://${domain "mc"}/login/callback" ];
        originLanding = "https://${domain "mc"}";
        basicSecretFile = secretPaths.mission-control-oidc-client-secret;
        preferShortUsername = true;
        scopeMaps.admins = [
          "openid"
          "email"
          "profile"
        ];
        # Artemis's review accounts; the collector admits each by a grant on its mail.
        scopeMaps."mission-control.reviewers" = [
          "openid"
          "email"
          "profile"
        ];
      };

      alertmanager = {
        displayName = "Alertmanager";
        originUrl = [ "https://${domain "alertmanager"}/oauth2/callback" ];
        originLanding = "https://${domain "alertmanager"}";
        basicSecretFile = secretPaths.alertmanager-oidc-client-secret;
        preferShortUsername = true;
        scopeMaps.admins = [
          "openid"
          "email"
          "profile"
        ];
      };

      argocd = {
        displayName = "argocd";
        originUrl = [ "https://${domain "argocd"}/auth/callback" ];
        originLanding = "https://${domain "argocd"}/applications";
        basicSecretFile = secretPaths.argocd-oidc-client-secret;
        preferShortUsername = true;
        scopeMaps."argocd.access" = [
          "openid"
          "email"
          "profile"
        ];
        claimMaps.groups = {
          joinType = "array";
          valuesByGroup = {
            "argocd.admins" = [ "admin" ];
            "argocd.access" = [ "user" ];
          };
        };
      };

      coder = {
        displayName = "Coder";
        originUrl = [ "https://${domain "coder"}/api/v2/users/oidc/callback" ];
        originLanding = "https://${domain "coder"}";
        basicSecretFile = secretPaths.coder-oidc-client-secret;
        preferShortUsername = true;
        scopeMaps."coder.access" = [
          "openid"
          "email"
          "profile"
          "groups"
        ];
        # The admin/user values feed Coder's OIDC role sync
        # (CODER_OIDC_USER_ROLE_MAPPING), a Coder PREMIUM feature — inert on
        # unlicensed OSS, where roles are assigned manually. The groups claim is
        # still emitted (harmless); login is gated by the coder.access scope map
        # above, which works on OSS.
        claimMaps.groups = {
          joinType = "array";
          valuesByGroup = {
            "coder.admins" = [ "admin" ];
            "coder.access" = [ "user" ];
          };
        };
      };

      forgejo = {
        displayName = "Forgejo";
        originUrl = "https://${domain "forgejo"}/user/oauth2/kanidm/callback";
        originLanding = "https://${domain "forgejo"}/";
        basicSecretFile = secretPaths.forgejo-oidc-client-secret;
        scopeMaps."forgejo.access" = [
          "openid"
          "email"
          "profile"
        ];
        allowInsecureClientDisablePkce = true;
        preferShortUsername = true;
        claimMaps.groups = {
          joinType = "array";
          valuesByGroup."forgejo.admins" = [ "admin" ];
        };
      };

      headscale = {
        displayName = "vpn";
        originUrl = [
          "https://${domain "headscale"}/oidc/callback"
          "https://${domain "headscale"}/admin/oidc/callback"
        ];
        originLanding = "https://${domain "headscale"}/admin";
        basicSecretFile = secretPaths.headscale-oidc-client-secret;
        scopeMaps."vpn.users" = [
          "openid"
          "email"
          "profile"
        ];
        preferShortUsername = true;
      };

      hubble-ui = {
        displayName = "hubble-ui";
        originUrl = [ "https://${domain "hubble-ui"}/oauth2/callback" ];
        originLanding = "https://${domain "hubble-ui"}/";
        basicSecretFile = secretPaths.hubble-ui-oidc-client-secret;
        scopeMaps."admins" = [
          "openid"
          "email"
          "profile"
        ];
      };

      # The fleet's SearXNG UI (kubernetes/services/ai/searxng.nix) behind the
      # gateway's Envoy OIDC; same callback contract as hubble-ui.
      searxng = {
        displayName = "Search";
        originUrl = [ "https://${domain "search"}/oauth2/callback" ];
        originLanding = "https://${domain "search"}/";
        basicSecretFile = secretPaths.searxng-oidc-client-secret;
        scopeMaps."search.access" = [
          "openid"
          "email"
          "profile"
        ];
      };

      # The fleet's Grafana (in-cluster, monitoring namespace), grafana-native
      # OIDC, served at grafana.<domain>.
      grafana = {
        displayName = "Grafana (cluster)";
        originLanding = "https://${domain "grafana"}/login/generic_oauth";
        originUrl = "https://${domain "grafana"}";
        basicSecretFile = secretPaths.grafana-oidc-client-secret;
        scopeMaps."grafana.access" = [
          "openid"
          "email"
          "profile"
        ];
        claimMaps.groups = {
          joinType = "array";
          valuesByGroup = {
            "grafana.editors" = [ "editor" ];
            "grafana.admins" = [ "admin" ];
            "grafana.server-admins" = [ "server_admin" ];
          };
        };
        allowInsecureClientDisablePkce = false;
        preferShortUsername = true;
      };

      jellyfin = {
        displayName = "Jellyfin";
        # jellyfin-next is the cluster's staged clean install (media/jellyfin.nix).
        originUrl = [
          "https://${domain "jellyfin"}/sso/OID/redirect/kanidm"
          "https://${domain "jellyfin-next"}/sso/OID/redirect/kanidm"
        ];
        originLanding = "https://${domain "jellyfin"}";
        basicSecretFile = secretPaths.jellyfin-oidc-client-secret;
        preferShortUsername = true;
        scopeMaps."media.access" = [
          "openid"
          "profile"
          "groups"
        ];
        claimMaps.roles = {
          joinType = "array";
          valuesByGroup = {
            "media.admins" = [
              "admin"
              "user"
            ];
            "media.access" = [ "user" ];
          };
        };
      };

      kubernetes = {
        displayName = "kubernetes";
        originUrl = "http://localhost:8000";
        originLanding = "http://localhost:8000";
        public = true;
        enableLocalhostRedirects = true;
        scopeMaps."admins" = [
          "openid"
          "email"
          "profile"
          "groups"
        ];
        preferShortUsername = true;
      };

      opkssh = {
        displayName = "opkssh";
        public = true;
        enableLocalhostRedirects = true;
        enableLegacyCrypto = true; # opkssh needs RS256; kanidm defaults to ES256
        preferShortUsername = true;
        originUrl = [
          "http://localhost:3000/login-callback"
          "http://localhost:10001/login-callback"
          "http://localhost:11110/login-callback"
          # iOS (rootshell) uses a custom URL scheme, not localhost loopback — its redirect
          # URI is added later once captured hands-on. Do NOT invent one now.
        ];
        originLanding = "http://localhost:3000";
        scopeMaps."opkssh.access" = [
          "openid"
          "email"
          "profile"
          "groups"
        ];
      };

      longhorn = {
        displayName = "longhorn";
        originUrl = [ "https://${domain "longhorn"}/oauth2/callback" ];
        originLanding = "https://${domain "longhorn"}/";
        basicSecretFile = secretPaths.longhorn-oidc-client-secret;
        scopeMaps."admins" = [
          "openid"
          "email"
          "profile"
        ];
      };

      # Gateway OIDC (Envoy SecurityPolicy) in front of matrix-admin.json64.dev:
      # Ketesa plus the Synapse admin API. Admins only, like longhorn.
      synapse-admin = {
        displayName = "Matrix admin";
        originUrl = [ "https://${domain "matrix-admin"}/oauth2/callback" ];
        originLanding = "https://${domain "matrix-admin"}/";
        basicSecretFile = secretPaths.synapse-admin-oidc-client-secret;
        scopeMaps."admins" = [
          "openid"
          "email"
          "profile"
        ];
      };

      # tuwunel (communication/matrix/tuwunel.nix), the gen.wtf companion homeserver.
      # Native OIDC; the callback path is tuwunel's fixed per-client form.
      tuwunel = {
        displayName = "Matrix (gen.wtf)";
        originUrl = "https://matrix.gen.wtf/_matrix/client/unstable/login/sso/callback/tuwunel";
        originLanding = "https://matrix.gen.wtf";
        basicSecretFile = secretPaths.tuwunel-oidc-client-secret;
        preferShortUsername = true;
        scopeMaps."matrix.access" = [
          "openid"
          "profile"
          "email"
        ];
      };

      garage-ui = {
        displayName = "Garage UI";
        originUrl = [ "https://${domain "garage-ui"}/oauth2/callback" ];
        originLanding = "https://${domain "garage-ui"}/";
        basicSecretFile = secretPaths.garage-ui-oidc-client-secret;
        scopeMaps."admins" = [
          "openid"
          "email"
          "profile"
        ];
      };

      # Gateway OIDC (Envoy SecurityPolicy) in front of the resolver's admin panel
      # (kubernetes/services/network/blocky-ui.nix) at dns.<domain>. Admins only:
      # the panel drives Blocky's unauthenticated API.
      blocky-ui = {
        displayName = "DNS admin";
        originUrl = [ "https://${domain "dns"}/oauth2/callback" ];
        originLanding = "https://${domain "dns"}/";
        basicSecretFile = secretPaths.blocky-ui-oidc-client-secret;
        scopeMaps."admins" = [
          "openid"
          "email"
          "profile"
        ];
      };

      # RomM uses its NATIVE OIDC (not the gateway SecurityPolicy that the generic
      # mkMediaClients entries get), so it needs a bespoke callback + role claim.
      # Callback is RomM's own /api/oauth/openid. RomM requests scope
      # "openid profile email roles", so `roles` is granted in the scopeMap (an
      # arbitrary scope string) AND emitted as a claim via claimMaps.roles:
      # media.admins -> RomM ADMIN, media.access -> RomM VIEWER. Mirrors jellyfin's
      # claimMap; see romm.nix OIDC_* env.
      romm = {
        displayName = "RoMM";
        originUrl = "https://${domain "romm"}/api/oauth/openid";
        originLanding = "https://${domain "romm"}";
        basicSecretFile = secretPaths.romm-oidc-client-secret;
        preferShortUsername = true;
        allowInsecureClientDisablePkce = true;
        scopeMaps."media.access" = [
          "openid"
          "profile"
          "email"
          "groups"
          "roles"
        ];
        claimMaps.roles = {
          joinType = "array";
          valuesByGroup = {
            "media.admins" = [
              "admin"
              "user"
            ];
            "media.access" = [ "user" ];
          };
        };
      };

      # paperless-ngx (kubernetes/services/documents/paperless.nix). Native OIDC via
      # allauth; the callback is allauth's /accounts/oidc/<provider_id>/login/callback/
      # and the client sends PKCE. paperless maps the paperless.admins SPN in the
      # built-in `groups` claim to superuser on each login.
      paperless = {
        displayName = "Paperless";
        originUrl = "https://${domain "paperless"}/accounts/oidc/kanidm/login/callback/";
        originLanding = "https://${domain "paperless"}";
        basicSecretFile = secretPaths.paperless-oidc-client-secret;
        preferShortUsername = true;
        scopeMaps."paperless.access" = [
          "openid"
          "profile"
          "email"
          "groups"
        ];
      };

      # immich (kubernetes/services/media/immich.nix). Native OIDC with PKCE. The
      # web callbacks are /auth/login and /user-settings (account linking); the
      # mobile app's app.immich:/// callback is relayed by immich's own
      # /api/oauth/mobile-redirect. immich_role = "admin" for immich.admins only:
      # an absent claim leaves immich's default role, user.
      immich = {
        displayName = "Immich";
        originUrl = map (path: "https://${domain "immich"}${path}") [
          "/auth/login"
          "/user-settings"
          "/api/oauth/mobile-redirect"
        ];
        originLanding = "https://${domain "immich"}";
        basicSecretFile = secretPaths.immich-oidc-client-secret;
        preferShortUsername = true;
        scopeMaps."immich.access" = [
          "openid"
          "profile"
          "email"
        ];
        claimMaps.immich_role = {
          joinType = "csv";
          valuesByGroup."immich.admins" = [ "admin" ];
        };
      };

      # Matrix login, upstream of the Matrix Authentication Service
      # (communication/matrix/mas.nix); Synapse's own OIDC callback stays until
      # Synapse delegates to MAS. The client keeps its `synapse` id so kanidm's
      # issuer, and with it the subjects syn2mas links, stay the same.
      # preferShortUsername makes `preferred_username` the short kanidm name, which
      # becomes the PERMANENT Matrix localpart (@<short>:json64.dev). Both send PKCE,
      # so the insecure PKCE opt-out is not set.
      synapse = {
        displayName = "Matrix";
        originUrl = [
          "https://${domain "matrix"}/_synapse/client/oidc/callback"
          # The id is the kanidm provider's ULID in mas.nix.
          "https://${domain "matrix-auth"}/upstream/callback/01M4YHS31NGAA65EM4FZ07BJZ4"
        ];
        originLanding = "https://${domain "matrix"}";
        basicSecretFile = secretPaths.synapse-oidc-client-secret;
        preferShortUsername = true;
        scopeMaps."matrix.access" = [
          "openid"
          "profile"
          "email"
        ];
      };

      open-webui = {
        displayName = "open-webui";
        imageFile = builtins.path { path = self + /assets/open-webui.svg; };
        originUrl = "https://${domain "open-webui"}/oauth/oidc/callback";
        originLanding = "https://${domain "open-webui"}/auth";
        basicSecretFile = secretPaths.open-webui-oidc-client-secret;
        scopeMaps."open-webui.access" = [
          "openid"
          "email"
          "profile"
        ];
        preferShortUsername = true;
        claimMaps = {
          groups = {
            joinType = "array";
            valuesByGroup."open-webui.admins" = [ "admins" ];
          };
          roles = {
            joinType = "array";
            valuesByGroup = {
              "open-webui.admins" = [ "admin" ];
              "open-webui.access" = [ "user" ];
            };
          };
        };
      };
    }
    // mkMediaClients env secretPaths
    # The teams pilot's test Mission Control (agents/xmsg-pilot.nix), only while a host runs
    # it: a loopback instance reached through an ssh tunnel, so its origin is localhost.
    // optionalAttrs pilotMissionControl {
      mission-control-pilot = {
        displayName = "xmsg Mission Control (pilot test)";
        originUrl = [ "https://localhost:9431/login/callback" ];
        originLanding = "https://localhost:9431";
        basicSecretFile = secretPaths.mission-control-pilot-oidc-client-secret or null;
        preferShortUsername = true;
        scopeMaps.admins = [
          "openid"
          "email"
          "profile"
        ];
      };
    };

  pilotMissionControl = lib.any (
    h: h.settings.applications.dev.ai.agents.xmsg-pilot.testMissionControl or false
  ) (lib.concatMap lib.attrValues (lib.attrValues config.den.hosts));

  # ---- Media-stack OAuth2 clients ----
  # Every media UI sits behind an Envoy OIDC SecurityPolicy. The SecurityPolicy
  # (rendered per-app in each media aspect) uses clientID = <name>, issuer
  # https://idm.<domain>/oauth2/openid/<name>, clientSecret <name>-oidc-client-secret,
  # and the Envoy-default redirect URI <app-url>/oauth2/callback. These client
  # entries mirror that contract exactly (hubble-ui originUrl convention). The
  # client secret shares its rekeyFile + generator with the k8s age-secret so a
  # single generated value backs both sides.
  mediaScopes = [
    "openid"
    "profile"
    "email"
    "groups"
  ];

  # name -> { displayName; group; }. group selects the scope-map: admin-gated
  # apps map to media.admins, general apps to media.access.
  mediaClientDefs = {
    prowlarr = {
      displayName = "Prowlarr";
      group = "media.admins";
    };
    sonarr = {
      displayName = "Sonarr";
      group = "media.access";
    };
    radarr = {
      displayName = "Radarr";
      group = "media.access";
    };
    lidarr = {
      displayName = "Lidarr";
      group = "media.access";
    };
    whisparr = {
      displayName = "Whisparr";
      group = "media.access";
    };
    bazarr = {
      displayName = "Bazarr";
      group = "media.access";
    };
    seerr = {
      displayName = "Seerr";
      group = "media.access";
    };
    sabnzbd = {
      displayName = "SABnzbd";
      group = "media.admins";
    };
    qbittorrent = {
      displayName = "qBittorrent";
      group = "media.admins";
    };
    # romm is NOT here: it uses NATIVE OIDC (not the gateway SecurityPolicy), so it
    # needs a bespoke originUrl (/api/oauth/openid) + a `roles` claim/scope. It is
    # defined as a standalone client in mkOAuth2Services below.
    komga = {
      displayName = "Komga";
      group = "media.access";
    };
    glance = {
      displayName = "Glance";
      group = "media.access";
    };
    shoko = {
      displayName = "Shoko";
      group = "media.admins";
    };
    profilarr = {
      displayName = "Profilarr";
      group = "media.admins";
    };
    cleanuparr = {
      displayName = "Cleanuparr";
      group = "media.admins";
    };
    tdarr = {
      displayName = "Tdarr";
      group = "media.admins";
    };
    # The k8s utility dashboard, dash.json64.dev. homepage.json64.dev (uplink's
    # retired dashboard) 301s here (kubernetes/services/web/static-sites.nix).
    dash = {
      displayName = "Dashboard";
      group = "media.access";
    };
  };

  mkMediaClients =
    env: secretPaths:
    let
      domain = svc: env.getDomainFor svc;
    in
    mapAttrs (name: def: {
      inherit (def) displayName;
      originUrl = [ "https://${domain name}/oauth2/callback" ];
      originLanding = "https://${domain name}";
      basicSecretFile = secretPaths."${name}-oidc-client-secret";
      preferShortUsername = true;
      scopeMaps.${def.group} = mediaScopes;
    }) mediaClientDefs;
in
{
  den.aspects.services.security.kanidm = {
    # The writer serves through the cluster gateway like any replica
    # (services/security/kanidm-ingress.nix), so it needs no nginx of its own.
    includes = [
      den.aspects.services.security.kanidm-server
      den.aspects.services.security.kanidm-ingress
    ];

    settings = {
      xmsgGateway.redirectUris = lib.mkOption {
        type = lib.types.nonEmptyListOf lib.types.str;
        default = [
          "https://chatgpt.com/connector_platform_oauth_redirect"
          # ChatGPT's per-connector callback (measured 2026-11-10, kanidm "Invalid OAuth2
          # redirect_uri ... got https://chatgpt.com/connector/oauth/QTOb4VcHdCsW").
          "https://chatgpt.com/connector/oauth/QTOb4VcHdCsW"
        ];
        description = ''
          Redirect URIs of the dedicated xmsg-gateway OAuth2 client; kanidm matches them exactly,
          with no wildcards. ChatGPT's callback is per connector, https://chatgpt.com/connector/oauth/<id>,
          and the id changes whenever the plugin is recreated: add the new one from kanidm's
          "Invalid OAuth2 redirect_uri ... got <uri>" warning.
        '';
      };

      xmsgGateway.origin = lib.mkOption {
        type = lib.types.nullOr (lib.types.strMatching "https://[^/]+");
        default = null;
        description = "Origin of the xmsg-gateway OAuth2 client, and so of the gateway's resource `<origin>/mcp` (kubernetes/services/ai/xmsg-gateway.nix reads it). Reached through the tunnel, so it needs no DNS record. null: https:// and this host's environment domain for `xmsg-gateway`.";
      };

      # kanidm-mail-sender drains kanidm's outbound message queue (credential
      # reset and account recovery links), authenticating with a read-write API
      # token of the mail-sender service account, a member of
      # idm_message_senders and nothing else. The account and membership are an
      # entry-management migration; the token and the domain's account-recovery
      # flag are what migrations may not assert, so a oneshot on this host
      # mints/sets them. The token never leaves the host. null leaves the queue
      # undrained and recovery off.
      mailSender = lib.mkOption {
        type = lib.types.nullOr (
          lib.types.submodule {
            options = {
              relay = lib.mkOption {
                type = lib.types.str;
                example = "smtp://smtp.example.com:587";
                description = "SMTP relay URL: smtps:// or smtp:// with mandatory STARTTLS.";
              };
              fromAddress = lib.mkOption {
                type = lib.types.str;
                example = "idm@example.com";
                description = "Sender address of outgoing messages.";
              };
              replyToAddress = lib.mkOption {
                type = lib.types.str;
                example = "admin@example.com";
                description = "Reply-To address of outgoing messages.";
              };
              instanceDisplayName = lib.mkOption {
                type = lib.types.str;
                example = "Example IDM";
                description = "Instance name shown in message subjects.";
              };
            };
          }
        );
        default = null;
        description = "kanidm-mail-sender configuration; null disables it.";
      };
    };

    nixos =
      {
        config,
        environment,
        host,
        pkgs,
        ...
      }:
      let
        domain = environment.getDomainFor "kanidm";

        extraJsonFile = pkgs.writeText "kanidm-provision-extra.json" (builtins.toJSON extraJson);

        # Build secret path lookup for non-public OAuth2 clients
        secretPaths = mapAttrs' (
          name: _:
          nameValuePair "${name}-oidc-client-secret" config.age.secrets."${name}-oidc-client-secret".path
        ) (filterAttrs (_: sys: !(sys.public or false)) (mkOAuth2Services environment { }));

        oauth2Services =
          let
            base = mkOAuth2Services environment secretPaths;
          in
          base
          // {
            xmsg-gateway = base.xmsg-gateway // {
              originUrl = gwSettings.redirectUris;
              originLanding = gwSettings.origin;
            };
            # Never used for an authorization flow (no scope map admits anyone), so its
            # redirect URI is only the field kanidm requires; it is not the hosted one.
            xmsg-gateway-lookup = base.xmsg-gateway-lookup // {
              originUrl = [ "${gwSettings.origin}/introspection-only" ];
              originLanding = gwSettings.origin;
            };
            # The gateway authorization server's upstream login (xmsg-design
            # gateway-authorization-server.md rev 8): public, PKCE S256 (kanidm's
            # default). Its own access group, never xmsg-gateway.access.
            xmsg-gateway-login = {
              displayName = "xmsg gateway upstream login";
              public = true;
              preferShortUsername = true;
              originUrl = [ "${gwSettings.origin}/oauth/callback" ];
              originLanding = gwSettings.origin;
              scopeMaps."xmsg-gateway-login.access" = [ "openid" ];
            };
          };
        gwSettings =
          let
            own = host.settings.services.security.kanidm.xmsgGateway;
          in
          own
          // {
            origin =
              if own.origin != null then own.origin else "https://${environment.getDomainFor "xmsg-gateway"}";
          };
        # The gateway's audience is this client's name, so its access group may grant
        # nothing else, and no other client may share its redirect URIs.
        xmsgGatewayDedicated =
          let
            others = lib.removeAttrs oauth2Services [ "xmsg-gateway" ];
            gw = oauth2Services.xmsg-gateway;
          in
          !(lib.any (sys: (sys.scopeMaps or { }) ? "xmsg-gateway.access") (lib.attrValues others))
          && !(lib.any (sys: lib.any (u: lib.elem u (lib.toList (sys.originUrl or [ ]))) gw.originUrl) (
            lib.attrValues others
          ))
          && !(gw.allowInsecureClientDisablePkce or false)
          && !(gw.public or false);

        mailSender = host.settings.services.security.kanidm.mailSender;
        # The owner of each xmsg gateway whose kanidm is this host: its subject (the
        # person UUID), which the gateway's liveness reader checks.
        gatewayOwners = lib.unique (
          lib.concatMap (
            c:
            let
              g = c.settings.kubernetes.services.ai.xmsg-gateway or { };
            in
            lib.optional (
              (g.enable or false) && (g.kanidmHost or null) == host.name && (g.subject or null) != null
            ) g.subject
          ) (lib.attrValues clusters)
        );
        mailSenderUuid = "794f8210-93f9-4ec6-b89f-24607b41f9e2";
        # Everything but the token, which is prepended at start from the credential.
        mailSenderConfig = (pkgs.formats.toml { }).generate "kanidm-mail-sender.toml" {
          instance_display_name = mailSender.instanceDisplayName;
          instance_url = "https://${domain}";
          mail_from_address = mailSender.fromAddress;
          mail_reply_to_address = mailSender.replyToAddress;
          mail_relay = mailSender.relay;
        };
      in
      lib.mkMerge [
        {
          assertions = [
            {
              # automatic_refresh would let a partner overwrite the provisioned database.
              assertion = host.settings.services.security.kanidm-server.refreshFrom == null;
              message = "kanidm: the writer (${host.name}) must not set kanidm-server.refreshFrom";
            }
            {
              assertion = xmsgGatewayDedicated;
              message = "kanidm: the xmsg-gateway OAuth2 client must stay dedicated (its group grants no other client, no other client shares its redirect URIs, confidential, PKCE on): the gateway accepts every token whose aud is its name.";
            }
          ];
          services = {
            # The server itself is services.security.kanidm-server.
            kanidm = {
              client = {
                enable = true;
                settings = {
                  uri = "https://${domain}";
                };
              };

              provision = {
                enable = true;
                adminPasswordFile = config.age.secrets.kanidm-admin-password.path;
                idmAdminPasswordFile = config.age.secrets.kanidm-admin-password.path;

                # All groups provisioned to kanidm
                groups = mapAttrs (_: g: { inherit (g) members; }) groups;

                # Users with oauth-grant or user-role groups provisioned as persons, and
                # one placeholder that is not a person:
                # xmsg-gateway-liveness-test is the xmsg gateway authorization server's
                # PERMANENT visibility canary (owner-approved 2026-11-11). No den user, no
                # POSIX, and never a human's login. kanidm-xmsg-gateway-liveness plants its
                # validity window (2000-01-01 to 2099-12-31). The gateway's liveness reader
                # must see those dates; seeing them null means read access was lost, and
                # the gateway fails closed. Do not delete it while the gateway runs.
                # Its P1/P2 login-and-consent measurement is done (2026-11-12), so it is in
                # no login group: it only has to be readable.
                persons = {
                  xmsg-gateway-liveness-test = {
                    displayName = "xmsg gateway liveness test";
                    mailAddresses = [ "xmsg-gateway-liveness-test@${environment.email.domain}" ];
                    groups = [ ];
                  };
                }
                // mapAttrs (username: user: {
                  # kanidm rejects an empty displayname (InvalidAttributeSyntax),
                  # so fall back to the username when none is set.
                  displayName = if user.identity.displayName != "" then user.identity.displayName else username;
                  mailAddresses =
                    if user.identity.email != null then
                      [ user.identity.email ]
                    else
                      [ "${username}@${environment.email.domain}" ];
                  groups = getUserGroups user;
                }) kanidmUsers;

                # OAuth2 client definitions
                systems.oauth2 = oauth2Services;

                # POSIX extensions via extra JSON
                inherit extraJsonFile;
              };
            };

          };

          users.users.kanidm.extraGroups = [ config.security.acme.defaults.group ];
        }

        (lib.mkIf (mailSender != null) {
          # The mail-sender account, asserted at kanidmd start.
          services.kanidm.server.entryManagement.migrations = {
            "50-mail-sender-account" = {
              id = "f353f3cb-f779-4907-8d6d-ee6ba0fd78b9";
              assertions = [
                {
                  state = "present";
                  id = mailSenderUuid;
                  class = [
                    "account"
                    "service_account"
                  ];
                  name = "mail-sender";
                  displayname = "Mail Sender";
                  entry_managed_by = [ "idm_admins" ];
                }
              ];
            };
          };

          # What migrations do not cover: the account's API token (a credential),
          # the domain's account-recovery flag (recovery needs a domain admin), and
          # membership of the builtin idm_message_senders group (a migration
          # asserting it applied without effect on 1.11.2). Each start re-asserts
          # the flag and membership and mints the token once, as idm_admin, into a
          # root-only state file.
          systemd.services.kanidm-mail-sender-bootstrap = {
            description = "Mint the kanidm-mail-sender token and enable account recovery";
            after = [ "kanidm.service" ];
            requires = [ "kanidm.service" ];
            path = [
              config.services.kanidm.package
              pkgs.jq
            ];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              StateDirectory = "kanidm-mail-sender";
              StateDirectoryMode = "0700";
              ExecStart = pkgs.writeShellScript "kanidm-mail-sender-bootstrap" ''
                set -euo pipefail
                KANIDM_TOKEN_CACHE_PATH=$(mktemp)
                export KANIDM_TOKEN_CACHE_PATH
                trap 'rm -f "$KANIDM_TOKEN_CACHE_PATH"' EXIT
                password=$(< ${config.services.kanidm.provision.adminPasswordFile})

                KANIDM_PASSWORD=$password kanidm login -D admin
                kanidm system domain set-allow-account-recovery true -D admin

                KANIDM_PASSWORD=$(< ${config.services.kanidm.provision.idmAdminPasswordFile}) \
                  kanidm login -D idm_admin
                kanidm group add-members idm_message_senders mail-sender -D idm_admin

                token="$STATE_DIRECTORY/token"
                if [[ ! -s $token ]]; then
                  umask 077
                  kanidm service-account api-token generate mail-sender kanidm-mail-sender \
                    --readwrite -o json -D idm_admin | jq -er .result > "$token.new"
                  mv "$token.new" "$token"
                fi
              '';
            };
            wantedBy = [ "multi-user.target" ];
          };

          # The xmsg gateway authorization server's liveness reader (xmsg-design
          # gateway-authorization-server.md rev 8, xmsg-ng1.50 P1/P2). Provisioning has
          # no service accounts, API tokens or account validity, so each start
          # re-asserts them as idm_admin:
          # - xmsg-gateway-liveness, the reader, in the builtin idm_people_pii_read
          #   (IDM_ACP_PEOPLE_READ_V1: class, name, spn, uuid, displayname, memberof,
          #   account_expire, account_valid_from over every person; owner-approved
          #   2026-11-11, trading the all-persons scope against an unsupported custom ACP);
          # - xmsg-gateway-liveness-hidden, the control, in no reader or admin group;
          # - the canary's planted validity window (the persons block).
          # Each read-only token is minted once into a root-only state file and never
          # replaced; delete the file to rotate. No token leaves this host from here.
          systemd.services.kanidm-xmsg-gateway-liveness = {
            description = "Assert the xmsg gateway liveness service accounts and canary";
            after = [ "kanidm.service" ];
            requires = [ "kanidm.service" ];
            path = [
              config.services.kanidm.package
              pkgs.jq
            ];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              StateDirectory = "kanidm-xmsg-gateway-liveness";
              StateDirectoryMode = "0700";
              ExecStart = pkgs.writeShellScript "kanidm-xmsg-gateway-liveness" ''
                set -euo pipefail
                KANIDM_TOKEN_CACHE_PATH=$(mktemp)
                export KANIDM_TOKEN_CACHE_PATH
                trap 'rm -f "$KANIDM_TOKEN_CACHE_PATH"' EXIT
                KANIDM_PASSWORD=$(< ${config.services.kanidm.provision.idmAdminPasswordFile}) \
                  kanidm login -D idm_admin

                account() {
                  if kanidm service-account get "$1" -D idm_admin 2>/dev/null | grep -q '^uuid:'; then
                    echo "service account $1: present"
                  else
                    echo "service account $1: creating"
                    kanidm service-account create "$1" "$2" idm_admins -D idm_admin
                  fi
                }
                account xmsg-gateway-liveness "xmsg gateway liveness reader"
                account xmsg-gateway-liveness-hidden "xmsg gateway liveness control (no read grants)"
                echo "idm_people_pii_read: adding xmsg-gateway-liveness"
                kanidm group add-members idm_people_pii_read xmsg-gateway-liveness -D idm_admin

                for sa in xmsg-gateway-liveness xmsg-gateway-liveness-hidden; do
                  token="$STATE_DIRECTORY/$sa.token"
                  if [[ ! -s $token ]]; then
                    umask 077
                    kanidm service-account api-token generate "$sa" "$sa" \
                      -o json -D idm_admin | jq -er .result > "$token.new"
                    mv "$token.new" "$token"
                  fi
                done

                echo "canary validity window"
                kanidm person validity begin-from xmsg-gateway-liveness-test 2000-01-01T00:00:00Z -D idm_admin
                kanidm person validity expire-at xmsg-gateway-liveness-test 2099-12-31T00:00:00Z -D idm_admin

                # The owners' sentinels (gateway-authorization-server.md §2.8, D10): the
                # liveness reader fails closed on an unset account_expire or
                # account_valid_from, so each owner carries both. Read first and write only
                # an unset one, so a deploy never undoes an owner's disable.
                sentinel() {
                  local who=$1 shown
                  shown=$(kanidm person validity show "$who" -D idm_admin)
                  if grep -qx 'valid after: any time' <<<"$shown"; then
                    echo "$who account_valid_from: unset, writing 2000-01-01T00:00:00Z"
                    kanidm person validity begin-from "$who" 2000-01-01T00:00:00Z -D idm_admin
                  else
                    echo "$who account_valid_from: set, left as is"
                  fi
                  if grep -qx 'expire: never' <<<"$shown"; then
                    echo "$who account_expire: unset, writing 2099-12-31T00:00:00Z"
                    kanidm person validity expire-at "$who" 2099-12-31T00:00:00Z -D idm_admin
                  else
                    echo "$who account_expire: set, left as is"
                  fi
                }
                ${lib.concatMapStrings (o: "sentinel ${o}\n") gatewayOwners}
              '';
            };
            wantedBy = [ "multi-user.target" ];
          };

          systemd.services.kanidm-mail-sender = {
            description = "Kanidm outbound mail sender";
            after = [
              "kanidm-mail-sender-bootstrap.service"
              "network-online.target"
            ];
            requires = [ "kanidm-mail-sender-bootstrap.service" ];
            wants = [ "network-online.target" ];
            # The config embeds the token and the binary reads no token file, so
            # render it into the private runtime directory at start.
            script = ''
              umask 077
              conf="$RUNTIME_DIRECTORY/mail-sender.toml"
              printf 'token = "%s"\n' "$(< "$CREDENTIALS_DIRECTORY/token")" > "$conf"
              cat ${mailSenderConfig} >> "$conf"
              chmod 0400 "$conf"
              exec ${config.services.kanidm.package}/bin/kanidm-mail-sender \
                -c /etc/kanidm/config -m "$conf"
            '';
            serviceConfig = {
              DynamicUser = true;
              RuntimeDirectory = "kanidm-mail-sender";
              RuntimeDirectoryMode = "0700";
              LoadCredential = "token:/var/lib/kanidm-mail-sender/token";
              Restart = "on-failure";
              RestartSec = 30;
              NoNewPrivileges = true;
              ProtectSystem = "strict";
              ProtectHome = true;
              PrivateTmp = true;
              PrivateDevices = true;
              RestrictAddressFamilies = [
                "AF_INET"
                "AF_INET6"
                "AF_UNIX"
              ];
            };
            wantedBy = [ "multi-user.target" ];
          };
        })
      ];

    age-secrets =
      { environment, ... }:
      let
        # OIDC secrets for non-public OAuth2 clients
        mkOidcSecret = name: {
          "${name}-oidc-client-secret" = {
            rekeyFile = environment.secretPath + "/oidc/${name}-oidc-client-secret.age";
            owner = "kanidm";
            group = "kanidm";
            generator = {
              tags = [ "oidc" ];
              script = "rfc3986-secret";
            };
          };
        };

        # Build a dummy services set to identify non-public clients
        nonPublicClients = builtins.attrNames (
          filterAttrs (_: sys: !(sys.public or false)) (mkOAuth2Services environment { })
        );
      in
      {
        # Plain disjoint merge (each element is a distinct secret name), not
        # mkMerge: the secrets collector deduplicates broadcast emissions by name
        # with a shallow merge, so emitters must return a plain attrset.
        age.secrets = lib.mergeAttrsList (
          [
            {
              kanidm-admin-password = {
                rekeyFile = environment.secretPath + "/kanidm-admin-password.age";
                generator.script = "passphrase";
                owner = "kanidm";
                group = "kanidm";
              };
            }
          ]
          ++ map mkOidcSecret nonPublicClients
        );
      };

    firewall = {
      networking.firewall.allowedTCPPorts = [ 3636 ];
    };

    served-domains = { environment, host, ... }: environment.servedDomains host serviceDomains;

    # The identities this IdP provisions, with their kanidm groups, computed here
    # where provisioning is decided. Routed to clusters (cluster-collect-idm-users)
    # so workloads can derive authorization from the same source.
    idm-users =
      { environment, ... }:
      lib.mapAttrsToList (name: user: {
        environment = environment.name;
        inherit name;
        groups = getUserGroups user;
      }) kanidmUsers;

    persist =
      { host, ... }:
      {
        # kanidmd's database is persisted by services.security.kanidm-server.
        # The minted mail-sender token (kanidm-mail-sender-bootstrap).
        directories = lib.optional (host.settings.services.security.kanidm.mailSender != null) {
          directory = "/var/lib/kanidm-mail-sender";
          user = "root";
          group = "root";
          mode = "0700";
        };
      };
  };
}
