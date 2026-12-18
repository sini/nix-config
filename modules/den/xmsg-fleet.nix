# Fleet topology value (xmsg.lib.fleet.type) derived from den.hosts,
# den.users.registry, services, and den.clusters.
{
  den,
  inputs,
  lib,
  self,
  ...
}:
let
  xl = import ./aspects/applications/dev/ai/mcp/_xmsg-lib.nix { inherit lib self; };

  allHosts =
    (builtins.attrValues (den.hosts.x86_64-linux or { }))
    ++ (builtins.attrValues (den.hosts.aarch64-darwin or { }));

  # Every host with xmsg federation enabled sits in the json64.dev domain.
  trustDomain = "json64.dev";
  rootCa = xl.caCrt (xl.caDir + "/root.crt");

  fedOf = h: h.settings.applications.dev.ai.mcp.xmsg.federation or { };
  mxOf = h: h.settings.services.matrix-xmsg or { rooms = [ ]; };

  hostByName = builtins.listToAttrs (
    map (h: {
      name = h.name;
      value = h;
    }) allHosts
  );

  # User nodes: one per (user, host) in federation.nodes.
  userNodeEntries = lib.concatMap (
    h:
    let
      fed = fedOf h;
    in
    lib.mapAttrsToList (
      u: nCfg:
      let
        port = nCfg.port or 7788;
      in
      {
        name = xl.nodeName h.name u;
        user = u;
        host = h;
        value = {
          kind = "node";
          address = "${h.name}.ts.${trustDomain}:${toString port}";
          # `lan` only where the host has a static IPv4 (DHCP-only hosts have none);
          # `tailnet` names the primary address, so a collector can select either.
          addresses = {
            tailnet = "${h.name}.ts.${trustDomain}:${toString port}";
          }
          // lib.optionalAttrs (h.ipv4 != [ ]) { lan = "${builtins.head h.ipv4}:${toString port}"; };
          listenPort = port;
          identity = xl.spiffeOf trustDomain h.name u;
          acceptRelayed = fed.relayedBy or [ ];
        };
      }
    ) (fed.nodes or { })
  ) allHosts;

  userNodesByUser = lib.groupBy (e: e.user) userNodeEntries;

  # Mission Control as a cluster pod (kubernetes/services/ai/mission-control.nix): it is
  # sini.collector, with that pod's cluster-CA identity, reading sources on its `networks`
  # (relayed through a hub where it shares none); the hosts in its remoteExecutors grant it
  # their executor.
  mcCluster = lib.findFirst (
    cl: cl.settings.kubernetes.services.ai.mission-control.collector.enable or false
  ) null allClusters;
  mcRemoteExecutorNodes = lib.optionals (mcCluster != null) (
    map ownerNodeOf mcCluster.settings.kubernetes.services.ai.mission-control.collector.remoteExecutors
  );

  # Collector nodes: the cluster's Mission Control, else one per enabled federation.collector.
  collectorEntries =
    if mcCluster != null then
      [
        {
          name = "sini.collector";
          value = {
            kind = "collector";
            # Derives sini.collector (F2): ns/collector/sa/sini.
            identity = "spiffe://${den.environments.${mcCluster.environment}.domain}/ns/collector/sa/sini";
            # Derived observation routing (lib.fleet), as a host collector's `networks`.
            inherit (mcCluster.settings.kubernetes.services.ai.mission-control.collector) networks;
          };
        }
      ]
    else
      hostCollectorEntries;
  hostCollectorEntries = lib.concatMap (
    h:
    let
      col = (fedOf h).collector or { enable = false; };
      colUser = col.user or "sini";
    in
    lib.optional (col.enable or false) {
      name = "${colUser}.collector";
      value = {
        kind = "collector";
        identity = xl.spiffeOf trustDomain "collector" colUser;
        # null keeps lib.fleet's direct addressing; a list turns on derived observation routing.
        networks = col.networks or null;
      };
    }
  ) allHosts;

  # Service nodes: matrix-xmsg on hosts with rooms != [].
  serviceNodeEntries = lib.concatMap (
    h:
    let
      mx = mxOf h;
      port = mx.xmsgPort or 7791;
      owner = h.system-owner;
    in
    lib.optional ((mx.rooms or [ ]) != [ ]) {
      name = xl.nodeName h.name "matrix-xmsg";
      inherit owner;
      host = h;
      guardsGuard =
        (mx.screenMentions or false)
        || (mx.screenSolicited or false)
        || lib.any (r: r.screenMentions or false == true) (lib.attrValues (mx.roomRoutes or { }));
      value = {
        kind = "node";
        address = "${h.name}.ts.${trustDomain}:${toString port}";
        # `lan` only where the host has a static IPv4 (DHCP-only hosts have none);
        # `tailnet` names the primary address, so a collector can select either.
        addresses = {
          tailnet = "${h.name}.ts.${trustDomain}:${toString port}";
        }
        // lib.optionalAttrs (h.ipv4 != [ ]) { lan = "${builtins.head h.ipv4}:${toString port}"; };
        listenPort = port;
        identity = xl.spiffeOf trustDomain h.name "matrix-xmsg";
        # The node's name carries the service, not a user: lib.fleet (F5) reads its owner here.
        inherit owner;
      };
    }
  ) allHosts;

  # Cluster leaves: xmsg-gateway and genie-guard.
  allClusters = builtins.attrValues (den.clusters or { });

  ownerNodeOf = hn: "${hostByName.${hn}.system-owner}.${hn}";

  gatewayLeaves = lib.concatMap (
    cl:
    let
      gw = cl.settings.kubernetes.services.ai.xmsg-gateway or { enable = false; };
      hubs = map ownerNodeOf ([ gw.hub ] ++ (gw.extraHubs or [ ]));
      primaryHub = ownerNodeOf gw.hub;
      relayed = gw.relayed or [ ];
    in
    lib.optional (gw.enable or false) {
      name = "xmsg-gateway.xmsg-gateway";
      cluster = cl.name;
      inherit hubs primaryHub relayed;
      allow = [
        "send"
        "reply"
        "list"
      ];
      targets = null;
      node = {
        kind = "leaf";
        network = "lan";
        ca = "/etc/xmsg/tls/ca.crt";
        owner = userOfNode primaryHub;
      };
    }
  ) allClusters;

  guardLeaves = lib.concatMap (
    cl:
    let
      gg = cl.settings.kubernetes.services.ai.genie-guard or { enable = false; };
      hubs = map ownerNodeOf ([ gg.hub ] ++ (gg.devHubs or [ ]));
    in
    lib.optional (gg.enable or false) {
      name = "genie-guard.genie";
      cluster = cl.name;
      inherit hubs;
      primaryHub = ownerNodeOf gg.hub;
      relayed = [ ];
      allow = [ "reply" ];
      targets = [ "genie-guard" ];
      node = {
        kind = "leaf";
        network = "lan";
        ca = "/etc/xmsg/tls/ca.crt";
        owner = userOfNode (ownerNodeOf gg.hub);
        # Not relayed, so its observation goes through its hub (xmsg _fleet.nix F9e).
        observeHub = ownerNodeOf gg.hub;
      };
    }
  ) allClusters;

  # Mission Control's embedded send leaf (xmsg-design specs/xmsg/xmsg-mc-send-from-pod.md):
  # the pod sends as the service `mission-control` on its own leaf, hubbed like the gateway
  # and relayed to the same nodes (each relayed node accepts the hub's relays as a whole).
  # Not a route member: a route grants `list` and lets every member send to it.
  mcLeaves = lib.concatMap (
    cl:
    let
      mc = cl.settings.kubernetes.services.ai.mission-control.collector or { enable = false; };
      sl = mc.sendLeaf or { enable = false; };
    in
    lib.optional ((mc.enable or false) && (sl.enable or false)) {
      name = "mission-control.collector";
      cluster = cl.name;
      # Direct to each enrolled owner node it may send to (the gateway's pattern); the rest are
      # reached through the primary hub's relays.
      hubs = map ownerNodeOf ([ sl.hub ] ++ (sl.extraHubs or [ ]));
      primaryHub = ownerNodeOf sl.hub;
      relayed = sl.relayed or [ ];
      allow = [
        "send"
        "reply"
      ];
      targets = null;
      node = {
        kind = "leaf";
        network = "lan";
        ca = "/etc/xmsg-collector/mission-control-leaf/ca.crt";
        owner = userOfNode (ownerNodeOf sl.hub);
      };
    }
  ) allClusters;

  allLeaves = gatewayLeaves ++ guardLeaves ++ mcLeaves;

  # `<user>.<host>` -> `<user>`: a leaf is owned by the user whose node is its primary hub.
  userOfNode = n: builtins.head (lib.splitString "." n);

  nodes = builtins.listToAttrs (
    (map (e: {
      inherit (e) name value;
    }) userNodeEntries)
    ++ collectorEntries
    ++ (map (e: {
      inherit (e) name value;
    }) serviceNodeEntries)
    ++ (map (l: {
      inherit (l) name;
      value = l.node;
    }) allLeaves)
  );

  # Meshes: one per user with >= 2 nodes, plus one per trusted user pair.
  sameUserMeshes = lib.concatLists (
    lib.mapAttrsToList (
      _: entries:
      lib.optional (builtins.length entries >= 2) {
        members = map (e: e.name) entries;
        allow = [
          "send"
          "reply"
          "list"
        ];
      }
    ) userNodesByUser
  );

  usersWithNodes = lib.sort builtins.lessThan (builtins.attrNames userNodesByUser);
  trustedPairMeshes = lib.concatMap (
    a:
    lib.concatMap (
      b:
      lib.optional (a < b && xl.trusts den.users.registry a b) {
        members = map (e: e.name) (userNodesByUser.${a} ++ userNodesByUser.${b});
        allow = [
          "send"
          "reply"
          "list"
        ];
      }
    ) usersWithNodes
  ) usersWithNodes;

  meshes = sameUserMeshes ++ trustedPairMeshes;

  # Explicit grants:
  # 1. Collector observe grants (per-user filter: c == "${u}.collector"), and service nodes'
  #    grants to their owner's routed collector.
  # 2. Service node two-way grants with owner's nodes (allow = ["send" "reply"]).
  # 3. Leaf two-way grants with each hub (mailbox = true on hub -> leaf).
  collectorGrants = lib.concatMap (
    e:
    let
      obs = (fedOf e.host).observedBy or [ ];
      ownCols = lib.filter (c: c == "${e.user}.collector") obs;
    in
    map (c: {
      granter = e.name;
      grantee = c;
      grant = {
        allow = [
          "observe"
        ]
        # Mission Control drives this node's executor over federation.
        ++ lib.optionals (lib.elem e.name mcRemoteExecutorNodes) [
          "executor_observe"
          "execute"
          "approve"
          "live_view"
          "pane"
        ];
        # Harness transcripts and reply text for the owner's Mission Control (owner's
        # fleet-wide Mission Control grant, 2026-12-05).
        observeTranscript = true;
        # Session labels, so Mission Control's roster names sessions instead of
        # showing their UUIDs.
        observeLabels = true;
      };
    }) ownCols
  ) userNodeEntries;

  # Collectors with derived observation routing on (`networks` set). Service nodes join
  # observation only through these, so the fleet stays as it was until one is switched on.
  routedCollectors = map (c: c.name) (lib.filter (c: c.value.networks != null) collectorEntries);

  # A service node grants observe to its owner's collector when its host selects that
  # collector (federation.observedBy). Metadata only: no transcripts, since the service
  # carries other people's room messages.
  serviceCollectorGrants = lib.concatMap (
    svc:
    let
      c = "${svc.owner}.collector";
    in
    lib.optional
      (builtins.elem c ((fedOf svc.host).observedBy or [ ]) && builtins.elem c routedCollectors)
      {
        granter = svc.name;
        grantee = c;
        grant.allow = [ "observe" ];
      }
  ) serviceNodeEntries;

  serviceGrants = lib.concatMap (
    svc:
    let
      ownerNodes = userNodesByUser.${svc.owner} or [ ];
    in
    assert lib.assertMsg (lib.all (
      o: xl.trusts den.users.registry o.user svc.owner
    ) ownerNodes) "xmsg federation: untrusted service node ${svc.name} for owner ${svc.owner}.";
    lib.concatMap (o: [
      {
        granter = o.name;
        grantee = svc.name;
        grant = {
          allow = [
            "send"
            "reply"
          ];
        };
      }
      {
        granter = svc.name;
        grantee = o.name;
        grant = {
          allow = [
            "send"
            "reply"
            "list"
          ];
        };
      }
    ]) ownerNodes
  ) serviceNodeEntries;

  leafGrants = lib.concatMap (
    l:
    lib.concatMap (h: [
      {
        granter = h;
        grantee = l.name;
        grant = {
          mailbox = true;
          inherit (l) allow targets;
        };
      }
      {
        granter = l.name;
        grantee = h;
        grant = {
          inherit (l) allow;
        };
      }
    ]) l.hubs
  ) allLeaves;

  serviceGuardGrants = lib.concatMap (
    svc:
    lib.optionals (svc.guardsGuard && builtins.any (l: l.name == "genie-guard.genie") allLeaves) [
      {
        granter = svc.name;
        grantee = "genie-guard.genie";
        grant = {
          mailbox = true;
          allow = [ "reply" ];
          targets = [ "genie-guard" ];
        };
      }
      {
        granter = "genie-guard.genie";
        grantee = svc.name;
        grant = {
          allow = [ "reply" ];
        };
      }
    ]
  ) serviceNodeEntries;

  # Each owned leaf lets its owner's routed collector OBSERVE it, as service nodes do
  # (serviceCollectorGrants): observe only, no messaging or execution right.
  leafCollectorGrants = lib.concatMap (
    l:
    let
      c = "${l.node.owner}.collector";
    in
    lib.optional (builtins.elem c routedCollectors) {
      granter = l.name;
      grantee = c;
      grant.allow = [ "observe" ];
    }
  ) allLeaves;

  allGrantPairs =
    collectorGrants
    ++ serviceCollectorGrants
    ++ serviceGrants
    ++ leafGrants
    ++ serviceGuardGrants
    ++ leafCollectorGrants;
  grants = lib.foldl' (
    acc: g:
    acc
    // {
      ${g.granter} = (acc.${g.granter} or { }) // {
        ${g.grantee} = g.grant;
      };
    }
  ) { } allGrantPairs;

  relays = builtins.listToAttrs (
    lib.concatMap (
      l:
      lib.optional (l.relayed != [ ]) {
        name = l.name;
        value = {
          via = l.primaryHub;
          to = l.relayed;
        };
      }
    ) allLeaves
  );
  # Transparent routing (xmsg routes.<hub>): the nodes a gateway leaf already reaches through
  # its primary hub (`relayed`) also send to the gateway, and to each other, through that hub.
  # One policy for the whole route: any sender, any local target, send, reply and list
  # (route members see each other's recipients).
  routes = builtins.listToAttrs (
    lib.concatMap (
      l:
      lib.optional (l.relayed != [ ]) {
        name = l.primaryHub;
        value = {
          members = l.relayed ++ [ l.name ];
          allow = [
            "send"
            "reply"
            "list"
          ];
        };
      }
    ) gatewayLeaves
  );
in
{
  options.xmsg.fleet = lib.mkOption {
    type = inputs.xmsg.lib.fleet.type;
    description = "Fleet topology value derived from den.hosts, den.users.registry, services, and den.clusters.";
  };

  options.xmsg.leafClusters = lib.mkOption {
    type = lib.types.attrsOf lib.types.str;
    description = "Cluster name for each fleet leaf node, used by host firewall rules.";
  };

  config.xmsg.fleet = {
    inherit
      trustDomain
      nodes
      meshes
      grants
      relays
      routes
      ;
    ca = rootCa;
  };

  config.xmsg.leafClusters = builtins.listToAttrs (
    map (l: {
      name = l.name;
      value = l.cluster;
    }) allLeaves
  );
}
