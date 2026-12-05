# Mission Control's name, mc.json64.dev, served by the cluster gateway and routed to the
# fleet-observer collector on its host (services/ai/mission-control.nix, a
# gateway-upstreams "https" record). Public like the cluster's other names (owner, 2026-12-05).
{
  den.aspects.kubernetes.services.ai.mission-control = {
    served-domains = { cluster, ... }: cluster.servedDomains [ "mc" ];
  };
}
