# Upload geography: collect slskd peer locations and provide the Perses map panel.
{
  config,
  lib,
  ...
}: let
  media = config.fleet.media;
  service = config.fleet.services.slskd;
  mediaVm = config.fleet.microvms.radon-media;
  nodeExporterTextfileDir = config.fleet.monitoring.textfileDir;
  webPort = 5030;
  # Loopback only: slskd sends upload events to the observer on this host.
  peerObserverPort = 5031;
in {
  fleet.aspects.slskd-map.hosts = [media.host];
  fleet.aspects.slskd-map-panel.hosts = [config.fleet.services.Perses.host];

  flake.modules.nixos.slskd-map = {
    lib,
    pkgs,
    ...
  }: let
    ipLocationDatabaseDir = "/var/lib/ip-location-db";
    ipLocationDatabase = "${ipLocationDatabaseDir}/geolite2-city-ipv4.mmdb";
    peerObserverStateDir = "/var/lib/slskd-peer-observer";
    peerObserverState = "${peerObserverStateDir}/uploads.json";
    peerObserverMetrics = "${nodeExporterTextfileDir}/slskd-upload-peers.prom";
    peerObserverApi = "http://127.0.0.1:${toString webPort}${service.basePath}";
    ipLocationUrl = "https://github.com/sapics/ip-location-db/releases/download/latest/geolite2-city-ipv4.mmdb";
    ipLocationChecksumUrl = "https://github.com/sapics/ip-location-db/releases/download/checksum/geolite2-city-ipv4.mmdb.sha256";
    pythonProgram = name: source:
      pkgs.writers.writePython3Bin name {
        libraries = [pkgs.python3Packages.maxminddb];
        flakeIgnore = ["E501" "W503"];
      } (builtins.readFile source);
    ipLocationUpdater = pythonProgram "update-ip-location-db" ./ip-location-db-update.py;
    peerObserver = pythonProgram "upload-peer-observer" ./upload-peer-observer.py;
  in {
    # Remove textfiles left by the retired conntrack-based observer.
    systemd.tmpfiles.rules = [
      "r ${nodeExporterTextfileDir}/slskd-peer-observer.prom"
      "r ${peerObserverStateDir}/state.json"
    ];

    systemd.services.ip-location-db-update = {
      description = "Refresh the GeoLite2 IPv4 city MMDB from sapics/ip-location-db";
      wantedBy = ["multi-user.target"];
      wants = ["network-online.target"];
      after = ["network-online.target"];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = ''
          ${lib.getExe ipLocationUpdater}    \
            --database ${ipLocationDatabase} \
            --url ${ipLocationUrl}           \
            --checksum-url ${ipLocationChecksumUrl}
        '';
        StateDirectory = "ip-location-db";
        StateDirectoryMode = "0755";
        UMask = "0022";
        PrivateTmp = true;
        TimeoutStartSec = "30min";
      };
    };

    systemd.timers.ip-location-db-update = {
      description = "Refresh the IP geolocation database weekly";
      wantedBy = ["timers.target"];
      timerConfig = {
        OnCalendar = "weekly";
        RandomizedDelaySec = "6h";
        Persistent = true;
      };
    };

    # Resolve the uploading username through slskd while the peer is connected
    # and store only its approximate geographic cell.
    systemd.services.slskd-upload-peer-observer = {
      description = "Export geographic cells for the peers slskd uploads to";
      wantedBy = ["multi-user.target"];
      after = [mediaVm.unit "ip-location-db-update.service"];
      serviceConfig = {
        ExecStart = "${lib.getExe peerObserver} --listen 127.0.0.1:${toString peerObserverPort} --api ${peerObserverApi} --service slskd --database ${ipLocationDatabase} --state ${peerObserverState} --metrics ${peerObserverMetrics}";
        DynamicUser = true;
        StateDirectory = "slskd-peer-observer";
        SupplementaryGroups = ["node-exporter"];
        ReadOnlyPaths = [ipLocationDatabase];
        ReadWritePaths = [nodeExporterTextfileDir];
        Restart = "always";
        RestartSec = "5s";
      };
    };
  };

  fleet.monitoring.dashboards.slskd = let
    perses = import ../../../perses/_lib.nix {inherit lib;};
    inherit (perses) query timeSeries gauge stat thresholds colors group;

    node = "host=\"${media.host}\"";

    # `last_over_time` rather than a bare selector, so these still resolve when
    # the dashboard is queried between upload events and the heartbeat's last
    # push happens to fall outside the default lookback.
    latest = metric: "max(last_over_time(${metric}{${node}}[10m]))";
    window = metric: range: "max(increase(${metric}{${node}}[${range}]))";

    uploaded = range:
      stat {
        name = "Uploaded (${range})";
        queries = [(query {expr = window "slskd_upload_bytes_total" range;})];
        unit = "bytes";
        decimals = 1;
      };
    files = range:
      stat {
        name = "Files (${range})";
        queries = [(query {expr = window "slskd_upload_files_total" range;})];
        unit = "decimal";
        decimals = 0;
      };
  in {
    title = "Soulseek";

    panels = {
      peer_map = let
        perses = import ../../../perses/_lib.nix {inherit lib;};
        node = "host=\"${media.host}\"";
        cell = metric: perses.query {expr = "${metric}{${node},service=\"slskd\"}";};
      in
        perses.panel {
          kind = "WorldMap";
          name = "Upload destinations";
          description = ''
            Peers that finished downloading something from the library during
            the selected time range -- not every peer slskd spoke to. Locations
            are approximate GeoLite2 city centroids supplied by
            sapics/ip-location-db, rounded to half a degree, so one dot is a
            neighborhood rather than a peer. The counts a dot reports on hover
            are all-time totals to that location, not totals for the selected
            range, which only decides whether the dot is drawn at all. Average
            upload speed is the mean of completed uploads with a reported speed
            to that cell, accumulated since speed tracking was enabled.

            Drag to pan and click the map before using the wheel to zoom. The
            basemap tiles are fetched by the browser from OpenStreetMap, so viewing
            this panel tells them which part of the world is being looked at;
            nothing about the peers themselves leaves the homelab.
          '';
          # The first query places the dots; the rest annotate the same cell.
          queries = [
            (cell "service_upload_peer_last_seen_seconds")
            (cell "service_upload_peer_files_total")
            (cell "service_upload_peer_bytes_total")
            (cell "service_upload_peer_average_speed_bytes_per_second")
          ];
          spec = {
            valueMode = "timestamp";
            groupLabel = "cell";
            querySettings = [
              {
                queryIndex = 0;
                name = "Last upload";
                unit = "timestamp";
              }
              {
                queryIndex = 1;
                name = "Files";
                unit = "decimal";
              }
              {
                queryIndex = 2;
                name = "Sent";
                unit = "bytes";
                decimals = 1;
              }
              {
                queryIndex = 3;
                name = "Avg upload speed";
                unit = "bytes/sec";
                decimals = 1;
              }
            ];
          };
        };

      uploaded_24h = uploaded "24h";
      files_24h = files "24h";
      uploaded_7d = uploaded "7d";
      files_7d = files "7d";

      uploaded_total = stat {
        name = "Uploaded (all time)";
        queries = [(query {expr = latest "slskd_upload_bytes_total";})];
        unit = "bytes";
        decimals = 1;
      };

      files_total = stat {
        name = "Files (all time)";
        queries = [(query {expr = latest "slskd_upload_files_total";})];
        unit = "decimal";
        decimals = 0;
      };

      library_size = stat {
        name = "Library size";
        queries = [(query {expr = latest "slskd_library_bytes";})];
        unit = "bytes";
        decimals = 1;
      };

      share = gauge {
        name = "Uploaded share";
        description = "All-time uploaded bytes as a share of the shared library's size, i.e. how much of the library has been sent out at least once over. The gauge caps at 100%; the figure itself can exceed it.";
        queries = [
          (query {
            expr = "100 * ${latest "slskd_upload_bytes_total"} / ${latest "slskd_library_bytes"}";
          })
        ];
        unit = "percent";
        decimals = 1;
        max = 100;
        thresholds = thresholds [
          {
            value = 0;
            color = colors.blue;
          }
          {
            value = 50;
            color = colors.green;
          }
        ];
      };

      upload_rate = timeSeries {
        name = "Upload throughput";
        description = ''
          Outbound traffic on ${media.host}'s physical interface. Scraped
          continuously (unlike the event-driven `slskd_upload_bytes_total`
          push), so the line keeps moving between uploads instead of going
          stale. Excludes tailscale0 the same way the fleet overview's network
          panel does, since slskd's Soulseek peers aren't reached over the
          tailnet.
        '';
        queries = [
          (query {
            expr = "sum(rate(node_network_transmit_bytes_total{${node},device!~\"lo|tailscale0\"}[$__rate_interval]))";
            legend = "${media.host} tx";
          })
        ];
        unit = "bytes/sec";
        min = 0;
      };

      upload_volume = timeSeries {
        name = "Uploaded bytes";
        description = ''
          How much slskd finished sending, as a bar per time bucket rather than
          a rate: an upload completes at an instant, so dividing it by a window
          would report a throughput that was never actually sustained. Zooming
          out widens the buckets, which merges nearby uploads into one bar.
        '';
        queries = [
          (query {
            expr = "increase(slskd_upload_bytes_total{${node}}[$__rate_interval])";
            legend = "uploaded";
          })
        ];
        unit = "bytes";
        min = 0;
        visual.display = "bar";
        querySettings = [
          {
            queryIndex = 0;
            colorMode = "fixed";
            colorValue = colors.orange;
          }
        ];
      };
    };

    layouts = [
      ((import ../../../perses/_lib.nix {inherit lib;}).group {
        title = "Upload geography";
        items = [
          {
            panel = "peer_map";
            width = 24;
            height = 14;
          }
        ];
      })
      (group {
        title = "Uploads";
        items = [
          {
            panel = "uploaded_24h";
            width = 6;
            height = 5;
          }
          {
            panel = "files_24h";
            width = 6;
            height = 5;
          }
          {
            panel = "uploaded_7d";
            width = 6;
            height = 5;
          }
          {
            panel = "files_7d";
            width = 6;
            height = 5;
          }
          {
            panel = "uploaded_total";
            width = 6;
            height = 5;
          }
          {
            panel = "files_total";
            width = 6;
            height = 5;
          }
          {
            panel = "library_size";
            width = 6;
            height = 5;
          }
          {
            panel = "share";
            width = 6;
            height = 5;
          }
        ];
      })

      (group {
        title = "Upload activity";
        items = [
          {
            panel = "upload_rate";
            width = 12;
            height = 9;
          }
          {
            panel = "upload_volume";
            width = 12;
            height = 9;
          }
        ];
      })
    ];
  };

  flake.modules.nixos.slskd-map-panel = {pkgs, ...}: {
    services.perses.settings.plugin.archive_path = pkgs.symlinkJoin {
      name = "perses-plugin-archive-with-map";
      paths = [pkgs.perses.pluginsArchive (pkgs.callPackage ./_plugin {})];
    };
  };
}
