# The university's GlobalProtect VPN.
{lib, ...}: let
  serviceName = "globalprotect-vpn";
  stopServiceName = "${serviceName}-stop";
in {
  fleet.aspects.vpn-globalprotect.tags = ["desktop"];

  flake.modules.nixos.vpn-globalprotect = {pkgs, ...}: let
    pidFile = "/run/${serviceName}.pid";

    stopVpn = pkgs.writeShellApplication {
      name = stopServiceName;
      runtimeInputs = [pkgs.coreutils];
      text = ''
        if ! test -r ${pidFile}; then
          exit 0
        fi

        pid="$(cat ${pidFile})"
        case "$pid" in
          *[!0-9]*|"")
            rm -f ${pidFile}
            exit 0
            ;;
        esac

        if ! test -r "/proc/$pid/cmdline"; then
          rm -f ${pidFile}
          exit 0
        fi

        command_line="$(tr '\0' ' ' < "/proc/$pid/cmdline")"
        case "$command_line" in
          *openconnect*--interface=tun0*) ;;
          *)
            echo "Refusing to signal PID $pid: it is not the ${serviceName} OpenConnect process" >&2
            exit 1
            ;;
        esac

        # SIGINT lets OpenConnect run vpnc-script's disconnect path, removing
        # tun0 along with the routes and DNS configuration it installed.
        kill -INT "$pid"

        for _ in $(seq 1 100); do
          if ! kill -0 "$pid" 2>/dev/null; then
            rm -f ${pidFile}
            exit 0
          fi
          sleep 0.1
        done

        echo "OpenConnect did not exit within 10 seconds" >&2
        exit 1
      '';
    };
  in {
    systemd.services.${stopServiceName} = {
      description = "Stop the University GlobalProtect VPN cleanly";
      wantedBy = ["sleep.target"];
      before = ["sleep.target"];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe stopVpn;
      };
    };
  };

  flake.modules.homeManager.vpn-globalprotect = {
    imports = [
      ({
        config,
        lib,
        pkgs,
        ...
      }: let
        cfg = config.services.globalprotect-vpn;

        stopVpn = ''
          sudo systemctl start --wait ${stopServiceName}.service
          systemctl --user stop ${serviceName}.service
        '';

        command = pkgs.writeShellApplication {
          name = serviceName;
          runtimeInputs = [pkgs.systemd];
          text = ''
            case "''${1:-}" in
              start)
                systemctl --user start ${serviceName}.service
                ;;
              stop)
                ${stopVpn}
                ;;
              status)
                state="$(systemctl --user is-active ${serviceName}.service || true)"
                printf '%s.service is %s\n' ${serviceName} "$state"
                exec journalctl --user --unit ${serviceName}.service --pager-end
                ;;
              *)
                echo "Usage: ${serviceName} {start|stop|status}" >&2
                exit 2
                ;;
            esac
          '';
        };

        gui = pkgs.writeShellApplication {
          name = "${serviceName}-gui";
          runtimeInputs = [pkgs.systemd pkgs.zenity pkgs.coreutils pkgs.gnugrep];
          text = ''
            state="$(systemctl --user is-active ${serviceName}.service || true)"

            if [ "$state" = "inactive" ] || [ "$state" = "failed" ]; then
              text="Status: disconnected"
              action="Connect"
              icon="network-vpn-disabled-symbolic"
            else
              text="Status: $state"
              action="Disconnect"
              icon="network-vpn-symbolic"
            fi

            # OK button = toggle the VPN, Cancel button = just close the window.
            if zenity --question \
                --title "University of Utah VPN" \
                --text "$text" \
                --icon "$icon" \
                --ok-label "$action" \
                --cancel-label "Close" \
                --width 300; then
              if [ "$action" = "Connect" ]; then
                systemctl --user start ${serviceName}.service
              else
                ${stopVpn}
              fi
            fi
          '';
        };
      in {
        options.services.globalprotect-vpn = {
          enable = lib.mkEnableOption "Enable GlobalProtect VPN helper";

          server = lib.mkOption {
            type = lib.types.str;
            description = "GlobalProtect gateway to connect to.";
          };

          name = lib.mkOption {
            type = lib.types.str;
            description = "Name of this VPN";
          };
        };

        config = lib.mkIf cfg.enable {
          home.packages = [command gui];

          xdg.desktopEntries.${serviceName} = {
            name = "${cfg.name} VPN";
            comment = "Connect or disconnect the ${cfg.name} VPN";
            exec = lib.getExe gui;
            icon = "network-vpn";
            terminal = false;
            categories = ["Network"];
          };

          systemd.user.services.${serviceName} = {
            Unit = {
              Description = "${cfg.name} GlobalProtect VPN";
              After = ["graphical-session.target" "network-online.target"];
            };

            Service = {
              ExecStart = "${lib.getExe pkgs.gp-saml-gui} -P -g --clientos Windows ${lib.escapeShellArg cfg.server} -- --protocol=gp --interface=tun0 --pid-file=/run/${serviceName}.pid";
              KillMode = "control-group";
            };
          };
        };
      })
    ];

    services.globalprotect-vpn = {
      enable = true;
      name = "University of Utah";
      server = "vpn.utah.edu";
    };
  };
}
