# Mission Control's name, mc.json64.dev, served by the cluster gateway and routed to the
# fleet-observer collector on its host (services/ai/mission-control.nix, a
# gateway-upstreams "https" record). Internal DNS only: no public record.
{
  den.aspects.kubernetes.services.ai.mission-control = {
    served-domains = { cluster, ... }: cluster.servedDomains [ "mc" ] // { public = null; };
  };
}
