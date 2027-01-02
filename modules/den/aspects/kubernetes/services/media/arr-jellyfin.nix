# Sonarr and Radarr tell Jellyfin about each import, upgrade, rename and delete.
#
# Jellyfin's file watching cannot see them: the library is NFS, and inotify reports only
# changes made through the same mount. Without this, new files wait for the next library
# scan (every 12 hours, which stays as the backstop).
#
# A PostSync Job keeps one "Emby / Jellyfin" connection in each app. Jellyfin's keys all
# carry admin rights, so each app gets its own, made through Jellyfin's API with jellarr's
# key and named after the app, and can be revoked alone.
#
# The Job's network edges, and the apps' to Jellyfin, are in network-policy.nix.
let
  name = "arr-jellyfin";

  declared = {
    jellyfin = {
      host = "jellyfin.media.svc";
      port = 8096;
    };
    connection = "Jellyfin";
    # The same NFS export, where the apps and where Jellyfin mount it.
    mapFrom = "/data/media";
    mapTo = "/mnt/data/media";
    apps = {
      sonarr = "http://sonarr.media.svc:8989";
      radarr = "http://radarr.media.svc:7878";
    };
    # Custom scripts whose files (/config/extended/) are gone, failing on every import.
    retiredScripts = [
      "DailySeriesEpisodeTrimmer.bash"
      "Extras.bash"
      "PlexNotify.bash"
      "TdarrScan.bash"
    ];
  };

  script = ''
    import json, sys, time, urllib.error, urllib.request

    with open("/config/declared.json") as f:
        D = json.load(f)
    JELLYFIN = f"http://{D['jellyfin']['host']}:{D['jellyfin']['port']}"
    EVENTS = [
        "onDownload", "onUpgrade", "onRename",
        "onSeriesDelete", "onEpisodeFileDelete", "onEpisodeFileDeleteForUpgrade",
        "onMovieDelete", "onMovieFileDelete", "onMovieFileDeleteForUpgrade",
    ]


    def secret(name):
        with open(f"/secrets/{name}") as f:
            return f.read().strip()


    def call(method, url, headers, body=None):
        data = None if body is None else json.dumps(body).encode()
        req = urllib.request.Request(url, data=data, method=method,
                                     headers={"Content-Type": "application/json", **headers})
        try:
            with urllib.request.urlopen(req, timeout=60) as r:
                raw = r.read()
                return json.loads(raw) if raw else None
        except urllib.error.HTTPError as e:
            # Only the field and the reason: a validation error's attemptedValue can be the key.
            try:
                why = [f"{v['propertyName']}: {v['errorMessage']}" for v in json.loads(e.read())]
            except (ValueError, KeyError, TypeError):
                why = "no validation detail"
            sys.exit(f"{method} {url}: HTTP {e.code}: {why}")


    def wait(url, headers):
        for _ in range(90):
            try:
                with urllib.request.urlopen(urllib.request.Request(url, headers=headers), timeout=10):
                    return
            except OSError:
                time.sleep(5)
        sys.exit(f"{url}: not answering")


    def jellyfin_key(app):
        auth = {"Authorization": f'MediaBrowser Token="{secret("jellyfin")}"'}

        def find():
            keys = call("GET", f"{JELLYFIN}/Auth/Keys", auth)["Items"]
            return next((k["AccessToken"] for k in keys if k.get("AppName") == app), None)

        key = find()
        if key is None:
            call("POST", f"{JELLYFIN}/Auth/Keys?app={app}", auth)
            print(f"{app}: made its Jellyfin key")
            key = find()
        return key or sys.exit(f"{app}: Jellyfin did not keep the new key")


    wait(f"{JELLYFIN}/health", {})
    for app, base in D["apps"].items():
        api, auth = f"{base}/api/v3/notification", {"X-Api-Key": secret(app)}
        wait(f"{base}/api/v3/system/status", auth)
        existing = call("GET", api, auth)

        for n in existing:
            if n["implementation"] == "CustomScript" and n["name"] in D["retiredScripts"]:
                call("DELETE", f"{api}/{n['id']}", auth)
                print(f"{app}: removed the script entry {n['name']}")

        current = next((n for n in existing
                        if n["implementation"] == "MediaBrowser" and n["name"] == D["connection"]), None)
        want = current or next(s for s in call("GET", f"{api}/schema", auth)
                               if s["implementation"] == "MediaBrowser")
        want["name"] = D["connection"]
        for event in EVENTS:
            if event in want:
                want[event] = True
        values = {
            "host": D["jellyfin"]["host"],
            "port": D["jellyfin"]["port"],
            "useSsl": False,
            "apiKey": jellyfin_key(app),
            # Emby's on-screen messages; Jellyfin has no such endpoint.
            "notify": False,
            "updateLibrary": True,
            "mapFrom": D["mapFrom"],
            "mapTo": D["mapTo"],
        }
        missing = values.keys() - {f["name"] for f in want["fields"]}
        if missing:
            sys.exit(f"{app}: its Jellyfin connection has no {sorted(missing)}")
        for field in want["fields"]:
            if field["name"] in values:
                field["value"] = values[field["name"]]
        # Saving runs the app's own connection test, so a bad key or blocked path fails here.
        if current:
            call("PUT", f"{api}/{current['id']}", auth, want)
        else:
            call("POST", api, auth, want)
        print(f"{app}: Jellyfin connection {'updated' if current else 'created'} and tested")
  '';
in
{
  den.aspects.kubernetes.services.media.arr-jellyfin.k8s-manifests =
    { images, ... }:
    {
      applications.${name} = {
        namespace = "media";

        resources = {
          configMaps.${name}.data = {
            "connect.py" = script;
            "declared.json" = builtins.toJSON declared;
          };

          jobs.${name} = {
            metadata.annotations = {
              "argocd.argoproj.io/hook" = "PostSync";
              "argocd.argoproj.io/hook-delete-policy" = "BeforeHookCreation";
            };
            spec = {
              backoffLimit = 6;
              template = {
                metadata.labels."app.kubernetes.io/name" = name;
                spec = {
                  restartPolicy = "OnFailure";
                  automountServiceAccountToken = false;
                  enableServiceLinks = false;
                  # The Secrets' files are root-owned; fsGroup makes them readable (0440).
                  securityContext = {
                    runAsNonRoot = true;
                    runAsUser = 65534;
                    runAsGroup = 65534;
                    fsGroup = 65534;
                    seccompProfile.type = "RuntimeDefault";
                  };
                  containers = [
                    {
                      name = "connect";
                      image = "${images."library/python".repository}@${images."library/python".digest}";
                      command = [
                        "python3"
                        "/config/connect.py"
                      ];
                      securityContext = {
                        allowPrivilegeEscalation = false;
                        readOnlyRootFilesystem = true;
                        capabilities.drop = [ "ALL" ];
                      };
                      volumeMounts = [
                        {
                          name = "config";
                          mountPath = "/config";
                          readOnly = true;
                        }
                        {
                          name = "secrets";
                          mountPath = "/secrets";
                          readOnly = true;
                        }
                      ];
                    }
                  ];
                  volumes = [
                    {
                      name = "config";
                      configMap.name = name;
                    }
                    {
                      name = "secrets";
                      projected = {
                        defaultMode = 288;
                        sources = [
                          {
                            secret = {
                              name = "media-arr-api-keys";
                              items =
                                map
                                  (app: {
                                    key = app;
                                    path = app;
                                  })
                                  [
                                    "sonarr"
                                    "radarr"
                                  ];
                            };
                          }
                          # jellarr's key (kubernetes/services/media/jellyfin.nix).
                          {
                            secret = {
                              name = "jellyfin-secrets";
                              items = [
                                {
                                  key = "api-key";
                                  path = "jellyfin";
                                }
                              ];
                            };
                          }
                        ];
                      };
                    }
                  ];
                };
              };
            };
          };
        };
      };
    };
}
