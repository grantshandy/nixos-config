# Upload geography: collect slskd peer locations and provide the Perses map panel.
{config, lib, ...}: let
  media = config.fleet.media;
  service = config.fleet.services.slskd;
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
    python = pkgs.python314.withPackages (ps: [ps.maxminddb]);

    pythonProgram = name: source:
      pkgs.writeTextFile {
        inherit name;
        destination = "/bin/${name}";
        executable = true;
        text =
          lib.replaceStrings
          ["#!/usr/bin/env python3"]
          ["#!${lib.getExe python}"]
          (builtins.readFile source);
      };
    ipLocationUpdater = pythonProgram "update-ip-location-db" ./ip-location-db-update.py;
    peerObserver = pythonProgram "upload-peer-observer" ./upload-peer-observer.py;
  in {
    services.slskd.settings.integrations.webhooks.upload-peer-geo = {
      on = ["UploadFileComplete"];
      call.url = "http://127.0.0.1:${toString peerObserverPort}/";
      timeout = 5000;
      retry.attempts = 3;
    };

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
      after = ["slskd.service" "ip-location-db-update.service"];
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

  fleet.monitoring.dashboards.slskd.panels.peer_map = let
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

  fleet.monitoring.dashboards.slskd.layouts = [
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
  ];

  flake.modules.nixos.slskd-map-panel = {pkgs, ...}: {
    services.perses.settings.plugin.archive_path = pkgs.symlinkJoin {
      name = "perses-plugin-archive-with-map";
      paths = [pkgs.perses.pluginsArchive (pkgs.callPackage ./_plugin {})];
    };
  };
}
