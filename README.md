# a humble nixos config

![screenshot](./screenshot.png)

This is my [NixOS](https://nixos.org) 26.11 configuration for my laptop, desktop, and homelab.

It includes a near-stock [GNOME](https://gnome.org) desktop environment with a few tweaks to make it a bit more cohesive.

Desktop features:

- Personal information configuration for user-specific settings
- Adwaita GTK3 and Qt theming with a blurred GNOME Shell
- Minimal, secure Firefox with a GNOME theme and selected extensions
- Zed with an Adwaita theme
- English and Korean input methods
- Tailscale SSH aliases and file manager bookmarks
- University of Utah VPN helper

## Devices

| Host    | Device          | Primary role                                            | CPU                | RAM   | GPU                        | Storage       |
| ------- | --------------- | ------------------------------------------------------- | ------------------ | ----- | -------------------------- | ------------- |
| Helium  | Laptop          | Personal laptop                                         | 8 x Ryzen 7 5700U  | 16 GB | Integrated Radeon Lucienne | 256 GB        |
| Xenon   | Desktop PC      | Personal desktop workstation                            | 12 x Ryzen 9 5900X | 48 GB | AMD Radeon RX 6600         | 1 TB          |
| Krypton | Edge server     | HTTPS ingress and tailnet control plane                 | 4 x Celeron J4105  | 4 GB  | Integrated Intel UHD 600   | 15 GB + 64 GB |
| Neon    | Headless laptop | CI builder and binary cache                             | 8 x Ryzen 7 4700U  | 16 GB | Integrated Radeon Vega     | 512 GB        |
| Radon   | Home server     | Application server, storage, and always-on build worker | 6 x Ryzen 5 1600   | 8 GB  | NVIDIA GeForce GT 1030     | 128 GB + 2TB  |

## Subsystems

### Public ingress and authentication

Caddy on Krypton terminates TLS for every public request and asks Authelia before forwarding it over the tailnet. Navidrome is the only public service, and Immich runs its own OIDC login against Authelia.

```mermaid
flowchart LR
    internet((Internet))

    subgraph krypton["Krypton · edge"]
        caddy["Caddy<br/>TLS termination"]
        authelia["Authelia<br/>two-factor"]
        subgraph kprot["Behind Authelia"]
            directory["Directory page"]
            camera["Camera"]
            perses["Perses"]
            headplane["Headplane"]
        end
    end

    subgraph radon["Radon · media"]
        hostproxy["Host proxy :8080"]
        subgraph rprot["Behind Authelia"]
            lidarr["Lidarr"]
            slskd["slskd"]
            convertx["ConvertX"]
            cockpit["Cockpit"]
        end
        subgraph roidc["Own login via Authelia OIDC"]
            immich["Immich"]
        end
        subgraph rpublic["Public"]
            navidrome["Navidrome"]
        end
    end

    subgraph xenon["Xenon · llm"]
        subgraph xprot["Behind Authelia"]
            openwebui["Open WebUI"]
        end
        llama["llama.cpp"]
    end

    internet -->|HTTPS| caddy
    caddy <-->|forward-auth| authelia
    caddy --> kprot
    caddy -->|tailnet| hostproxy
    caddy -->|tailnet, direct| openwebui
    hostproxy --> rprot
    hostproxy --> immich
    hostproxy --> navidrome
    immich -.->|OIDC| authelia
    openwebui --> llama
```

### Remote builds and the Nix cache

Helium and Krypton offload builds to Xenon and Radon. Every other host serves its store with Harmonia, and each host's local cache proxy asks its peers before falling back to cache.nixos.org.

```mermaid
flowchart LR
    subgraph helium["Helium"]
        hnix["Nix · 1 local job"]
        hcache["Harmonia · priority 30"]
    end

    subgraph krypton["Krypton"]
        knix["Nix · no local jobs"]
    end

    subgraph xenon["Xenon"]
        xbuild["Builder · 3 jobs · speed 100"]
        xcache["Harmonia · priority 20"]
    end

    subgraph radon["Radon"]
        rbuild["Builder · 1 job · speed 50"]
        rcache["Harmonia · priority 10"]
    end

    subgraph neon["Neon"]
        ncache["Harmonia · priority 15"]
    end

    mesh{{"Cache mesh<br/>local nginx proxy on every host<br/>fans out to peers over tailnet"}}
    allnix(["Every host's Nix"])
    upstream[("cache.nixos.org")]

    hnix ==>|remote builds over SSH| xbuild
    knix ==>|all builds over SSH| rbuild

    rcache -.->|signed store paths| mesh
    ncache -.-> mesh
    xcache -.-> mesh
    hcache -.-> mesh
    mesh -->|substitutes| allnix
    allnix -.->|only on a miss| upstream
```

### Monitoring

VictoriaMetrics on Krypton scrapes node-exporter on every host plus a few finer-grained jobs, and Perses provisions one dashboard per service.

```mermaid
flowchart LR
    subgraph everyhost["Every host"]
        nodeexp["node-exporter :9100"]
    end

    subgraph battery["Helium · Neon"]
        power["Battery and AC power textfile"]
    end

    subgraph neon["Neon"]
        ciexp["CI job exporter"]
    end

    subgraph xenon["Xenon"]
        llmexp["GPU and llama.cpp metrics"]
    end

    subgraph radon["Radon"]
        peerobs["Upload peer observer<br/>geolocated cells"]
        notifier["Upload notifier"]
    end

    subgraph krypton["Krypton"]
        victoria[("VictoriaMetrics<br/>30 day retention")]
        perses["Perses"]
        subgraph dashboards["Dashboards"]
            overview["Fleet overview"]
            slskddash["slskd + upload world map"]
            cidash["GitLab runner"]
            llmdash["Local LLM"]
            powerdash["Laptop power"]
        end
    end

    nodeexp -->|"nodes · 15s"| victoria
    power -->|"laptop-power · 15s"| victoria
    ciexp -->|ci-jobs| victoria
    llmexp -->|"llm-metrics · 5s"| victoria
    peerobs -->|via node-exporter| victoria
    notifier -->|pushes upload counts| victoria
    victoria --> perses
    perses --> dashboards
```

### University CI runner

Neon's GitLab runner lives in a dedicated network namespace whose only route out is a GlobalProtect tunnel. A desktop renews the VPN login and hands the cookie to Neon over SSH.

```mermaid
flowchart LR
    subgraph desktops["Helium · Xenon"]
        renew["uofu-runner-vpn renew<br/>SAML login in a local window"]
        monitor["VPN status monitor<br/>desktop notifications"]
    end

    subgraph neon["Neon · ci"]
        submit["uofu-ci-submit-auth"]
        subgraph netns["uofu-ci network namespace"]
            openconnect["OpenConnect<br/>GlobalProtect client"]
            runner["GitLab runner<br/>1 concurrent job"]
            podman["Podman job containers"]
        end
        storage[("Build staging<br/>on extra storage")]
        ciexp["CI job exporter"]
    end

    subgraph uni["University WAN"]
        vpn["vpn.utah.edu"]
        gitlab["University GitLab"]
    end

    victoria[("VictoriaMetrics<br/>on Krypton")]

    renew -->|"VPN cookie over SSH"| submit
    submit --> openconnect
    openconnect <-->|GlobalProtect tunnel| vpn
    vpn --- gitlab
    runner <-->|polls for jobs| gitlab
    runner --> podman
    podman --> storage
    monitor -.->|status over SSH| submit
    runner -.-> ciexp
    ciexp -.->|ci-jobs metrics| victoria
```

### Media pipeline

Radon's media pool holds the music and photo libraries and is mirrored to a USB drive nightly. slskd uploads fan out to desktop notifications and a geolocated upload map.

```mermaid
flowchart LR
    soulseek((Soulseek network))
    github((GitHub releases))

    subgraph radon["Radon · media"]
        lidarr["Lidarr + Tubifarry"]
        subgraph mediaVM["radon-media microVM"]
            slskd["slskd"]
            navidrome["Navidrome"]
        end
        immich["Immich"]
        subgraph pool["Media pool"]
            downloads[("Download staging")]
            library[("Music library")]
            photos[("Photo library")]
        end
        backup[("USB backup drive<br/>rsync daily at 03:00")]
        notifier["Upload notifier"]
        ntfy["ntfy :2586"]
        peerobs["Upload peer observer"]
        geodb[("IP location database<br/>refreshed weekly")]
    end

    subgraph desktops["Helium · Xenon"]
        subscriber["Upload notification subscriber"]
    end

    victoria[("VictoriaMetrics<br/>on Krypton")]

    lidarr -->|download requests| slskd
    slskd <-->|shares and downloads| soulseek
    slskd --> downloads
    lidarr -->|imports| library
    navidrome -->|reads| library
    immich --- photos
    pool -->|mirror| backup

    slskd -->|completed uploads| notifier
    notifier --> ntfy
    ntfy -->|tailnet| subscriber
    notifier -.->|upload counts| victoria

    slskd -->|upload webhook| peerobs
    geodb --> peerobs
    github -.-> geodb
    peerobs -.->|location cells| victoria
```

### Tailnet

Headscale on Krypton coordinates the tailnet and serves its DNS. Radon also streams kernel logs to Xenon over the LAN so they survive a stall.

```mermaid
flowchart TB
    subgraph krypton["Krypton · tailnet-dns"]
        headscale["Headscale<br/>tailnet control plane"]
        dns["Tailnet DNS"]
        headplane["Headplane admin UI"]
    end

    subgraph members["Tailnet members · SSH aliases to each other"]
        helium["Helium<br/>SSH :4321"]
        xenon["Xenon<br/>SSH :4321"]
        radon["Radon<br/>SSH :22"]
        neon["Neon<br/>SSH :22"]
        kself["Krypton<br/>SSH :22"]
    end

    headplane --> headscale
    headscale --- dns
    members -->|join and resolve names| headscale

    radon -.->|"netconsole kernel logs<br/>LAN UDP 6666"| xenon
```
