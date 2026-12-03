# The GitLab CI runner, which stages builds on its host's extra storage.
{
  config,
  lib,
  ...
}: let
  runnerTag = "ci";

  # The machines the aspect below enrols, which is also what to scrape and what
  # the dashboard describes -- so none of the three can drift from the others.
  runnerHosts =
    config.fleet.hosts
    |> lib.filterAttrs (_: host: lib.elem runnerTag host.tags)
    |> lib.attrNames;

  # Named here rather than in the metrics store, because it is this file's
  # queries that select on it.
  scrapeJob = "ci-jobs";
in {
  fleet.aspects.gitlab-runner.tags = [runnerTag];

  # Job state has to be sampled far more often than the fleet-wide scrape, or a
  # short build never shows up at all.
  fleet.monitoring.scrapeJobs.${scrapeJob} = {
    hosts = runnerHosts;
    interval = "5s";
    collectors = ["textfile"];
    keepMetrics = ["gitlab_runner_.*"];
  };

  flake.modules.nixos.gitlab-runner = ({
    storageRoots,
    nodeExporterTextfileDir,
  }: {
    config,
    lib,
    pkgs,
    utils,
    ...
  }: let
    tokenFile = ../../secrets/gitlab-runner-token.age;
    tokenAvailable = builtins.pathExists tokenFile;

    ciName = "uofu-ci";
    hostName = config.networking.hostName;
    podmanRuntimeDir = "/run/${ciName}-podman";
    # The runner follows the "ci" tag, so its build tree comes from whichever
    # machine it landed on rather than from the media pool it used to borrow.
    storageRoot =
      storageRoots.${hostName}
      or (throw "CI host '${hostName}' is missing from the fleet storage registry");

    # That root is not necessarily its own filesystem: on a host with no spare
    # drive it is just a directory on /. Depend on a mount unit only when one
    # exists, or the units below would wait forever on a `.mount` that systemd
    # never generates. The `RequiresMountsFor` already on each unit covers both
    # shapes, resolving to the real mount or to `-.mount`.
    storageMountUnits =
      lib.optional (builtins.hasAttr storageRoot config.fileSystems)
      "${utils.escapeSystemdPath storageRoot}.mount";

    runnerBuildDir = "${storageRoot}/gitlab-runner-builds";
    runnerCacheDir = "${storageRoot}/gitlab-runner-cache";
    gitlabCacheDir = "${runnerCacheDir}/gitlab";
    podmanDataDir = "${runnerCacheDir}/podman";
    podmanNetworkDir = "${podmanDataDir}/networks";
    podmanTmpDir = "${podmanRuntimeDir}/tmp";
    legacyPodmanTmpDir = "${runnerCacheDir}/podman-tmp";
    containerNixDir = "${runnerCacheDir}/nix-container";
    podmanSocket = "${podmanRuntimeDir}/podman.sock";
    podmanRunRoot = "${podmanRuntimeDir}/storage";
    podmanPackage = config.virtualisation.podman.package;
    podmanStorageConfig = pkgs.writeText "${ciName}-storage.conf" ''
      [storage]
      driver = "overlay"
      graphroot = "${podmanDataDir}"
      runroot = "${podmanRunRoot}"
    '';
    podmanRuntimeSetup = pkgs.writeShellApplication {
      name = "${ciName}-podman-runtime-setup";
      runtimeInputs = [pkgs.coreutils pkgs.diffutils];
      text = ''
        # Podman keeps this legacy tmpdir in its persistent database. Its alive
        # marker survives reboots even though the current runroot is under /run.
        if [[ -f ${legacyPodmanTmpDir}/alive ]] \
          && ! cmp --silent /proc/sys/kernel/random/boot_id ${legacyPodmanTmpDir}/alive; then
          rm -rf ${podmanRunRoot} ${legacyPodmanTmpDir}
        fi

        install -d -m 0750 -o root -g gitlab-runner ${podmanRuntimeDir}
        install -d -m 0700 -o root -g root \
          ${podmanDataDir} \
          ${podmanNetworkDir} \
          ${podmanRunRoot} \
          ${podmanTmpDir}
      '';
    };
    nixImageDigest = "sha256:a3b3e3eb3883e5af5327757c5304c0093426a0d11c58a9056df46cfefe30319e";
    nixImage = "nixos/nix@${nixImageDigest}";
    nixSeedMarker = ".uofu-ci-store-db-seeded-${builtins.substring 7 12 nixImageDigest}";
    legacyNixSeedMarker = ".uofu-ci-seeded-${builtins.substring 7 12 nixImageDigest}";
    cargoTargetDir = "${runnerCacheDir}/auxq-cargo-target";
    androidCargoTargetDir = "${runnerCacheDir}/auxq-android-cargo-target";
    cargoHomeDir = "${runnerCacheDir}/auxq-cargo-home";
    gradleHomeDir = "${runnerCacheDir}/auxq-gradle-home";
    pnpmStoreDir = "${runnerCacheDir}/pnpm-store";
    nixBuildDir = "${runnerCacheDir}/auxq-nix-build";
    nixXdgCacheDir = "${runnerCacheDir}/auxq-nix-xdg-cache";
    nixTmpDir = "${runnerCacheDir}/auxq-nix-tmp";
    # The host's loopback cache proxy is not reachable from job containers.
    ciSubstituters =
      config.nix.settings.substituters
      |> lib.filter (url: !(lib.hasPrefix "http://127.0.0.1:6000/" url));
    ciTrustedPublicKeys = config.nix.settings.trusted-public-keys;

    podmanSetup = pkgs.writeShellApplication {
      name = "${ciName}-podman-setup";
      runtimeInputs = [pkgs.coreutils pkgs.findutils podmanPackage];
      text = ''
        podman=(podman --remote --url unix://${podmanSocket})

        if ! "''${podman[@]}" image inspect ${nixImage} >/dev/null 2>&1; then
          "''${podman[@]}" pull ${nixImage}
        fi

        # Persist the store and its validity database without replacing all of
        # /nix. A whole-/nix mount hides the image-owned profiles that provide
        # sh and the basic tools GitLab Runner needs before the job can begin.
        # Re-seed when the pinned image changes so its profile targets are
        # guaranteed to exist in the persistent store.
        if [ ! -e ${containerNixDir}/${nixSeedMarker} ]; then
          if {
            [ -e ${containerNixDir}/${legacyNixSeedMarker} ] ||
            [ -e ${containerNixDir}/.uofu-ci-seeded ]
          } && [ -d ${containerNixDir}/store ] && [ -d ${containerNixDir}/var/nix/db ]; then
            # Migrate the previous whole-/nix layout without discarding its cache.
            mv ${containerNixDir}/var/nix/db ${containerNixDir}/db
            rm -rf ${containerNixDir}/var
            touch ${containerNixDir}/${nixSeedMarker}
          else
            find ${containerNixDir} -mindepth 1 -delete
            "''${podman[@]}" run --rm \
              --entrypoint /bin/sh \
              --volume ${containerNixDir}:/ci-nix \
              ${nixImage} \
              -euc '
                cp -a /nix/store /ci-nix/store
                cp -a /nix/var/nix/db /ci-nix/db
                touch /ci-nix/${nixSeedMarker}
              '
          fi
        fi

        "''${podman[@]}" run --rm \
          --entrypoint /bin/sh \
          --volume ${containerNixDir}/store:/nix/store \
          --volume ${containerNixDir}/db:/nix/var/nix/db \
          ${nixImage} \
          -euc 'command -v sh grep mkdir nix >/dev/null; nix --extra-experimental-features nix-command store verify --all --no-contents --no-trust'
      '';
    };

    runnerMetricsPort = 9252;

    jobMetrics = pkgs.writeShellApplication {
      name = "${ciName}-job-metrics";
      runtimeInputs = with pkgs; [coreutils curl gawk jq];
      text = ''
        metrics_url="http://127.0.0.1:${toString runnerMetricsPort}/metrics"
        socket="${podmanSocket}"
        output="${nodeExporterTextfileDir}/gitlab-runner.prom"
        interval=2

        running=0
        started=0
        finished=0
        job_id=""
        labels=""
        misses=0

        # Resume the recorded timestamps so restarting this service does not look
        # like a job boundary.
        if [[ -r "$output" ]]; then
          started="$(awk '$1 == "gitlab_runner_job_last_started_timestamp_seconds" { print $2 }' "$output")"
          finished="$(awk '$1 == "gitlab_runner_job_last_finished_timestamp_seconds" { print $2 }' "$output")"
        fi
        [[ "$started" =~ ^[0-9]+$ ]] || started=0
        [[ "$finished" =~ ^[0-9]+$ ]] || finished=0

        write_metrics() {
          local temporary
          temporary="$(mktemp --tmpdir="${nodeExporterTextfileDir}" .gitlab-runner.prom.XXXXXX)"
          {
            printf '%s\n' \
              '# HELP gitlab_runner_job_running Whether GitLab Runner is executing a job (1) or idle (0).' \
              '# TYPE gitlab_runner_job_running gauge' \
              "gitlab_runner_job_running $running" \
              '# HELP gitlab_runner_job_last_started_timestamp_seconds Unix time the most recent GitLab Runner job started.' \
              '# TYPE gitlab_runner_job_last_started_timestamp_seconds gauge' \
              "gitlab_runner_job_last_started_timestamp_seconds $started" \
              '# HELP gitlab_runner_job_last_finished_timestamp_seconds Unix time the most recent GitLab Runner job finished.' \
              '# TYPE gitlab_runner_job_last_finished_timestamp_seconds gauge' \
              "gitlab_runner_job_last_finished_timestamp_seconds $finished"
            if [[ -n "$labels" ]]; then
              printf '%s\n' \
                '# HELP gitlab_runner_job_info The GitLab Runner job currently executing; absent when idle.' \
                '# TYPE gitlab_runner_job_info gauge' \
                "gitlab_runner_job_info{$labels} 1"
            fi
          } > "$temporary"
          chmod 0644 "$temporary"
          mv --force "$temporary" "$output"
        }

        # Prints 1 when the runner reports any active job, otherwise 0. An
        # unreachable endpoint means the runner is stopped, so nothing is running.
        sample() {
          local body
          if ! body="$(curl --silent --fail --max-time 5 "$metrics_url")"; then
            echo 0
            return
          fi
          awk '/^gitlab_runner_jobs[{ ]/ && $NF > 0 { found = 1 } END { print found + 0 }' <<<"$body"
        }

        podman_get() {
          curl --silent --fail --max-time 5 --unix-socket "$socket" "$@"
        }

        # Prints "<job id> <container id>" for a container that belongs to the active
        # job. Only the label list is read here, never container environments.
        find_job() {
          podman_get --get \
            --data-urlencode 'filters={"label":["com.gitlab.gitlab-runner.managed=true"]}' \
            http://localhost/containers/json \
            | jq --raw-output '
              map(select(.Labels["com.gitlab.gitlab-runner.type"] | . == "build" or . == "predefined"))
              | first // empty
              | "\(.Labels["com.gitlab.gitlab-runner.job.id"]) \(.Id)"
            '
        }

        # Prints the gitlab_runner_job_info label set for one container. Only four CI
        # variables are read from its environment; everything else is discarded.
        job_labels() {
          podman_get "http://localhost/containers/$1/json" | jq --raw-output '
            def esc: gsub("\\\\"; "\\\\") | gsub("\""; "\\\"") | gsub("\n"; "\\n");
            def ci($name):
              (.Config.Env // [] | map(select(startswith($name + "="))) | first // "")
              | sub("^[^=]*="; "")
              | esc;
            "job_id=\"\(ci("CI_JOB_ID"))\",job_name=\"\(ci("CI_JOB_NAME"))\",project=\"\(ci("CI_PROJECT_PATH"))\",pipeline_id=\"\(ci("CI_PIPELINE_ID"))\""
          '
        }

        # Never leave a stale "running" sample behind when this service stops.
        mark_idle() {
          running=0
          labels=""
          write_metrics
        }
        trap mark_idle EXIT
        trap 'exit 0' INT TERM

        running="$(sample)"
        write_metrics

        while true; do
          sleep "$interval"
          current="$(sample)"
          now="$(date +%s)"
          changed=0

          if [[ "$current" != "$running" ]]; then
            changed=1
            if [[ "$current" == 1 ]]; then
              started="$now"
              misses=0
              echo "GitLab Runner job started at $now"
            else
              finished="$now"
              job_id=""
              labels=""
              echo "GitLab Runner job finished at $now"
            fi
            running="$current"
          fi

          if [[ "$running" == 1 ]]; then
            found="$(find_job || true)"
            if [[ -n "$found" ]]; then
              misses=0
              if [[ "''${found%% *}" != "$job_id" ]]; then
                # A different job id while the runner never went idle means the next
                # job followed immediately; split the boundary here.
                if [[ -n "$job_id" && "$job_id" != unknown ]]; then
                  finished="$now"
                  started="$now"
                fi
                job_id="''${found%% *}"
                container="''${found#* }"
                labels=""
                if [[ "$container" =~ ^[0-9a-f]+$ ]]; then
                  labels="$(job_labels "$container" || true)"
                fi
                if [[ -z "$labels" ]]; then
                  labels="job_id=\"$job_id\",job_name=\"\",project=\"\",pipeline_id=\"\""
                fi
                echo "GitLab Runner job $job_id: $labels"
                changed=1
              fi
            elif [[ -z "$job_id" ]]; then
              # The job's containers usually appear within a few seconds. If they
              # never do, publish it without details rather than not at all.
              misses=$((misses + 1))
              if [[ "$misses" -ge 15 ]]; then
                job_id="unknown"
                labels='job_id="unknown",job_name="",project="",pipeline_id=""'
                changed=1
              fi
            fi
          fi

          if [[ "$changed" == 1 ]]; then
            write_metrics
          fi
        done
      '';
    };
  in
    lib.mkIf tokenAvailable {
      age.secrets.gitlab-runner-token.file = tokenFile;

      virtualisation.podman.enable = true;

      users.groups.gitlab-runner = {};
      users.users.gitlab-runner = {
        isSystemUser = true;
        group = "gitlab-runner";
        home = "/var/lib/gitlab-runner";
      };

      systemd.tmpfiles.rules = [
        "d ${podmanRuntimeDir} 0750 root gitlab-runner -"
        "d ${runnerBuildDir} 0750 gitlab-runner gitlab-runner -"
        "d ${runnerCacheDir} 0750 root gitlab-runner -"
        "d ${gitlabCacheDir} 0750 gitlab-runner gitlab-runner -"
        "d ${podmanDataDir} 0700 root root -"
        "d ${podmanNetworkDir} 0700 root root -"
        "d ${podmanTmpDir} 0700 root root -"
        "d ${containerNixDir} 0755 root root -"
        "d ${cargoTargetDir} 0750 gitlab-runner gitlab-runner -"
        "d ${androidCargoTargetDir} 0750 gitlab-runner gitlab-runner -"
        "d ${cargoHomeDir} 0750 gitlab-runner gitlab-runner -"
        "d ${gradleHomeDir} 0750 gitlab-runner gitlab-runner -"
        "d ${pnpmStoreDir} 0750 gitlab-runner gitlab-runner -"
        # The container runs Nix as root and creates temporary build directories here.
        "d ${nixBuildDir} 0755 root root -"
        "d ${nixXdgCacheDir} 0750 gitlab-runner gitlab-runner -"
        "d ${nixTmpDir} 0750 gitlab-runner gitlab-runner -"
      ];

      systemd.sockets."${ciName}-podman" = {
        description = "Docker-compatible Podman API socket for GitLab CI";
        listenStreams = [podmanSocket];
        socketConfig = {
          SocketMode = "0660";
          SocketUser = "root";
          SocketGroup = "gitlab-runner";
          RemoveOnStop = true;
        };
      };

      systemd.services."${ciName}-podman" = {
        description = "Storage-backed Podman API service for GitLab CI";
        restartIfChanged = false;
        requires = ["${ciName}-podman.socket"];
        after = ["${ciName}-podman.socket"] ++ storageMountUnits;
        bindsTo = storageMountUnits;
        unitConfig.RequiresMountsFor = [podmanDataDir];
        path = with pkgs; [iproute2 iptables kmod];
        environment = {
          CONTAINERS_STORAGE_CONF = podmanStorageConfig;
          TMPDIR = podmanTmpDir;
        };
        serviceConfig = {
          Type = "exec";
          ExecStartPre = lib.getExe podmanRuntimeSetup;
          ExecStart = ''
            ${podmanPackage}/bin/podman \
              --root=${podmanDataDir} \
              --runroot=${podmanRunRoot} \
              --tmpdir=${podmanTmpDir} \
              --storage-driver=overlay \
              --network-config-dir=${podmanNetworkDir} \
              system service --time=0
          '';
          Delegate = true;
          KillMode = "mixed";
          Restart = "on-failure";
          RestartSec = "5s";
          TimeoutStopSec = "30s";
          TasksMax = "infinity";
          LimitNOFILE = 1048576;
        };
      };

      systemd.services."${ciName}-podman-setup" = {
        description = "Prepare the persistent Nix CI container store";
        restartIfChanged = false;
        requires = ["${ciName}-podman.service"];
        after = ["${ciName}-podman.service"];
        bindsTo = storageMountUnits;
        unitConfig.RequiresMountsFor = [containerNixDir];
        serviceConfig = {
          Type = "oneshot";
          ExecStart = lib.getExe podmanSetup;
          RemainAfterExit = true;
          TimeoutStartSec = "15min";
        };
      };

      services.gitlab-runner = {
        enable = true;
        settings.concurrent = 1;
        # Host loopback: reachable by the metrics watcher, but not by job
        # containers. The same listener also serves /debug/pprof.
        settings.listen_address = "127.0.0.1:${toString runnerMetricsPort}";
        services."${hostName}-nix" = {
          authenticationTokenConfigFile = config.age.secrets.gitlab-runner-token.path;
          executor = "docker";
          description = "${hostName}-nix-container";
          buildsDir = runnerBuildDir;
          registrationFlags = [
            "--cache-dir ${gitlabCacheDir}"
            "--docker-host unix://${podmanSocket}"
          ];
          dockerImage = nixImage;
          dockerPullPolicy = "if-not-present";
          dockerVolumes = [
            # Preserve the image's /nix profiles while sharing its expensive
            # store contents and validity database across jobs.
            "${containerNixDir}/store:/nix/store"
            "${containerNixDir}/db:/nix/var/nix/db"
            "${gitlabCacheDir}:${gitlabCacheDir}"
            "${cargoTargetDir}:${cargoTargetDir}"
            "${androidCargoTargetDir}:${androidCargoTargetDir}"
            "${cargoHomeDir}:${cargoHomeDir}"
            "${gradleHomeDir}:${gradleHomeDir}"
            "${pnpmStoreDir}:${pnpmStoreDir}"
            "${nixBuildDir}:${nixBuildDir}"
            "${nixXdgCacheDir}:${nixXdgCacheDir}"
            "${nixTmpDir}:${nixTmpDir}"
          ];
          environmentVariables = {
            NIX_CONFIG = ''
              experimental-features = nix-command flakes pipe-operators
              substituters = ${lib.concatStringsSep " " ciSubstituters}
              trusted-public-keys = ${lib.concatStringsSep " " ciTrustedPublicKeys}
              fallback = true
              sandbox = false
              build-dir = ${nixBuildDir}
            '';
            AUXQ_CI_CARGO_TARGET_DIR = cargoTargetDir;
            AUXQ_CI_ANDROID_CARGO_TARGET_DIR = androidCargoTargetDir;
            AUXQ_CI_CARGO_HOME = cargoHomeDir;
            AUXQ_CI_GRADLE_HOME = gradleHomeDir;
            AUXQ_CI_PNPM_STORE_DIR = pnpmStoreDir;
            AUXQ_CI_NIX_BUILD_DIR = nixBuildDir;
            AUXQ_CI_XDG_CACHE_HOME = nixXdgCacheDir;
            AUXQ_CI_TMPDIR = nixTmpDir;
            XDG_CACHE_HOME = nixXdgCacheDir;
            TMPDIR = nixTmpDir;
            # Do not override PATH here: runner variables are also injected into
            # helper containers, and each image must retain its own tool paths.
            # Required by GitLab Runner when its Docker executor targets Podman.
            FF_NETWORK_PER_BUILD = "1";
          };
        };
      };

      system.build.uofuCiSupport = pkgs.symlinkJoin {
        name = "uofu-ci-support";
        paths = [
          podmanSetup
        ];
      };

      systemd.services."${ciName}-job-metrics" = {
        description = "Export GitLab Runner job activity for node_exporter";
        wantedBy = ["multi-user.target"];
        after = ["systemd-tmpfiles-setup.service"];
        serviceConfig = {
          ExecStart = lib.getExe jobMetrics;
          DynamicUser = true;
          SupplementaryGroups = ["node-exporter" "gitlab-runner"];
          ReadWritePaths = [nodeExporterTextfileDir];
          Restart = "always";
          RestartSec = "5s";
        };
      };

      systemd.services.gitlab-runner = {
        requires = [
          "${ciName}-podman.service"
          "${ciName}-podman-setup.service"
        ];
        after =
          [
            "${ciName}-podman.service"
            "${ciName}-podman-setup.service"
          ]
          ++ storageMountUnits;
        bindsTo = ["${ciName}-podman.service"] ++ storageMountUnits;
        unitConfig.RequiresMountsFor = [runnerBuildDir runnerCacheDir];
        serviceConfig = {
          # A stable account is required to access the dedicated Podman socket.
          DynamicUser = lib.mkForce false;
          User = "gitlab-runner";
          Group = "gitlab-runner";
          # Nice = 10;
          # CPUWeight = 75;
          # IOWeight = 50;
          # OOMScoreAdjust = 500;
        };
      };
    }) {
    # Every host's root, indexed inside the module by hostname: the aspect is
    # enrolled by tag and must not know which machine it is on.
    storageRoots = lib.mapAttrs (_: host: host.extraStorageRoot) config.fleet.hosts;
    nodeExporterTextfileDir = config.fleet.monitoring.textfileDir;
  };

  fleet.monitoring.dashboards.gitlab-runner = let
    perses = import ./perses/_lib.nix {inherit lib;};
    inherit (perses) query timeSeries stat colors mapValue group;

    hosts = "host=~\"${lib.concatStringsSep "|" runnerHosts}\"";
    jobs = "${hosts},job=\"${scrapeJob}\"";

    # Scaled to the panel's 0-100 axis and drawn as a translucent filled area,
    # which is how a Perses chart says "a job was running here" -- it has no
    # equivalent of Grafana's per-series axis overrides.
    jobShading = query {
      expr = "100 * max_over_time(gitlab_runner_job_running{${jobs}}[$__rate_interval])";
      legend = "job running";
    };
    shadingStyle = {
      queryIndex = 0;
      colorMode = "fixed";
      colorValue = colors.orange;
      areaOpacity = 0.3;
      stack = false;
    };
  in {
    title = "GitLab Runner";
    duration = "3h";

    panels = {
      state = stat {
        name = "Runner";
        queries = [
          (query {
            expr = "gitlab_runner_job_running{${jobs}}";
            legend = "{{host}}";
          })
        ];
        colorMode = "background_solid";
        mappings = [
          (mapValue 0 "Idle" colors.grey)
          (mapValue 1 "Running a job" colors.orange)
        ];
      };

      since_last_job = stat {
        name = "Since last job";
        description = "Time since the most recent job finished.";
        queries = [
          (query {
            expr = "time() - gitlab_runner_job_last_finished_timestamp_seconds{${jobs}} > 0";
            legend = "{{host}}";
          })
        ];
        unit = "seconds";
        decimals = 0;
      };

      last_job_duration = stat {
        name = "Last job duration";
        queries = [
          (query {
            expr = "gitlab_runner_job_last_finished_timestamp_seconds{${jobs}} - gitlab_runner_job_last_started_timestamp_seconds{${jobs}} > 0";
            legend = "{{host}}";
          })
        ];
        unit = "seconds";
        decimals = 0;
      };

      load = timeSeries {
        name = "Load during jobs";
        description = "CPU and memory usage of the runner's host. The shaded band marks when GitLab Runner was executing a job.";
        queries = [
          jobShading
          (query {
            expr = "100 - (avg by (host) (rate(node_cpu_seconds_total{${hosts},mode=\"idle\"}[$__rate_interval])) * 100)";
            legend = "CPU";
          })
          (query {
            expr = "100 * (1 - node_memory_MemAvailable_bytes{${hosts}} / node_memory_MemTotal_bytes{${hosts}})";
            legend = "Memory";
          })
        ];
        unit = "percent";
        decimals = 0;
        min = 0;
        max = 100;
        querySettings = [
          shadingStyle
          {
            queryIndex = 1;
            colorMode = "fixed";
            colorValue = colors.blue;
          }
          {
            queryIndex = 2;
            colorMode = "fixed";
            colorValue = colors.purple;
          }
        ];
      };

      build_io = timeSeries {
        name = "Build I/O";
        description = "Disk reads above the axis, writes mirrored below it. Builds are mostly write-heavy, into the runner host's build directory.";
        queries = [
          (query {
            expr = "sum by (host) (rate(node_disk_read_bytes_total{${hosts}}[$__rate_interval]))";
            legend = "{{host}} read";
          })
          (query {
            expr = "sum by (host) (rate(node_disk_written_bytes_total{${hosts}}[$__rate_interval]))";
            legend = "{{host}} write";
          })
        ];
        unit = "bytes/sec";
        querySettings = [
          {queryIndex = 0;}
          {
            queryIndex = 1;
            negativeY = true;
          }
        ];
      };

      job_rate = timeSeries {
        name = "Jobs started";
        description = "Counts transitions of the runner into the busy state, so a tall bar is a burst of pipeline jobs.";
        queries = [
          (query {
            expr = "sum by (host) (changes(gitlab_runner_job_last_started_timestamp_seconds{${jobs}}[$__rate_interval]))";
            legend = "{{host}}";
          })
        ];
        unit = "decimal";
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
      (group {
        title = "Runner";
        items = [
          {
            panel = "state";
            width = 8;
            height = 5;
          }
          {
            panel = "since_last_job";
            width = 8;
            height = 5;
          }
          {
            panel = "last_job_duration";
            width = 8;
            height = 5;
          }
          {
            panel = "load";
            width = 24;
            height = 10;
          }
        ];
      })

      (group {
        title = "Job activity";
        items = [
          {
            panel = "build_io";
            width = 12;
            height = 9;
          }
          {
            panel = "job_rate";
            width = 12;
            height = 9;
          }
        ];
      })
    ];
  };
}
